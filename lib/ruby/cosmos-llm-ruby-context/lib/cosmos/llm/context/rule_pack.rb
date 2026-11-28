# frozen_string_literal: true

require_relative 'errors'
require_relative 'plan'

module Cosmos
  module Llm
    # Rule pack types for the prompt plan; see {RuleSet}.
    module Context
      # Rule packs (1104): reusable rule fragments any skill or profile can
      # ask for, resolved by set algebra and lowered into one prompt section.
      # Mirrors Rust's +rule_pack.rs+; the +to_h+/+from_h+ of {RulePack},
      # {RuleSet}, {RuleRequest} and {ResolvedRules} use its serde shape.
      #
      # {RuleSet#resolve} computes
      #
      #   (requires ∪ applies ∪ invariants) − exemptions
      #
      # deduplicated in that order. Slugs match +^[a-z0-9][a-z0-9-]*$+ after
      # trimming and lowercasing. Packs come from the set's in-memory list
      # first, then from +<root>/<slug>.md+ in each root, in order.
      #
      # Two modes: +:lenient+ for runtime (missing packs and malformed slugs
      # are reported in {ResolvedRules}) and +:strict+ for a repository lint
      # (any missing slug not listed in {RuleSet#future}, or any malformed
      # one, raises a {RuleError} naming every one of them).
      #
      # @example
      #   set = RuleSet.new.with_pack(RulePack.new(slug: 'typography', body: 'Use a modular scale.'))
      #                .with_pack(RulePack.new(slug: 'contrast', body: 'Keep text at 4.5:1.'))
      #   req = RuleRequest.new.with_requires('typography', 'contrast').exempt('contrast')
      #   resolved = set.resolve(req)
      #   resolved.slugs                 # => ["typography"]
      #   resolved.to_section.rendered   # includes "### typography"
      module Rules
        # The precedence sentence a resolved rule section carries by default.
        DEFAULT_PRECEDENCE = 'These rules apply to all work below. Where a skill or project instruction sets a ' \
                             'specific value, that value wins; these rules still apply to everything it does ' \
                             'not override.'

        # The label of the section {ResolvedRules#to_section} builds.
        LABEL = 'rule-packs'

        # Resolution modes.
        MODES = %i[lenient strict].freeze

        # @return [Boolean] whether +slug+ is a valid pack name
        def self.valid_slug?(slug) = slug.to_s.match?(/\A[a-z0-9][a-z0-9-]*\z/)

        # Splits off a leading +---+ block: its +checks+ (+[a, b]+ or a +- a+
        # list) and the body. Other keys are ignored; a block that never
        # closes is body.
        #
        # @return [Array(Array<String>, String)]
        def self.split_frontmatter(text)
          text = text.delete_prefix("\uFEFF")
          rest = text.delete_prefix("---\n") if text.start_with?("---\n")
          rest ||= text.delete_prefix("---\r\n") if text.start_with?("---\r\n")
          return [[], text] unless rest

          lines = rest.lines
          close = lines.index { |l| l.rstrip == '---' }
          return [[], text] unless close

          [front_checks(lines[0...close].map(&:rstrip)), lines[(close + 1)..].join]
        end

        # @api private
        def self.front_checks(lines)
          checks = []
          in_list = false
          lines.each do |line|
            if in_list
              item = line.strip
              next checks << unquote(item.delete_prefix('- ')) if item.start_with?('- ')

              in_list = false
            end
            key, value = line.split(':', 2)
            next if value.nil? || key.strip != 'checks'

            value = value.strip
            if value.empty?
              in_list = true
            else
              inner = value.start_with?('[') && value.end_with?(']') ? value[1...-1] : value
              checks.concat(inner.split(',').map { |s| unquote(s) }.reject(&:empty?))
            end
          end
          checks
        end

        # @api private
        def self.unquote(text) = text.strip.gsub(/\A["']+|["']+\z/, '')

        # @api private
        def self.list(values) = values.flatten.map(&:to_s)
      end

      # A strict resolution that did not resolve: wanted slugs with no pack
      # (other than {RuleSet#future} ones) and entries that are not slugs.
      # The message is Rust's +RuleError+ one.
      class RuleError < Error
        # @return [Array<String>]
        attr_reader :missing

        # @return [Array<String>]
        attr_reader :invalid

        def initialize(missing, invalid)
          @missing = missing.freeze
          @invalid = invalid.freeze
          parts = []
          parts << "unresolved rule packs: #{missing.join(', ')}" unless missing.empty?
          parts << "malformed rule pack slugs: #{invalid.join(', ')}" unless invalid.empty?
          super(parts.join('; '))
        end
      end

      # A machine check attached to a pack, by id. The receiver looks it up.
      CheckRef = Data.define(:id) do
        def initialize(id:) = super(id: id.to_s)

        # @return [Hash]
        def to_h = { 'id' => id }

        # @return [CheckRef]
        def self.from_h(hash) = new(id: Plan.required(hash, :id))
      end

      # One rule fragment: a slug, the rules as markdown, optional check
      # references and the file it was read from.
      RulePack = Data.define(:slug, :body, :checks, :source) do
        def initialize(slug:, body:, checks: [], source: nil)
          super(slug: slug.to_s, body: body.to_s,
                checks: checks.map { |c| c.is_a?(CheckRef) ? c : CheckRef.from_h(c) }.freeze, source: source&.to_s)
        end

        # @return [RulePack] with a check reference added
        def with_check(check) = with(checks: checks + [check.is_a?(CheckRef) ? check : CheckRef.new(id: check)])

        # Parses a pack file: an optional frontmatter block whose +checks+
        # key gives check ids, then the body (trimmed).
        #
        # @example
        #   p = RulePack.parse('slop', "---\nchecks: [anti-slop/p0]\n---\nNo emoji icons.\n")
        #   p.checks.map(&:id) # => ["anti-slop/p0"]
        #   p.body             # => "No emoji icons."
        #
        # @return [RulePack]
        def self.parse(slug, text)
          checks, body = Rules.split_frontmatter(text)
          new(slug: slug, body: body.strip, checks: checks.map { |id| CheckRef.new(id: id) })
        end

        # @return [Hash] the Rust serde shape
        def to_h
          hash = { 'slug' => slug, 'body' => body }
          hash['checks'] = checks.map(&:to_h) unless checks.empty?
          hash['source'] = source if source
          hash
        end

        # @return [RulePack]
        def self.from_h(hash)
          new(slug: Plan.required(hash, :slug), body: Plan.required(hash, :body),
              checks: Plan.fetch(hash, :checks) || [], source: Plan.fetch(hash, :source))
        end
      end

      # Which packs a run wants: +requires+ (the skill in use), +applies+
      # (the design system, brand or profile), +invariants+ (always on for
      # this kind of run) and +exemptions+ (removed from all of them).
      RuleRequest = Data.define(:requires, :applies, :invariants, :exemptions) do
        def initialize(requires: [], applies: [], invariants: [], exemptions: [])
          super(requires: Rules.list(requires).freeze, applies: Rules.list(applies).freeze,
                invariants: Rules.list(invariants).freeze, exemptions: Rules.list(exemptions).freeze)
        end

        # @return [RuleRequest] with slugs the skill requires added (Rust's +requires+)
        def with_requires(*slugs) = with(requires: requires + Rules.list(slugs))

        # @return [RuleRequest] with slugs the design system or profile applies added
        def with_applies(*slugs) = with(applies: applies + Rules.list(slugs))

        # @return [RuleRequest] with runtime invariants added
        def with_invariants(*slugs) = with(invariants: invariants + Rules.list(slugs))

        # @return [RuleRequest] with exemptions added
        def exempt(*slugs) = with(exemptions: exemptions + Rules.list(slugs))

        # The wanted slugs, normalised: +(requires ∪ applies ∪ invariants) −
        # exemptions+, first occurrence kept; the exempted ones; and the
        # entries that are not valid slugs (from any list, as given, in
        # order, deduplicated).
        #
        # @return [Array(Array<String>, Array<String>, Array<String>)]
        def wanted
          invalid = []
          norm = lambda do |raw|
            slug = raw.strip.downcase(:ascii)
            next slug if Rules.valid_slug?(slug)

            invalid << raw unless invalid.include?(raw)
            nil
          end
          exempt = exemptions.filter_map(&norm)
          wanted = []
          exempted = []
          (requires + applies + invariants).filter_map(&norm).uniq.each do |slug|
            (exempt.include?(slug) ? exempted : wanted) << slug
          end
          [wanted, exempted, invalid]
        end

        # @return [Hash] the Rust serde shape
        def to_h
          %w[requires applies invariants exemptions].each_with_object({}) do |key, hash|
            value = public_send(key)
            hash[key] = value unless value.empty?
          end
        end

        # @return [RuleRequest]
        def self.from_h(hash)
          new(requires: Plan.fetch(hash, :requires) || [], applies: Plan.fetch(hash, :applies) || [],
              invariants: Plan.fetch(hash, :invariants) || [], exemptions: Plan.fetch(hash, :exemptions) || [])
        end
      end

      # What {RuleSet#resolve} found: the packs in request order, wanted
      # slugs with no pack, slugs an exemption removed, and entries that are
      # not valid slugs.
      ResolvedRules = Data.define(:packs, :missing, :exempted, :invalid) do
        def initialize(packs: [], missing: [], exempted: [], invalid: [])
          super(packs: packs.map { |p| p.is_a?(RulePack) ? p : RulePack.from_h(p) }.freeze,
                missing: missing.map(&:to_s).freeze, exempted: exempted.map(&:to_s).freeze,
                invalid: invalid.map(&:to_s).freeze)
        end

        # @return [Array<String>] the slugs that resolved, in order
        def slugs = packs.map(&:slug)

        # @return [Array<CheckRef>] every check the packs point at, deduplicated, in order
        def checks = packs.flat_map(&:checks).uniq

        # The packs as markdown: +### slug+, a blank line and the body for
        # each, joined by +---+ rules.
        #
        # @return [String]
        def text = packs.map { |p| "### #{p.slug}\n\n#{p.body.strip}" }.join("\n\n---\n\n")

        # One +:rule_pack+ section labelled +rule-packs+, carrying
        # +precedence+; nil when nothing resolved.
        #
        # @param precedence [String]
        # @return [PromptSection, nil]
        def to_section(precedence: Rules::DEFAULT_PRECEDENCE)
          return nil if packs.empty?

          PromptSection.text(:rule_pack, text, label: Rules::LABEL, precedence: precedence)
        end

        # @return [Hash] the Rust serde shape
        def to_h
          hash = { 'packs' => packs.map(&:to_h) }
          hash['missing'] = missing unless missing.empty?
          hash['exempted'] = exempted unless exempted.empty?
          hash['invalid'] = invalid unless invalid.empty?
          hash
        end

        # @return [ResolvedRules]
        def self.from_h(hash)
          new(packs: Plan.fetch(hash, :packs) || [], missing: Plan.fetch(hash, :missing) || [],
              exempted: Plan.fetch(hash, :exempted) || [], invalid: Plan.fetch(hash, :invalid) || [])
        end
      end

      # Where packs come from: packs held in memory (searched first),
      # directories of +<slug>.md+ files (searched in order), and +future+
      # slugs that may be missing in strict mode (deliberate forward
      # references to packs not written yet).
      RuleSet = Data.define(:packs, :roots, :future) do
        def initialize(packs: [], roots: [], future: [])
          super(packs: packs.map { |p| p.is_a?(RulePack) ? p : RulePack.from_h(p) }.freeze,
                roots: roots.map(&:to_s).freeze, future: future.map(&:to_s).freeze)
        end

        # @return [RuleSet] with an in-memory pack added
        def with_pack(pack) = with(packs: packs + [pack])

        # @return [RuleSet] with a root searched after the ones before it
        def with_root(root) = with(roots: roots + [root.to_s])

        # @return [RuleSet] with +slug+ listed as a deliberate forward reference
        def with_future(slug) = with(future: future + [slug.to_s])

        # The pack +slug+: in memory, else the first +<root>/<slug>.md+ that
        # reads. A pack whose body is empty counts as not found, and an
        # in-memory pack hides the roots even then.
        #
        # @return [RulePack, nil]
        def find(slug)
          slug = slug.to_s
          if (pack = packs.find { |p| p.slug == slug })
            return pack.body.strip.empty? ? nil : pack
          end
          return nil unless Rules.valid_slug?(slug)

          roots.each do |root|
            pack = read_pack(root, slug)
            return pack if pack
          end
          nil
        end

        # Resolves +request+: +(requires ∪ applies ∪ invariants) −
        # exemptions+, looked up in this set. Only the wanted slugs are read.
        #
        # @param request [RuleRequest]
        # @param mode [Symbol] +:lenient+ or +:strict+
        # @raise [RuleError] only in strict mode, listing every missing slug
        #   (other than {#future} ones) and every malformed one
        # @return [ResolvedRules]
        def resolve(request, mode: :lenient)
          mode = Plan.symbol(mode, Rules::MODES, 'rule mode')
          wanted, exempted, invalid = request.wanted
          found, missing = wanted.map { |slug| [slug, find(slug)] }.partition { |_, pack| pack }
          missing = missing.map(&:first)
          if mode == :strict
            unresolved = missing.reject { |s| future.include?(s) }
            raise RuleError.new(unresolved, invalid) unless unresolved.empty? && invalid.empty?
          end
          ResolvedRules.new(packs: found.map(&:last), missing: missing, exempted: exempted, invalid: invalid)
        end

        # @return [Hash] the Rust serde shape
        def to_h
          hash = {}
          hash['packs'] = packs.map(&:to_h) unless packs.empty?
          hash['roots'] = roots unless roots.empty?
          hash['future'] = future unless future.empty?
          hash
        end

        # @return [RuleSet]
        def self.from_h(hash)
          new(packs: Plan.fetch(hash, :packs) || [], roots: Plan.fetch(hash, :roots) || [],
              future: Plan.fetch(hash, :future) || [])
        end

        private

        # +slug+ is validated, so it cannot climb out of +root+.
        def read_pack(root, slug)
          path = File.join(root, "#{slug}.md")
          text = File.read(path, mode: 'rb').force_encoding(Encoding::UTF_8)
          return nil unless text.valid_encoding?

          pack = RulePack.parse(slug, text)
          pack.body.empty? ? nil : pack.with(source: path)
        rescue SystemCallError, IOError
          nil
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
