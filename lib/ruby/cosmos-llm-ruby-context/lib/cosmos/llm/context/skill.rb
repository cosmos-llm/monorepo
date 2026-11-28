# frozen_string_literal: true

require 'json'
require_relative 'errors'
require_relative 'plan'
require_relative 'skill_frontmatter'

module Cosmos
  module Llm
    module Context
      # Agent Skills: +SKILL.md+ folders found under several roots, offered
      # to the model progressively. Mirrors the Rust skill registry
      # (+cosmos-llm-agent-core/src/skill.rs+); the +to_h+/+from_h+ of
      # {SkillRegistry} and {SkillSet} use its serde shape, so the Rust golden
      # fixtures load here unchanged.
      #
      # A skill is a folder holding a +SKILL.md+ (frontmatter plus a markdown
      # body) and any side files it refers to (+references/api.md+,
      # +scripts/check.sh+). Three IRs carry them:
      #
      # - {SkillRegistry}: where to look. Ordered {SkillRoot}s and rename
      #   aliases.
      # - {SkillSpec}: one loaded skill, with its side files and pre-flight
      #   reads worked out at load time.
      # - {SkillSet}: what {SkillRegistry#load} found. The one value behind
      #   both the prompt index ({SkillSet#lower}) and the +load_skill+ tool
      #   (+Cosmos::Llm::Tool::Preset.load_skill+), so the two cannot
      #   disagree: the tool takes the set, never a path.
      #
      # **Shadowing.** Roots are searched in order and the first skill with an
      # id claims it; later ones are recorded in {SkillSet#shadowed}. A skill
      # marked +hidden: true+ is skipped before it claims its id, so hiding a
      # skill in one root never deletes the same-named skill in a later root.
      #
      # **Aliases.** {SkillSet#resolve} follows one alias hop and reports a
      # {SkillDeprecation}. Aliases come from the registry and from a skill's
      # own +aliases:+ frontmatter; the registry wins a conflict.
      #
      # **Preamble and pre-flight.** A skill with side files is lowered with a
      # preamble naming its folder (relative to the workspace, with the
      # absolute path as a fallback) and the side files. Its +preflight+
      # reads come from frontmatter when it sets the key, otherwise from the
      # side files its body names, and render as one line at the top.
      #
      # @example
      #   loaded = SkillRegistry.new
      #                         .with_root('/repo/.cosmos/skills', :project)
      #                         .with_root('/opt/app/skills', :builtin)
      #                         .with_alias('slides', 'deck')
      #                         .load(workspace: '/repo')
      #   loaded.warnings # => []
      #   plan = PromptPlan.new(sections: loaded.set.lower(RunProfile.with_tools))
      module Skills
        # The name of the tool that reads a skill.
        LOAD_SKILL_TOOL = 'load_skill'

        # The file that makes a folder a skill.
        SKILL_FILE = 'SKILL.md'

        # The label of the skill index section (Rust's catalog name).
        INDEX_LABEL = 'skills'

        # Where a root's skills come from. Only informational: precedence is
        # the order of {SkillRegistry#roots}.
        ORIGINS = %i[project user builtin].freeze

        # Most side files listed for one skill.
        MAX_SIDE_FILES = 200

        # Most bytes +load_skill+ returns for one side file.
        MAX_SIDE_FILE_BYTES = 256 * 1024

        # Largest +SKILL.md+ read.
        MAX_SKILL_FILE_BYTES = 1024 * 1024

        # Deepest a side file may sit under its skill folder.
        MAX_DEPTH = 4

        # Longest skill id (the Agent Skills +name+ limit).
        MAX_ID_LENGTH = 64

        # Longest description (the Agent Skills limit).
        MAX_DESCRIPTION_LENGTH = 1024

        # Byte cap of the inline (tool-less) form of the index.
        INLINE_CAP_BYTES = 32 * 1024

        # @api private
        def self.origin(value) = Plan.symbol(value, ORIGINS, 'skill origin')

        # Regular files under +dir+ other than its +SKILL.md+, relative and
        # sorted. Hidden entries and symlinks are skipped, so nothing listed
        # leaves the folder.
        #
        # @param dir [String]
        # @return [Array<String>]
        def self.scan_side_files(dir)
          out = []
          walk = lambda do |path, prefix, depth|
            entries = begin
              Dir.children(path)
            rescue SystemCallError
              []
            end
            entries.each do |name|
              next if name.start_with?('.')

              full = File.join(path, name)
              rel = prefix.empty? ? name : "#{prefix}/#{name}"
              stat = File.lstat(full)
              if stat.directory?
                walk.call(full, rel, depth + 1) if depth < MAX_DEPTH
              elsif stat.file? && !(depth.zero? && name == SKILL_FILE)
                out << rel
              end
            rescue SystemCallError
              next
            end
          end
          walk.call(dir, '', 0)
          out.sort.first(MAX_SIDE_FILES)
        end

        # Subfolders of +root+ that hold a +SKILL.md+, sorted. Hidden and
        # symlinked folders are skipped.
        #
        # @param root [String]
        # @return [Array<String>]
        def self.skill_dirs(root)
          Dir.children(root)
             .reject { |name| name.start_with?('.') }
             .map { |name| File.join(root, name) }
             .select { |dir| File.lstat(dir).directory? && File.file?(File.join(dir, SKILL_FILE)) }
             .sort
        rescue SystemCallError
          []
        end

        # Whether +body+ names +file+ as a whole path, not as the tail or head
        # of a longer name (+data.md+ does not name +a.md+).
        #
        # @return [Boolean]
        def self.names_file?(body, file)
          start = 0
          while (i = body.index(file, start))
            before = i.zero? ? nil : body[i - 1]
            after = body[i + file.length]
            return true if (before.nil? || !before.match?(/[[:alnum:]\-_.]/)) &&
                           (after.nil? || !after.match?(%r{[[:alnum:]\-_/]}))

            start = i + 1
          end
          false
        end

        # @api private
        def self.read_text(path)
          size = File.size(path)
          raise SkillLoadError, "#{path} is over 1 MiB" if size > MAX_SKILL_FILE_BYTES

          text = File.read(path, mode: 'rb').force_encoding(Encoding::UTF_8)
          raise SkillLoadError, "#{path} is not UTF-8 text" unless text.valid_encoding?

          text
        end
      end

      # A +SKILL.md+ that does not lower into a {SkillSpec}.
      class SkillLoadError < Error; end

      # An id or file a {SkillSet} cannot return. +reason+ is one of
      # +:unknown+, +:dangling_alias+, +:unknown_file+ or +:unreadable+; the
      # message is the one Rust's +SkillError+ displays, valid ids included,
      # so the model can correct itself.
      class SkillError < Error
        # @return [Symbol]
        attr_reader :reason

        def initialize(reason, message)
          @reason = reason
          super(message)
        end
      end

      # A directory whose subfolders are skills.
      SkillRoot = Data.define(:path, :origin) do
        def initialize(path:, origin:)
          super(path: path.to_s, origin: Skills.origin(origin))
        end

        # @return [Hash] the Rust serde shape
        def to_h = { 'path' => path, 'origin' => origin.to_s }

        # @return [SkillRoot]
        def self.from_h(hash) = new(path: Plan.required(hash, :path), origin: Plan.required(hash, :origin))
      end

      # What {SkillRegistry#load} returns: the set, and the skill files that
      # did not load and the aliases it ignored, as warning strings.
      LoadedSkills = Data.define(:set, :warnings)

      # Where to look for skills, and what old ids forward to.
      #
      # @example
      #   reg = SkillRegistry.new
      #                      .with_root('/repo/.cosmos/skills', :project)
      #                      .with_root('/opt/app/skills', :builtin)
      #                      .with_alias('slides', 'deck')
      #   reg.roots.length # => 2
      SkillRegistry = Data.define(:roots, :aliases) do
        def initialize(roots: [], aliases: {})
          super(roots: roots.map { |r| r.is_a?(SkillRoot) ? r : SkillRoot.from_h(r) }.freeze,
                aliases: aliases.to_h { |k, v| [k.to_s, v.to_s] }.sort.to_h.freeze)
        end

        # The project's +skills/+ directory, then the user's. Append builtin
        # roots with {#with_root}.
        #
        # @param project_dir [String] e.g. +<repo>/.cosmos+
        # @param user_dir [String, nil] e.g. +~/.config/cosmos+
        # @return [SkillRegistry]
        def self.standard(project_dir:, user_dir: nil)
          reg = new.with_root(File.join(project_dir.to_s, 'skills'), :project)
          user_dir ? reg.with_root(File.join(user_dir.to_s, 'skills'), :user) : reg
        end

        # @return [SkillRegistry] with a root searched after the ones before it
        def with_root(path, origin) = with(roots: roots + [SkillRoot.new(path: path, origin: origin)])

        # @return [SkillRegistry] forwarding the deprecated id +from+ to +to+
        def with_alias(from, to) = with(aliases: aliases.merge(from.to_s => to.to_s))

        # Loads every root. A missing root is skipped silently; a skill that
        # fails to load is a warning.
        #
        # @param workspace [String, nil] what skill folders are shown relative to
        # @return [LoadedSkills]
        def load(workspace: nil)
          set = SkillSet.new(workspace: workspace)
          warnings = []
          roots.each do |root|
            Skills.skill_dirs(root.path).each do |dir|
              file = File.join(dir, Skills::SKILL_FILE)
              begin
                spec = SkillSpec.from_markdown(File.basename(dir), dir, root.origin, Skills.read_text(file),
                                               Skills.scan_side_files(dir))
                set = set.with_skill(spec) unless spec.hidden # hidden skills never claim their id
              rescue SkillLoadError, SystemCallError => e
                warnings << "#{file}: #{e.message}"
              end
            end
          end
          set, ignored = with_aliases(set)
          LoadedSkills.new(set: set, warnings: warnings + ignored)
        end

        # @return [Hash] the Rust serde shape
        def to_h
          hash = { 'roots' => roots.map(&:to_h) }
          hash['aliases'] = aliases unless aliases.empty?
          hash
        end

        # @return [SkillRegistry]
        def self.from_h(hash)
          new(roots: Plan.fetch(hash, :roots) || [], aliases: Plan.fetch(hash, :aliases) || {})
        end

        private

        # Frontmatter aliases first, so the registry's win.
        def with_aliases(set)
          merged = {}
          set.skills.each { |s| s.aliases.each { |a| merged[a] = s.id } }
          merged.merge!(aliases)
          warnings = []
          kept = {}
          merged.sort.each do |from, to|
            if set.get(from)
              warnings << "skill alias #{from.inspect} -> #{to.inspect} ignored: a skill named #{from.inspect} exists"
            else
              kept[from] = to
            end
          end
          [set.with(aliases: set.aliases.merge(kept).sort.to_h.freeze), warnings]
        end
      end

      # One skill: the IR a +SKILL.md+ lowers into.
      #
      # - +id+: the folder name; what the model loads it by.
      # - +side_files+: files in the folder other than +SKILL.md+, relative,
      #   +/+ separated and sorted. Computed at load time.
      # - +preflight+: files to read before any other tool call.
      # - +allowed_tools+: carried for frontends; nothing enforces it.
      # - +hidden+: skipped at load, without claiming the id.
      #
      # @example
      #   s = SkillSpec.new(id: 'api', description: 'Call the API', body: 'Read references/api.md first.')
      #                .with_root('/repo/skills/api', :project)
      #                .with_side_files(['references/api.md'])
      #   s.lowered('/repo').lines.first
      #   # => "Pre-flight (do this before any other tool): Read skills/api/references/api.md.\n"
      SkillSpec = Data.define(:id, :description, :body, :origin, :root, :side_files, :preflight, :aliases,
                              :allowed_tools, :hidden) do
        def initialize(id:, description:, body:, origin: :builtin, root: '', side_files: [], preflight: [],
                       aliases: [], allowed_tools: [], hidden: false)
          super(id: id.to_s, description: description.to_s, body: body.to_s, origin: Skills.origin(origin),
                root: root.to_s, side_files: side_files.map(&:to_s).freeze, preflight: preflight.map(&:to_s).freeze,
                aliases: aliases.map(&:to_s).freeze, allowed_tools: allowed_tools.map(&:to_s).freeze,
                hidden: hidden ? true : false)
        end

        # Lowers a +SKILL.md+ in folder +root+, whose +side_files+ the caller
        # has listed. +preflight+ is the frontmatter's when it sets the key
        # (an empty value turns it off), else every side file the body names.
        # Unknown keys (+name+, +license+, +metadata+, ...) are ignored.
        #
        # @param id [String] the folder name
        # @raise [SkillLoadError] when a key has the wrong type, the
        #   description is missing or over 1024 characters, or the id is
        #   over 64
        # @return [SkillSpec]
        def self.from_markdown(id, root, origin, text, side_files = [])
          map, body = SkillFrontmatter.parse(text)
          %w[preflight aliases allowed_tools].each { |key| SkillFrontmatter.listify!(map, key) }
          front = front_matter(map)
          check!(id, front)
          spec = new(id: id, description: front[:description], body: body, origin: origin, root: root,
                     side_files: side_files, aliases: front[:aliases], allowed_tools: front[:allowed_tools],
                     hidden: front[:hidden])
          spec.with(preflight: front[:preflight] || spec.named_side_files)
        end

        # @api private
        def self.front_matter(map)
          bad = ->(key, want) { raise SkillLoadError, "frontmatter does not match a skill: `#{key}` must be #{want}" }
          string_list = lambda do |key|
            value = map[key]
            next nil if value.nil?

            bad.call(key, 'a list of strings') unless value.is_a?(Array) && value.all?(String)
            value
          end
          description = map.fetch('description', '')
          bad.call('description', 'a string') unless description.is_a?(String)
          hidden = map.fetch('hidden', false)
          bad.call('hidden', 'true or false') unless [true, false].include?(hidden)
          { description: description.strip, preflight: string_list.call('preflight'),
            aliases: string_list.call('aliases') || [], allowed_tools: string_list.call('allowed_tools') || [],
            hidden: hidden }
        end

        # @api private
        def self.check!(id, front)
          if front[:description].empty? && !front[:hidden]
            raise SkillLoadError, 'a skill needs a `description` in its frontmatter'
          end
          if front[:description].length > Skills::MAX_DESCRIPTION_LENGTH
            raise SkillLoadError, "the description is over #{Skills::MAX_DESCRIPTION_LENGTH} characters"
          end
          return unless id.to_s.length > Skills::MAX_ID_LENGTH

          raise SkillLoadError, "the skill id is over #{Skills::MAX_ID_LENGTH} characters"
        end

        # Sets the side files and, when +preflight+ is empty, derives it:
        # every side file the body names, in side-file order.
        #
        # @return [SkillSpec]
        def with_side_files(files)
          spec = with(side_files: files.map(&:to_s).freeze)
          spec.preflight.empty? ? spec.with(preflight: spec.named_side_files) : spec
        end

        # @return [SkillSpec] with its pre-flight reads set
        def with_preflight(files) = with(preflight: files.map(&:to_s).freeze)

        # @return [SkillSpec] with its folder and origin set
        def with_root(root, origin) = with(root: root.to_s, origin: Skills.origin(origin))

        # @return [Array<String>] the side files the body names
        def named_side_files = side_files.select { |f| Skills.names_file?(body, f) }.freeze

        # The pre-flight line, or nil when there is nothing to read first.
        #
        # @param workspace [String, nil]
        # @return [String, nil]
        def preflight_line(workspace = nil)
          return nil if preflight.empty?

          shown = shown_root(workspace)
          "Pre-flight (do this before any other tool): Read #{preflight.map { |f| "#{shown}/#{f}" }.join(', ')}."
        end

        # The path preamble, or nil when the folder has no side files.
        #
        # @param workspace [String, nil]
        # @return [String, nil]
        def preamble(workspace = nil)
          return nil if side_files.empty?

          shown = shown_root(workspace)
          folder = shown == root ? "Skill folder: #{shown}" : "Skill folder: #{shown} (absolute: #{root})"
          "#{folder}. Paths in this skill are relative to it.\nKnown side files: #{side_files.join(', ')}"
        end

        # The text the model sees: the pre-flight line, the preamble, then
        # the body.
        #
        # @param workspace [String, nil]
        # @return [String]
        def lowered(workspace = nil)
          head = [preflight_line(workspace), preamble(workspace)].compact
          head.empty? ? body : "#{head.join("\n")}\n\n#{body}"
        end

        # The skill in use as a +:skill+ section, labelled with its id.
        #
        # @param workspace [String, nil]
        # @return [PromptSection]
        def to_section(workspace = nil)
          PromptSection.text(:skill, lowered(workspace), label: id,
                                                         source: root.empty? ? nil : File.join(root, Skills::SKILL_FILE))
        end

        # @return [Hash] the Rust serde shape
        def to_h
          hash = { 'id' => id, 'description' => description, 'body' => body, 'origin' => origin.to_s,
                   'root' => root }
          hash['side_files'] = side_files unless side_files.empty?
          hash['preflight'] = preflight unless preflight.empty?
          hash['aliases'] = aliases unless aliases.empty?
          hash['allowed_tools'] = allowed_tools unless allowed_tools.empty?
          hash['hidden'] = true if hidden
          hash
        end

        # @return [SkillSpec]
        def self.from_h(hash)
          get = ->(key) { Plan.fetch(hash, key) }
          new(id: Plan.required(hash, :id), description: Plan.required(hash, :description),
              body: Plan.required(hash, :body), origin: Plan.required(hash, :origin),
              root: Plan.required(hash, :root), side_files: get[:side_files] || [],
              preflight: get[:preflight] || [], aliases: get[:aliases] || [],
              allowed_tools: get[:allowed_tools] || [], hidden: get[:hidden] || false)
        end

        private

        # The folder as shown to the model: relative to +workspace+ when
        # inside it, else absolute.
        def shown_root(workspace)
          return root if workspace.nil? || workspace.to_s.empty?

          base = workspace.to_s.chomp('/')
          rel = root.delete_prefix("#{base}/")
          rel == root || rel.empty? ? root : rel.chomp('/')
        end
      end

      # A skill that lost its id to one in an earlier root.
      ShadowedSkill = Data.define(:id, :path, :origin, :by) do
        def initialize(id:, path:, origin:, by:)
          super(id: id.to_s, path: path.to_s, origin: Skills.origin(origin), by: Skills.origin(by))
        end

        # @return [Hash] the Rust serde shape
        def to_h = { 'id' => id, 'path' => path, 'origin' => origin.to_s, 'by' => by.to_s }

        # @return [ShadowedSkill]
        def self.from_h(hash)
          new(id: Plan.required(hash, :id), path: Plan.required(hash, :path),
              origin: Plan.required(hash, :origin), by: Plan.required(hash, :by))
        end
      end

      # A deprecated id that {SkillSet#resolve} forwarded.
      SkillDeprecation = Data.define(:from, :to) do
        # @return [String] the warning the model sees
        def to_s = "skill #{from.inspect} was renamed to #{to.inspect}; use the new id"
      end

      # A skill found by {SkillSet#resolve}; +deprecated+ is a
      # {SkillDeprecation} when the id asked for was an alias.
      ResolvedSkill = Data.define(:skill, :deprecated)

      # The skills a run offers. One instance feeds the prompt index and the
      # +load_skill+ tool.
      #
      # - +skills+: sorted by id.
      # - +aliases+: deprecated id to current id, followed one hop.
      # - +shadowed+: {ShadowedSkill}s, in load order.
      # - +workspace+: what skill folders are shown relative to.
      #
      # @example
      #   set = SkillSet.new.with_skill(SkillSpec.new(id: 'deck', description: 'Slide decks', body: 'Use 16:9.'))
      #                 .with_alias('slides', 'deck')
      #   set.resolve('slides').deprecated.to_s # => "skill \"slides\" was renamed to \"deck\"; use the new id"
      SkillSet = Data.define(:skills, :aliases, :shadowed, :workspace) do
        def initialize(skills: [], aliases: {}, shadowed: [], workspace: nil)
          super(skills: skills.map { |s| s.is_a?(SkillSpec) ? s : SkillSpec.from_h(s) }.sort_by(&:id).freeze,
                aliases: aliases.to_h { |k, v| [k.to_s, v.to_s] }.sort.to_h.freeze,
                shadowed: shadowed.map { |s| s.is_a?(ShadowedSkill) ? s : ShadowedSkill.from_h(s) }.freeze,
                workspace: workspace&.to_s)
        end

        # Adds +spec+ unless its id is taken, in which case it is recorded as
        # shadowed by the skill that holds it.
        #
        # @return [SkillSet]
        def with_skill(spec)
          if (held = get(spec.id))
            shadow = ShadowedSkill.new(id: spec.id, path: spec.root, origin: spec.origin, by: held.origin)
            return with(shadowed: shadowed + [shadow])
          end

          with(skills: skills + [spec])
        end

        # @return [SkillSet] forwarding +from+ to +to+
        def with_alias(from, to) = with(aliases: aliases.merge(from.to_s => to.to_s))

        # The skills named, following aliases; unknown names raise. For
        # offering a run some of what a registry found.
        #
        # @param ids [Array<String, Symbol>]
        # @raise [SkillError]
        # @return [SkillSet]
        def only(*ids)
          keep = ids.flatten.map { |id| resolve(id.to_s).skill.id }.uniq
          with(skills: skills.select { |s| keep.include?(s.id) },
               aliases: aliases.select { |_, to| keep.include?(to) })
        end

        # @return [SkillSpec, nil] the skill with exactly this id; aliases are not followed
        def get(id) = skills.find { |s| s.id == id.to_s }

        # @return [Array<String>] every skill id, sorted
        def ids = skills.map(&:id)

        # @return [Boolean]
        def empty? = skills.empty?

        # The skill +id+, following one alias hop.
        #
        # @raise [SkillError] +:unknown+ (listing the valid ids) or +:dangling_alias+
        # @return [ResolvedSkill]
        def resolve(id)
          id = id.to_s
          if (skill = get(id))
            return ResolvedSkill.new(skill: skill, deprecated: nil)
          end

          to = aliases[id]
          raise SkillError.new(:unknown, "no skill #{id.inspect}; valid ids: #{ids.join(', ')}") unless to

          skill = get(to) or
            raise SkillError.new(:dangling_alias,
                                 "skill alias #{id.inspect} points at #{to.inspect}, which is not a skill")
          ResolvedSkill.new(skill: skill, deprecated: SkillDeprecation.new(from: id, to: to))
        end

        # Reads side file +file+ of +skill+. Only listed side files are read,
        # and only when they still resolve inside the skill folder, so an
        # absolute path, +..+ or a symlink out of the folder is refused. Text
        # over 256 KiB is cut.
        #
        # @param skill [SkillSpec]
        # @param file [String]
        # @raise [SkillError] +:unknown_file+ for a file not listed,
        #   +:unreadable+ when it cannot be read
        # @return [String]
        def read_side_file(skill, file)
          file = file.to_s.sub(%r{\A(\./)+}, '')
          unless skill.side_files.include?(file)
            raise SkillError.new(:unknown_file, "skill #{skill.id.inspect} has no file #{file.inspect}; " \
                                                "its files: #{skill.side_files.join(', ')}")
          end

          unreadable = lambda do |reason|
            SkillError.new(:unreadable, "skill #{skill.id.inspect}: #{file.inspect} could not be read: #{reason}")
          end
          begin
            root = File.realpath(skill.root)
            path = File.realpath(File.join(root, file))
          rescue SystemCallError => e
            raise unreadable.call(e.message)
          end
          raise unreadable.call('it resolves outside the skill folder') unless path.start_with?("#{root}/")

          text = begin
            File.read(path, mode: 'rb')
          rescue SystemCallError => e
            raise unreadable.call(e.message)
          end
          text.force_encoding(Encoding::UTF_8)
          raise unreadable.call('not text') unless text.valid_encoding?

          cut(text)
        end

        # The text a run without tools gets, or the +load_skill+ tool returns
        # for a skill: {SkillSpec#lowered} against this set's workspace.
        #
        # @return [String]
        def lowered(skill) = skill.lowered(workspace)

        # The instruction under the index.
        #
        # @return [String]
        def fetch_hint
          "Before following a skill, call `#{Skills::LOAD_SKILL_TOOL}` with its id to read it in full. " \
            'Do not work from the description alone.'
        end

        # The index: a header, one +- id: description+ line per skill, then
        # the instruction to call +load_skill+. Byte for byte the text of
        # Rust's +SkillSet::catalog().index_text()+.
        #
        # @return [String]
        def index_text
          lines = skills.map { |s| "- #{s.id}: #{s.description}\n" }
          "Catalog \"#{Skills::INDEX_LABEL}\":\n#{lines.join}#{fetch_hint}"
        end

        # Every skill in full, for a run that cannot call +load_skill+: the
        # first ones that fit in 32 KiB, then a line naming those left out.
        # Rust's catalog inline form.
        #
        # @return [String]
        def inline_text
          out = "Catalog \"#{Skills::INDEX_LABEL}\", every entry in full:"
          omitted = []
          skills.each do |s|
            chunk = "\n\n## #{s.id}: #{s.description}\n\n#{lowered(s)}"
            if !omitted.empty? || out.bytesize + chunk.bytesize > Skills::INLINE_CAP_BYTES
              omitted << s.id
            else
              out << chunk
            end
          end
          unless omitted.empty?
            n = omitted.length
            out << "\n\n(#{n} more #{n == 1 ? 'entry' : 'entries'} left out to stay under " \
                   "#{Skills::INLINE_CAP_BYTES} bytes: #{omitted.join(', ')}.)"
          end
          out
        end

        # The prompt sections for a run: one +:skill+ section labelled
        # +skills+. With tools it is the index and requires tools; without, it
        # holds every lowered body and requires no tools. Empty for an empty
        # set. Not a message: lower it into the system prompt each request.
        #
        # @param profile [RunProfile]
        # @return [Array<PromptSection>]
        def lower(profile = RunProfile.with_tools)
          return [] if empty?

          text, requires = if profile.tools then [index_text, ProfilePredicate.tools]
                           else [inline_text, ProfilePredicate.no_tools]
                           end
          [PromptSection.text(:skill, text, label: Skills::INDEX_LABEL, requires: requires)]
        end

        # @return [Hash] the Rust serde shape
        def to_h
          hash = { 'skills' => skills.map(&:to_h) }
          hash['aliases'] = aliases unless aliases.empty?
          hash['shadowed'] = shadowed.map(&:to_h) unless shadowed.empty?
          hash['workspace'] = workspace if workspace
          hash
        end

        # @return [String]
        def to_json(*args) = to_h.to_json(*args)

        # @return [SkillSet]
        def self.from_h(hash)
          new(skills: Plan.fetch(hash, :skills) || [], aliases: Plan.fetch(hash, :aliases) || {},
              shadowed: Plan.fetch(hash, :shadowed) || [], workspace: Plan.fetch(hash, :workspace))
        end

        private

        def cut(text)
          return text if text.bytesize <= Skills::MAX_SIDE_FILE_BYTES

          kept = text.byteslice(0, Skills::MAX_SIDE_FILE_BYTES)
          kept = kept.byteslice(0, kept.bytesize - 1) until kept.valid_encoding?
          "#{kept}\n[truncated]"
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
