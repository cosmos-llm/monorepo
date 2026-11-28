# frozen_string_literal: true

require 'json'
require 'cosmos/llm/message'
require_relative 'errors'

module Cosmos
  module Llm
    module Context
      # The prompt plan: the system prompt as an ordered list of typed
      # sections, before it is text. It mirrors the Rust +PromptPlan+
      # (+cosmos-llm-rust-context/src/plan.rs+); {PromptPlan#to_h} and
      # {PromptPlan.from_h} use its serde shape, so the Rust golden fixtures
      # load here unchanged.
      #
      # Two passes run before rendering, both plan to plan:
      #
      # - {PromptPlan#for_profile} drops the sections whose {ProfilePredicate}
      #   does not hold for the run's {RunProfile}.
      # - {PromptPlan#ordered} sorts the sections into cache order: head, then
      #   the stability tiers from most to least stable, then tail. The sort
      #   is stable within a tier.
      #
      # {PromptPlan#prepare} runs both. {PromptPlan#render} gives the text and
      # {PromptPlan#to_messages} gives client {Cosmos::Llm::Message} values.
      #
      # One Ruby extension: a section may carry a +role+ (+:user+ or
      # +:assistant+) so the context DSL can lower conversation blocks too.
      # It is written only when it is not +:system+, so plans made of system
      # sections, which is every Rust plan, have exactly the Rust shape.
      module Plan
        # What a section is for.
        SECTION_KINDS = %i[base tool_guidance instructions environment reminder memory skill
                           rule_pack catalog_index mode override].freeze

        # How often a section changes, most stable first.
        STABILITIES = %i[static session conversation turn].freeze

        # Where a section sits relative to the stability tiers, in order.
        POSITIONS = %i[head normal tail].freeze

        # Roles a section can have. Only +:system+ sections are the system prompt.
        ROLES = %i[system user assistant].freeze

        # Cache hints. +:ephemeral+ is the only one Rust has; +:ephemeral_long+
        # is the client's one-hour hint and does not load in Rust.
        CACHE_HINTS = %i[ephemeral ephemeral_long].freeze

        # @api private
        def self.fetch(hash, key)
          hash.key?(key.to_s) ? hash[key.to_s] : hash[key.to_sym]
        end

        # @api private
        def self.symbol(value, allowed, what)
          sym = value.to_sym
          raise ArgumentError, "unknown #{what} #{value.inspect}" unless allowed.include?(sym)

          sym
        end

        # Normalizes a cache hint: +true+ means +:ephemeral+; a +{type:}+ hash
        # is read as Rust writes it.
        #
        # @api private
        def self.cache_hint(value)
          case value
          when nil, false then nil
          when true then :ephemeral
          when Hash then symbol(fetch(value, :type), CACHE_HINTS, 'cache hint')
          else symbol(value, CACHE_HINTS, 'cache hint')
          end
        end

        # @api private
        def self.required(hash, key)
          value = fetch(hash, key)
          raise ArgumentError, "missing #{key}" if value.nil?

          value
        end
      end

      # A plan that cannot be ordered: a head section with turn stability
      # would sit in front of the cached prefix and change it every turn.
      class PlanError < Error
        # @return [Integer] the section's index in the plan
        attr_reader :index

        # @return [Symbol] its kind
        attr_reader :kind

        def initialize(index, kind)
          @index = index
          @kind = kind
          super("section #{index} (#{kind}) is at the head but changes every turn")
        end
      end

      # What a run can do, which decides the sections it gets.
      #
      # +signals+ is kept sorted and unique, as Rust's +BTreeSet+ is.
      #
      # @example
      #   ask = RunProfile.text_only.with_mode('ask')
      #   ProfilePredicate.tools.holds?(ask)       # => false
      #   ProfilePredicate.mode('ask').holds?(ask) # => true
      RunProfile = Data.define(:tools, :mode, :modalities, :signals) do
        def initialize(tools:, mode: nil, modalities: [], signals: [])
          super(tools: tools ? true : false, mode: mode&.to_s, modalities: modalities.map(&:to_s).freeze,
                signals: signals.map(&:to_s).uniq.sort.freeze)
        end

        # @return [RunProfile] a run with tools
        def self.with_tools = new(tools: true)

        # @return [RunProfile] a run without tools
        def self.text_only = new(tools: false)

        # @return [RunProfile]
        def with_mode(mode) = with(mode: mode.to_s)

        # @return [RunProfile]
        def with_modality(modality) = with(modalities: (modalities + [modality.to_s]).freeze)

        # @return [RunProfile]
        def with_signal(signal) = with_signals([signal])

        # @return [RunProfile]
        def with_signals(names) = with(signals: (signals + names.map(&:to_s)).uniq.sort.freeze)

        # @return [Hash] the Rust serde shape
        def to_h
          hash = { 'tools' => tools }
          hash['mode'] = mode if mode
          hash['modalities'] = modalities unless modalities.empty?
          hash['signals'] = signals unless signals.empty?
          hash
        end

        # @param hash [Hash] string or symbol keys
        # @return [RunProfile]
        def self.from_h(hash)
          new(tools: Plan.required(hash, :tools), mode: Plan.fetch(hash, :mode),
              modalities: Plan.fetch(hash, :modalities) || [], signals: Plan.fetch(hash, :signals) || [])
        end
      end

      # A condition on the {RunProfile} that a section needs to be included.
      #
      # +type+ is one of {TYPES}; +value+ is the mode, modality or signal
      # name, an array of predicates for +:all+ / +:any+, or one predicate
      # for +:not+.
      ProfilePredicate = Data.define(:type, :value) do
        def initialize(type:, value: nil)
          super(type: Plan.symbol(type, ProfilePredicate::TYPES, 'predicate'),
                value: value.is_a?(Array) ? value.freeze : value)
        end

        # @return [ProfilePredicate] every run
        def self.always = new(type: :always)

        # @return [ProfilePredicate] runs with tools
        def self.tools = new(type: :tools)

        # @return [ProfilePredicate] runs without tools
        def self.no_tools = new(type: :no_tools)

        # @return [ProfilePredicate] runs in +mode+
        def self.mode(mode) = new(type: :mode, value: mode.to_s)

        # @return [ProfilePredicate] runs that accept +modality+
        def self.modality(modality) = new(type: :modality, value: modality.to_s)

        # @return [ProfilePredicate] runs where intent signal +name+ has fired
        def self.signal(name) = new(type: :signal, value: name.to_s)

        # @return [ProfilePredicate] every predicate holds
        def self.all(*preds) = new(type: :all, value: preds.flatten)

        # @return [ProfilePredicate] at least one predicate holds
        def self.any(*preds) = new(type: :any, value: preds.flatten)

        # @return [ProfilePredicate] +pred+ does not hold
        def self.negate(pred) = new(type: :not, value: pred)

        # Coerces a predicate, a hash, or a bare type symbol (+:tools+).
        #
        # @return [ProfilePredicate]
        def self.coerce(value)
          case value
          when ProfilePredicate then value
          when nil then always
          when Hash then from_h(value)
          else new(type: value)
          end
        end

        # @param profile [RunProfile]
        # @return [Boolean]
        def holds?(profile)
          case type
          when :always then true
          when :tools then profile.tools
          when :no_tools then !profile.tools
          when :mode then profile.mode == value
          when :modality then profile.modalities.include?(value)
          when :signal then profile.signals.include?(value)
          when :all then value.all? { |p| p.holds?(profile) }
          when :any then value.any? { |p| p.holds?(profile) }
          when :not then !value.holds?(profile)
          end
        end

        # @return [Boolean]
        def always? = type == :always

        # @return [Hash] the tagged Rust serde shape
        def to_h
          hash = { 'type' => type.to_s }
          case type
          when :mode then hash['mode'] = value
          when :modality then hash['modality'] = value
          when :signal then hash['name'] = value
          when :all, :any then hash['of'] = value.map(&:to_h)
          when :not then hash['of'] = value.to_h
          end
          hash
        end

        # @param hash [Hash]
        # @return [ProfilePredicate]
        def self.from_h(hash)
          type = Plan.symbol(Plan.required(hash, :type), ProfilePredicate::TYPES, 'predicate')
          case type
          when :mode then mode(Plan.required(hash, :mode))
          when :modality then modality(Plan.required(hash, :modality))
          when :signal then signal(Plan.required(hash, :name))
          when :all, :any then new(type: type, value: Plan.required(hash, :of).map { |p| from_h(p) })
          when :not then negate(from_h(Plan.required(hash, :of)))
          else new(type: type)
          end
        end
      end

      # Predicate types, as Rust tags them.
      ProfilePredicate::TYPES = %i[always tools no_tools mode modality signal all any not].freeze

      # One piece of a section's content. Text is the only kind today, as in Rust.
      module PromptBlock
        # Plain text.
        Text = Data.define(:text) do
          def initialize(text:)
            super(text: text.to_s)
          end

          # @return [Hash]
          def to_h = { 'type' => 'text', 'text' => text }
        end

        # @return [Text]
        def self.text(text) = Text.new(text: text)

        # Reads a block. An unknown type is skipped with a warning (nil), so a
        # plan written by a newer producer still loads.
        #
        # @return [Text, nil]
        def self.from_h(hash)
          case (type = Plan.fetch(hash, :type))
          when 'text' then Text.new(text: Plan.fetch(hash, :text))
          else
            warn "cosmos-llm-context: skipping unknown prompt block type #{type.inspect}"
            nil
          end
        end
      end

      # A typed, ordered piece of the system prompt.
      #
      # @example
      #   s = PromptSection.text(:skill, 'Use tokens.', precedence: 'Project instructions win.')
      #   s.rendered # => "Project instructions win.\nUse tokens."
      PromptSection = Data.define(:kind, :source, :label, :content, :cache, :stability, :precedence,
                                  :position, :requires, :role) do
        def initialize(kind:, content:, stability:, source: nil, label: nil, cache: nil, precedence: nil,
                       position: :normal, requires: ProfilePredicate.always, role: :system)
          super(kind: Plan.symbol(kind, Plan::SECTION_KINDS, 'section kind'), source: source&.to_s,
                label: label&.to_s, content: Array(content).freeze, cache: Plan.cache_hint(cache),
                stability: Plan.symbol(stability, Plan::STABILITIES, 'stability'), precedence: precedence,
                position: Plan.symbol(position, Plan::POSITIONS, 'position'),
                requires: ProfilePredicate.coerce(requires), role: Plan.symbol(role, Plan::ROLES, 'role'))
        end

        # A one-block text section with the defaults for +kind+ (as Rust's
        # +PromptSection::text+): +base+, +tool_guidance+, +rule_pack+ and
        # +override+ are static, +mode+ is conversation, +reminder+ is turn,
        # the rest are session; +override+ sits at the head; +tool_guidance+
        # requires tools. Keyword options override any field.
        #
        # @return [PromptSection]
        def self.text(kind, text, **options)
          kind = Plan.symbol(kind, Plan::SECTION_KINDS, 'section kind')
          new(kind: kind, content: [PromptBlock.text(text)], stability: default_stability(kind),
              position: kind == :override ? :head : :normal,
              requires: kind == :tool_guidance ? ProfilePredicate.tools : ProfilePredicate.always, **options)
        end

        # @return [Symbol] the stability +text+ gives a kind
        def self.default_stability(kind)
          case kind
          when :base, :tool_guidance, :rule_pack, :override then :static
          when :mode then :conversation
          when :reminder then :turn
          else :session
          end
        end

        # @return [Boolean] whether the section is part of the system prompt
        def system? = role == :system

        # The precedence sentence, if any, then the blocks, joined by newlines.
        #
        # @return [String]
        def rendered
          ([precedence].compact + content.map(&:text)).join("\n")
        end

        # @return [Hash] the Rust serde shape; defaults are left out as Rust leaves them
        def to_h
          hash = { 'kind' => kind.to_s }
          hash['source'] = source if source
          hash['label'] = label if label
          hash['content'] = content.map(&:to_h)
          hash['cache'] = { 'type' => cache.to_s } if cache
          hash['stability'] = stability.to_s
          hash['precedence'] = precedence if precedence
          hash['position'] = position.to_s unless position == :normal
          hash['requires'] = requires.to_h unless requires.always?
          hash['role'] = role.to_s unless system?
          hash
        end

        # Reads a section. Missing optional fields take Rust's serde defaults
        # (normal position, always), not the per-kind defaults of {.text}.
        #
        # @return [PromptSection]
        def self.from_h(hash)
          get = ->(key) { Plan.fetch(hash, key) }
          new(kind: Plan.required(hash, :kind), source: get[:source], label: get[:label],
              content: Plan.required(hash, :content).filter_map { |b| PromptBlock.from_h(b) },
              cache: get[:cache], stability: Plan.required(hash, :stability), precedence: get[:precedence],
              position: get[:position] || :normal, requires: get[:requires], role: get[:role] || :system)
        end
      end

      # An ordered list of sections: the system prompt before it is text.
      #
      # @example
      #   plan = PromptPlan.new
      #                    .with_section(PromptSection.text(:base, 'Base.'))
      #                    .with_section(PromptSection.text(:environment, 'cwd: /x'))
      #   plan.render # => "Base.\n\ncwd: /x"
      PromptPlan = Data.define(:sections) do
        def initialize(sections: [])
          super(sections: sections.freeze)
        end

        # @return [PromptPlan] with +section+ appended
        def with_section(section) = with(sections: sections + [section])

        # @return [Array<PromptSection>] the sections that make up the system prompt
        def system_sections = sections.select(&:system?)

        # Keeps only the sections whose predicate holds. Order is unchanged.
        #
        # @param profile [RunProfile]
        # @return [PromptPlan]
        def for_profile(profile) = with(sections: sections.select { |s| s.requires.holds?(profile) })

        # @return [Boolean] whether {#validate!} would pass
        def valid?
          validate!
          true
        rescue PlanError
          false
        end

        # @raise [PlanError] for the first head section with turn stability
        # @return [self]
        def validate!
          index = sections.index { |s| s.position == :head && s.stability == :turn }
          raise PlanError.new(index, sections[index].kind) if index

          self
        end

        # The plan in cache order: head, then static, session, conversation and
        # turn, then tail; stable within a tier. Non-system sections keep
        # their order and follow the system ones.
        #
        # @raise [PlanError] as {#validate!}
        # @return [PromptPlan]
        def ordered
          validate!
          sorted = system_sections.each_with_index.sort_by do |s, i|
            [Plan::POSITIONS.index(s.position), Plan::STABILITIES.index(s.stability), i]
          end
          with(sections: sorted.map(&:first) + sections.reject(&:system?))
        end

        # {#for_profile}, then {#ordered}: the plan as it goes to the renderer.
        #
        # @raise [PlanError]
        # @return [PromptPlan]
        def prepare(profile) = for_profile(profile).ordered

        # The system prompt: system section texts separated by blank lines,
        # in stored order, skipping empty ones.
        #
        # @return [String]
        def render
          system_sections.map(&:rendered).reject(&:empty?).join("\n\n")
        end

        # @param format [Symbol] +:text+ ({#render}) or +:json+ ({#to_h} as JSON)
        # @return [String]
        def to_s(format = :text)
          case format.to_sym
          when :text then render
          when :json then JSON.pretty_generate(to_h)
          else raise RendererNotFoundError, "Unknown plan format: #{format}. Available formats: text, json"
          end
        end

        # @return [Array<Integer>] indices of sections that end a cached prefix
        def cache_breakpoints = sections.each_index.select { |i| sections[i].cache }

        # @return [Array<Array(Symbol, Integer)>] each section's kind and rendered bytes
        def section_sizes = sections.map { |s| [s.kind, s.rendered.bytesize] }

        # A rough token count: four characters per token, rounded up, over
        # every section that renders to text.
        #
        # @return [Integer]
        def token_estimate
          sections.sum { |s| (s.rendered.length / 4.0).ceil }
        end

        # Lowers the plan to client messages, in stored order (run
        # {#prepare} first for cache order).
        #
        # System sections become one +:system+ message with one text block
        # per non-empty section, so a section's cache hint marks exactly its
        # block. Other sections become +:user+ / +:assistant+ messages, with
        # consecutive sections of the same role sharing one message.
        #
        # @return [Array<Cosmos::Llm::Message>]
        def to_messages
          groups = []
          system = system_sections.filter_map { |s| text_block(s) }
          groups << [:system, system] unless system.empty?
          sections.reject(&:system?).each do |s|
            block = text_block(s) or next
            if groups.last && groups.last[0] == s.role && s.role != :system
              groups.last[1] << block
            else
              groups << [s.role, [block]]
            end
          end
          groups.map { |role, blocks| Cosmos::Llm::Message.new(role: role, content: blocks) }
        end

        # @return [Hash] the Rust serde shape
        def to_h = { 'sections' => sections.map(&:to_h) }

        # @return [String]
        def to_json(*args) = to_h.to_json(*args)

        # @param hash [Hash]
        # @return [PromptPlan]
        def self.from_h(hash)
          new(sections: (Plan.fetch(hash, :sections) || []).map { |s| PromptSection.from_h(s) })
        end

        # @param json [String]
        # @return [PromptPlan]
        def self.from_json(json) = from_h(JSON.parse(json))

        private

        def text_block(section)
          text = section.rendered
          return nil if text.empty?

          Cosmos::Llm::Block::Text.new(text: text, cache: section.cache)
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
