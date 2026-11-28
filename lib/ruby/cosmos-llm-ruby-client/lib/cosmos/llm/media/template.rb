# frozen_string_literal: true

require 'json'
require 'cosmos/llm/media/capability'

module Cosmos
  module Llm
    # Media generation (lib/TODO/-1137). See {Media}.
    module Media # rubocop:disable Metrics/ModuleLength
      # The shortest prompt a template may have, in characters after trimming.
      MIN_PROMPT_CHARS = 20

      # Why a template was rejected or could not be rendered, as the Rust
      # +TemplateError+ (tagged by +type+): +:missing_id+, +:id_mismatch+
      # (+id+, +file+), +:wrong_surface+ (+expected+, +found+),
      # +:empty_title+, +:prompt_too_short+ (+chars+, +min+),
      # +:missing_source+, +:bad_slot+ (+offset+, a byte offset, and
      # +detail+), +:missing_argument+ (+name+), +:unknown_argument+
      # (+name+), +:unreadable+ (+detail+).
      class TemplateError < StandardError
        # The error types.
        TYPES = %i[missing_id id_mismatch wrong_surface empty_title prompt_too_short missing_source bad_slot
                   missing_argument unknown_argument unreadable].freeze

        # @return [Symbol]
        attr_reader :type

        # @return [Hash{String => Object}] the type's fields
        attr_reader :fields

        # @param type [Symbol]
        # @param fields [Hash]
        def initialize(type, **fields)
          @type = Media.enum(type, TYPES, 'template error')
          @fields = fields.to_h { |k, v| [k.to_s, v.is_a?(Symbol) ? v.to_s : v] }.freeze
          super(describe)
        end

        # @return [Hash] the tagged serde shape
        def to_h = { 'type' => type.to_s }.merge(fields)

        # @param hash [Hash]
        # @return [TemplateError]
        def self.from_h(hash)
          hash = hash.transform_keys(&:to_s)
          new(hash.delete('type'), **hash.transform_keys(&:to_sym))
        end

        # @return [Boolean]
        def ==(other) = other.is_a?(TemplateError) && other.to_h == to_h

        private

        def describe # rubocop:disable Metrics/CyclomaticComplexity,Metrics/MethodLength
          f = fields
          case type
          when :missing_id then 'template has no id'
          when :id_mismatch then "template id #{f['id']} differs from file #{f['file']}"
          when :wrong_surface then "template is for #{f['found']} but filed under #{f['expected']}"
          when :empty_title then 'template has no title'
          when :prompt_too_short then "template prompt has #{f['chars']} characters; at least #{f['min']} needed"
          when :missing_source then 'template source needs a repo and a license'
          when :bad_slot then "bad slot at byte #{f['offset']}: #{f['detail']}"
          when :missing_argument then "slot #{f['name']} has no argument and no default"
          when :unknown_argument then "argument #{f['name']} names no slot"
          else "template unreadable: #{f['detail']}"
          end
        end
      end

      # Where a template came from, and under what license.
      TemplateSource = Data.define(:repo, :license, :author, :url) do
        def initialize(repo:, license:, author: nil, url: nil)
          super(repo: repo.to_s, license: license.to_s, author: author&.to_s, url: url&.to_s)
        end

        # @param hash [Hash]
        # @return [TemplateSource]
        def self.from_h(hash) = new(**members.to_h { |m| [m, Media.get(hash, m)] }.compact)

        # @return [Hash]
        def to_h = { 'repo' => repo, 'license' => license, 'author' => author, 'url' => url }.compact
      end

      # One slot in a template's prompt.
      Slot = Data.define(:name, :default) do
        def initialize(name:, default: nil)
          super
        end

        # @return [Hash]
        def to_h = { 'name' => name, 'default' => default }.compact
      end

      # A curated media prompt for one surface (+:image+ or +:video+), with
      # inline slots and license attribution: the Rust +PromptTemplate+.
      #
      #   A {argument name="subject" default="red fox"} in falling snow, 35mm film
      #
      # {#render} fills each slot from the arguments, falling back to its
      # default. A slot with neither is an error, and so is an argument that
      # names no slot (usually a typo). {#validate} runs the checks a library
      # applies on load; {Media.load_templates} reads a folder of them.
      #
      # @example
      #   t = Cosmos::Llm::Media::PromptTemplate.from_h(JSON.parse(File.read('image/snow-fox.json')))
      #   t.render                      # => "A red fox in falling snow, 35mm film"
      #   t.render('subject' => 'hare') # => "A hare in falling snow, 35mm film"
      PromptTemplate = Data.define(:id, :surface, :title, :summary, :category, :tags, :model, :aspect, :prompt,
                                   :source) do
        # rubocop:disable Metrics/ParameterLists
        def initialize(id:, surface:, title:, prompt:, source:, summary: '', category: 'General', tags: [],
                       model: nil, aspect: nil)
          super(id: id.to_s, surface: Media.enum(surface, KINDS, 'surface'), title: title.to_s, summary: summary.to_s,
                category: category.to_s, tags: tags.map(&:to_s).freeze, model: model&.to_s, aspect: aspect&.to_s,
                prompt: prompt.to_s, source: source.is_a?(TemplateSource) ? source : TemplateSource.from_h(source))
        end
        # rubocop:enable Metrics/ParameterLists

        # @param hash [Hash]
        # @return [PromptTemplate]
        def self.from_h(hash) = new(**members.to_h { |m| [m, Media.get(hash, m)] }.compact)

        # @return [Hash] the serde shape
        def to_h # rubocop:disable Metrics/AbcSize
          hash = { 'id' => id, 'surface' => surface.to_s, 'title' => title }
          hash['summary'] = summary unless summary.empty?
          hash['category'] = category
          hash['tags'] = tags.dup unless tags.empty?
          hash['model'] = model if model
          hash['aspect'] = aspect if aspect
          hash.merge('prompt' => prompt, 'source' => source.to_h)
        end

        # The slots in order. A name used twice appears once, with the first
        # default given.
        #
        # @return [Array<Slot>]
        # @raise [TemplateError] +:bad_slot+
        def slots # rubocop:disable Metrics/AbcSize
          TemplateParser.parse(prompt).grep(Slot).each_with_object([]) do |slot, out|
            seen = out.index { |s| s.name == slot.name }
            if seen.nil? then out << slot
            elsif out[seen].default.nil? then out[seen] = slot.with(name: out[seen].name)
            end
          end
        end

        # Fills the slots from +args+, falling back to defaults.
        #
        # @param args [Hash{String => String}]
        # @return [String]
        # @raise [TemplateError] +:bad_slot+, +:missing_argument+ or +:unknown_argument+
        def render(args = {}) # rubocop:disable Metrics
          args = args.to_h { |k, v| [k.to_s, v.to_s] }
          known = slots
          typo = args.keys.sort.find { |k| known.none? { |s| s.name == k } }
          raise TemplateError.new(:unknown_argument, name: typo) if typo

          TemplateParser.parse(prompt).map do |piece|
            next piece if piece.is_a?(String)

            args.fetch(piece.name) do
              known.find { |s| s.name == piece.name }&.default ||
                raise(TemplateError.new(:missing_argument, name: piece.name))
            end
          end.join
        end

        # Checks the template. +surface+ is the folder it was filed under,
        # +file_stem+ the file it came from.
        #
        # @return [nil]
        # @raise [TemplateError] the first problem found
        def validate(surface: nil, file_stem: nil)
          problem = first_problem(surface, file_stem)
          raise problem if problem

          slots
          nil
        end

        # @return [String] +"<title>" from <repo> by <author>, <license>+
        def attribution
          by = source.author ? " by #{source.author}" : ''
          "\"#{title}\" from #{source.repo}#{by}, #{source.license}"
        end

        private

        def first_problem(surface, file_stem) # rubocop:disable Metrics
          chars = prompt.strip.length
          if id.strip.empty? then TemplateError.new(:missing_id)
          elsif file_stem && file_stem != id then TemplateError.new(:id_mismatch, id: id, file: file_stem)
          elsif surface && surface.to_sym != self.surface
            TemplateError.new(:wrong_surface, expected: surface, found: self.surface)
          elsif title.strip.empty? then TemplateError.new(:empty_title)
          elsif chars < MIN_PROMPT_CHARS then TemplateError.new(:prompt_too_short, chars: chars, min: MIN_PROMPT_CHARS)
          elsif source.repo.strip.empty? || source.license.strip.empty? then TemplateError.new(:missing_source)
          end
        end
      end

      # Reads inline +{argument name="…" default="…"}+ slots, as the Rust
      # +template::parse+. Offsets in errors are byte offsets.
      #
      # @api private
      module TemplateParser
        OPEN = '{argument'

        # @param prompt [String]
        # @return [Array<String, Slot>]
        def self.parse(prompt) # rubocop:disable Metrics/AbcSize,Metrics/MethodLength
          pieces = []
          rest = prompt
          consumed = 0
          while (start = rest.index(OPEN))
            after = rest[(start + OPEN.length)..]
            # +{arguments}+ or +{argumentX+ is text, not a slot.
            unless after.match?(/\A[\s}]/)
              pieces << rest[0, start + OPEN.length]
              consumed += rest[0, start + OPEN.length].bytesize
              rest = after
              next
            end
            offset = consumed + rest[0, start].bytesize
            close = closing_brace(after) || raise(TemplateError.new(:bad_slot, offset: offset,
                                                                               detail: 'slot is not closed'))
            pieces << rest[0, start] if start.positive?
            pieces << attributes(after[0, close], offset)
            used = rest[0, start + OPEN.length + close + 1]
            consumed += used.bytesize
            rest = rest[used.length..]
          end
          pieces << rest unless rest.empty?
          pieces
        end

        # The index of the first +}+ outside quotes.
        def self.closing_brace(text)
          in_quotes = false
          text.each_char.with_index do |c, i|
            in_quotes = !in_quotes if c == '"'
            return i if c == '}' && !in_quotes
          end
          nil
        end

        # Reads +key="value"+ pairs.
        def self.attributes(body, offset) # rubocop:disable Metrics
          bad = ->(detail) { TemplateError.new(:bad_slot, offset: offset, detail: detail) }
          found = {}
          rest = body.lstrip
          until rest.empty?
            key, after = rest.split('=', 2)
            raise bad.call('expected key="value"') if after.nil?

            after = after.lstrip
            raise bad.call('expected a quoted value') unless after.start_with?('"')

            value, tail = after[1..].split('"', 2)
            raise bad.call('unterminated value') if tail.nil?
            raise bad.call("unknown attribute #{key.strip}") unless %w[name default].include?(key.strip)

            found[key.strip] = value
            rest = tail.lstrip
          end
          name = found['name']
          raise bad.call('slot has no name') if name.nil? || name.strip.empty?

          Slot.new(name: name, default: found['default'])
        end
      end

      # A file {Media.load_templates} skipped, and why.
      Rejected = Data.define(:path, :reason)

      # What {Media.load_templates} found: valid templates (image first, then
      # by title) and the files skipped.
      TemplateScan = Data.define(:templates, :rejected)

      # Reads +<root>/image/*.json+ and +<root>/video/*.json+, the Rust
      # +media::load_dir+. A missing folder is skipped; a bad file is
      # reported in {TemplateScan#rejected} instead of failing the load.
      #
      # @param root [String]
      # @return [TemplateScan]
      def self.load_templates(root) # rubocop:disable Metrics/AbcSize,Metrics/MethodLength
        templates = []
        rejected = []
        %i[image video].each do |surface|
          Dir[File.join(root, surface.to_s, '*.json')].select { |p| File.file?(p) }.sort.each do |path|
            templates << load_template(path, surface)
          rescue TemplateError => e
            rejected << Rejected.new(path: path, reason: e)
          end
        end
        TemplateScan.new(templates: templates.sort_by do |t|
          [t.surface == :image ? 0 : 1, t.title]
        end, rejected: rejected)
      end

      # @api private
      def self.load_template(path, surface)
        template = begin
          PromptTemplate.from_h(JSON.parse(File.read(path, encoding: Encoding::UTF_8)))
        rescue JSON::ParserError, ArgumentError, KeyError, TypeError, NoMethodError, SystemCallError => e
          raise TemplateError.new(:unreadable, detail: e.message)
        end
        template.validate(surface: surface, file_stem: File.basename(path, '.json'))
        template
      end
    end
  end
end
