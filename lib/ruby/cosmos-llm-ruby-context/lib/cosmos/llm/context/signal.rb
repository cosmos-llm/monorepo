# frozen_string_literal: true

require_relative 'errors'
require_relative 'plan'

module Cosmos
  module Llm
    # Intent signal types for the prompt plan; see {Signals}.
    module Context
      # Intent signals (1102): include a large section only once the user asks
      # for it, then keep it for the rest of the conversation. Mirrors the
      # Rust +signal.rs+ in +cosmos-llm-rust-context+; the +to_h+/+from_h+ of
      # {IntentSignal}, {Utterance} and {SignalLatch} use its serde shape, so
      # the Rust golden fixtures load here unchanged.
      #
      # An {IntentSignal} is a named, data-only {Detector} that runs over the
      # text the user wrote ({Signals.user_authored_text}), never over the
      # assistant's turns or tool results. A {SignalLatch}, stored with the
      # conversation, remembers which signals have fired. It only grows: once
      # a signal fires it stays on, so the section it gates costs one cache
      # miss when it appears and none after.
      #
      # The plan reads the latch through the {RunProfile}: put the fired names
      # in {RunProfile#signals} and gate sections with
      # {ProfilePredicate.signal}. {PromptPlan#gate_on_signals} does the
      # gating for every section an {IntentSignal#gates} names, and moves it
      # to at least +:conversation+ stability, so it lands after the static
      # and session prefix.
      #
      # Detectors are meant to be generous. A false positive costs a few
      # hundred tokens; a false negative leaves the model without the
      # guidance it needed.
      #
      # @example
      #   deck = IntentSignal.new(name: 'deck', detector: Detector.any_of('slides', 'deck'))
      #                      .gating(SectionKey.labelled(:skill, 'deck'))
      #   plan = PromptPlan.new
      #                    .with_section(PromptSection.text(:base, 'Base.'))
      #                    .with_section(PromptSection.text(:skill, 'Deck rules.', label: 'deck'))
      #                    .gate_on_signals([deck])
      #   update = SignalLatch.new.update([Utterance.user('Make me some slides.')], [deck])
      #   update.changed? # => true
      #   profile = RunProfile.with_tools.with_signals(update.latch.fired)
      #   plan.prepare(profile).render # => "Base.\n\nDeck rules."
      module Signals
        # Who can write an {Utterance}.
        SPEAKERS = %i[user assistant system tool].freeze

        # Regex flags a {Detector::Regex} accepts, as Rust's +regex+ crate
        # reads them.
        REGEX_FLAGS = %w[i m s x U].freeze

        # The text the user wrote: every non-synthetic +:user+ utterance,
        # joined by newlines. Assistant, system and tool text is left out, so
        # the model saying "slides" never fires a deck signal.
        #
        # @param utterances [Array<Utterance, Cosmos::Llm::Message, Hash>]
        #   messages are lowered with {Utterance.from_messages}
        # @return [String]
        # @example
        #   Signals.user_authored_text([Utterance.user('Fix the build.'), Utterance.assistant('Slides?'),
        #                               Utterance.user('Context is 90% full.', synthetic: true),
        #                               Utterance.user('Thanks.')])
        #   # => "Fix the build.\nThanks."
        def self.user_authored_text(utterances)
          Utterance.coerce_list(utterances).select { |u| u.role == :user && !u.synthetic }.map(&:text).join("\n")
        end

        # Compiles a Rust-syntax pattern into a Ruby +Regexp+ that matches the
        # same texts.
        #
        # Rust's +regex+ and Ruby's Onigmo differ in ways that change whether
        # a pattern matches, so the pattern is translated first:
        #
        # - It is compiled with +(?u)+, so +\w+, +\d+, +\s+ and +\b+ are
        #   Unicode-aware as they are in Rust.
        # - Without the +m+ flag, +^+ and +$+ outside a class become +\A+ and
        #   +\z+: in Rust they match only at the ends of the text, in Ruby at
        #   every line. Inline +(?m)+ / +(?-m)+ groups are followed.
        # - Rust's +s+ (dot matches newline) is Ruby's +m+, in the flags and
        #   in inline groups; Rust's +m+ and +U+ leave Ruby's inline flags.
        #   +U+ (swap greed) never changes whether a pattern matches, so it is
        #   accepted and dropped.
        # - +(?P<name>+ becomes +(?<name>+, and +\pL+ becomes +\p{L}+.
        #
        # Known gaps: Ruby folds case fully (+(?i)ß+ matches +SS+; Rust's
        # simple folding does not), and in +x+ mode Rust also ignores
        # whitespace inside a class. Ruby accepts some syntax Rust rejects
        # (lookaround, backreferences); such a pattern runs here but fails in
        # Rust, so keep shared detectors to the common subset.
        #
        # @param signal [String] names the signal in errors
        # @param pattern [String]
        # @param flags [String]
        # @raise [SignalError] +:bad_flag+ or +:bad_pattern+
        # @return [Regexp]
        def self.compile(signal, pattern, flags = '')
          options = 0
          multi_line = false
          flags.to_s.each_char do |f|
            case f
            when 'i' then options |= Regexp::IGNORECASE
            when 'm' then multi_line = true
            when 's' then options |= Regexp::MULTILINE
            when 'x' then options |= Regexp::EXTENDED
            when 'U' then nil
            else raise SignalError.new(:bad_flag, signal, "unknown regex flag #{f.inspect.tr('"', "'")}")
            end
          end
          source = PatternTranslator.new(pattern.to_s, multi_line: multi_line,
                                                       extended: options.anybits?(Regexp::EXTENDED)).translate
          Regexp.new("(?u)#{source}", options)
        rescue RegexpError => e
          raise SignalError.new(:bad_pattern, signal, "bad pattern: #{e.message}")
        end

        # Rewrites a Rust pattern into Onigmo syntax. See {Signals.compile}.
        #
        # @api private
        class PatternTranslator
          def initialize(pattern, multi_line:, extended:)
            @chars = pattern.chars
            @i = 0
            @out = +''
            # One multi-line and one extended state per open group.
            @stack = [[multi_line, extended]]
          end

          # @return [String]
          def translate
            while @i < @chars.length
              c = @chars[@i]
              case c
              when '\\' then escape
              when '[' then char_class
              when '(' then open_group
              when ')' then close_group
              when '^' then anchor('\A', '^')
              when '$' then anchor('\z', '$')
              when '#' then extended? ? comment : emit(c)
              else emit(c)
              end
            end
            @out
          end

          private

          def multi_line? = @stack.last[0]

          def extended? = @stack.last[1]

          def emit(text, advance = 1)
            @out << text
            @i += advance
          end

          def anchor(single, multi) = emit(multi_line? ? multi : single)

          # +\pL+ (one-letter class) needs braces in Ruby; other escapes
          # carry over as they are.
          def escape
            nxt = @chars[@i + 1]
            if %w[p P].include?(nxt) && @chars[@i + 2] && @chars[@i + 2] != '{'
              emit("\\#{nxt}{#{@chars[@i + 2]}}", 3)
            else
              emit("\\#{nxt}", nxt ? 2 : 1)
            end
          end

          def comment
            emit(@chars[@i]) while @i < @chars.length && @chars[@i] != "\n"
          end

          # Copies a class verbatim (nested classes included), translating
          # only +\pL+. A +]+ first in the class is a literal, as in Rust.
          def char_class
            emit('[')
            emit('^') if @chars[@i] == '^'
            emit('\]') if @chars[@i] == ']'
            depth = 1
            while @i < @chars.length && depth.positive?
              case @chars[@i]
              when '\\' then escape
              when '['
                depth += 1
                emit('[')
              when ']'
                depth -= 1
                emit(']')
              else emit(@chars[@i])
              end
            end
          end

          def open_group
            @stack.push(@stack.last.dup)
            return emit('(') unless @chars[@i + 1] == '?'

            rest = @chars[(@i + 2)..].join
            if rest.start_with?('P<')
              emit('(?<', 4)
            elsif (m = rest.match(/\A([imsxU-]*)([:)])/))
              flag_group(m[1], m[2])
            else
              emit('(?', 2)
            end
          end

          def close_group
            @stack.pop if @stack.length > 1
            emit(')')
          end

          # +(?flags)+ applies to the rest of the enclosing group; +(?flags:+
          # opens a group. Rust's +s+ is Ruby's +m+; +m+ and +U+ are tracked
          # or dropped here, not passed on.
          def flag_group(flags, terminator)
            on, off = flags.split('-', 2).map(&:to_s)
            off ||= ''
            state = @stack.last
            state[0] = true if on.include?('m')
            state[0] = false if off.include?('m')
            state[1] = true if on.include?('x')
            state[1] = false if off.include?('x')
            ruby = ->(set) { set.delete('mU').tr('s', 'm') }
            on = ruby.call(on)
            off = ruby.call(off)
            text = on + (off.empty? ? '' : "-#{off}")
            consumed = 2 + flags.length + 1
            if terminator == ')'
              # A bare flag group changes the enclosing group, not a new one.
              @stack.pop
              @stack.last.replace(state)
              emit(text.empty? ? '' : "(?#{text})", consumed)
            else
              emit("(?#{text}:", consumed)
            end
          end
        end
      end

      # A detector that cannot run, or an object that does not serialize.
      # +reason+ is +:bad_pattern+ or +:bad_flag+; the message names the
      # signal, as Rust's +SignalError+ does.
      class SignalError < Error
        # @return [Symbol]
        attr_reader :reason

        # @return [String] the signal's name
        attr_reader :signal

        def initialize(reason, signal, detail)
          @reason = reason
          @signal = signal.to_s
          super("signal #{@signal}: #{detail}")
        end
      end

      # One turn's text, as signal detection sees it.
      #
      # Lower messages into these with {.from_messages}: text blocks only,
      # tool results as +:tool+, and anything the host wrote on the user's
      # behalf (a context warning, a resumed-session note) marked
      # +synthetic+.
      #
      # @example
      #   Utterance.user('Make a deck.').to_h # => { 'role' => 'user', 'text' => 'Make a deck.' }
      Utterance = Data.define(:role, :text, :synthetic) do
        def initialize(role:, text:, synthetic: false)
          super(role: Plan.symbol(role, Signals::SPEAKERS, 'speaker'), text: text.to_s,
                synthetic: synthetic ? true : false)
        end

        # @return [Utterance] text the user wrote (+synthetic: true+ when the host wrote it for them)
        def self.user(text, synthetic: false) = new(role: :user, text: text, synthetic: synthetic)

        # @return [Utterance] text the model wrote
        def self.assistant(text) = new(role: :assistant, text: text)

        # @return [Utterance] a copy marked as written by the host; never scanned
        def as_synthetic = with(synthetic: true)

        # @return [Boolean] whether the host wrote it
        def synthetic? = synthetic

        # Lowers client messages. A user message's text blocks become one
        # +:user+ utterance and its tool results +:tool+ ones; other roles
        # keep their role. A message whose +meta[:synthetic]+ is set (a
        # context warning the host inserted, say) lowers to synthetic
        # utterances.
        #
        # @param messages [Array<Cosmos::Llm::Message, Hash>]
        # @return [Array<Utterance>]
        def self.from_messages(messages)
          messages.flat_map do |m|
            m = Cosmos::Llm::Message.coerce(m)
            synthetic = m.meta[:synthetic] ? true : false
            texts = m.content.grep(Cosmos::Llm::Block::Text).map(&:text)
            out = []
            out << new(role: m.role, text: texts.join, synthetic: synthetic) unless texts.empty?
            m.tool_results.each { |r| out << new(role: :tool, text: r.text, synthetic: synthetic) }
            out
          end
        end

        # @api private
        def self.coerce_list(items)
          items.flat_map do |item|
            case item
            when Utterance then [item]
            when Cosmos::Llm::Message then from_messages([item])
            when Hash then Plan.fetch(item, :text).nil? ? from_messages([item]) : [from_h(item)]
            else raise ArgumentError, "not an utterance: #{item.inspect}"
            end
          end
        end

        # @return [Hash] the Rust serde shape
        def to_h
          hash = { 'role' => role.to_s, 'text' => text }
          hash['synthetic'] = true if synthetic
          hash
        end

        # @return [Utterance]
        def self.from_h(hash)
          new(role: Plan.required(hash, :role), text: Plan.required(hash, :text),
              synthetic: Plan.fetch(hash, :synthetic) || false)
        end
      end

      # How a signal decides it has fired. {Regex} and {AnyOf} are data and
      # serialize; {Custom} wraps a block and exists only in Ruby.
      module Detector
        # A regular expression in Rust +regex+ syntax, with inline +flags+
        # (+i+, +m+, +s+, +x+, +U+). Compiled by {Signals.compile}, so a
        # pattern matches the same texts here as in Rust.
        Regex = Data.define(:pattern, :flags) do
          def initialize(pattern:, flags: '')
            super(pattern: pattern.to_s, flags: flags.to_s)
          end

          # @param signal [String] names the signal in errors
          # @raise [SignalError]
          # @return [Boolean]
          def matches?(signal, text) = Signals.compile(signal, pattern, flags).match?(text)

          # @return [Hash]
          def to_h
            hash = { 'type' => 'regex', 'pattern' => pattern }
            hash['flags'] = flags unless flags.empty?
            hash
          end
        end

        # Any of these phrases, as a case-insensitive substring.
        AnyOf = Data.define(:words) do
          def initialize(words:)
            super(words: words.map(&:to_s).freeze)
          end

          # @return [Boolean]
          def matches?(_signal, text)
            text = text.to_s.downcase
            words.any? { |w| !w.empty? && text.include?(w.downcase) }
          end

          # @return [Hash]
          def to_h = { 'type' => 'any_of', 'words' => words }
        end

        # A block over the user's text. Ruby only: it does not serialize.
        Custom = Data.define(:block) do
          # @return [Boolean]
          def matches?(_signal, text) = block.call(text) ? true : false

          # @raise [ArgumentError] always
          def to_h = raise(ArgumentError, 'a custom detector is a block and does not serialize')
        end

        # @return [Regex]
        def self.regex(pattern, flags = '') = Regex.new(pattern: pattern, flags: flags)

        # @return [AnyOf]
        def self.any_of(*words) = AnyOf.new(words: words.flatten)

        # @yieldparam text [String] the user's text
        # @return [Custom]
        def self.custom(&block) = Custom.new(block: block)

        # Reads a detector. An unknown type raises: a signal that cannot
        # detect is not one to skip silently.
        #
        # @return [Regex, AnyOf]
        def self.from_h(hash)
          case (type = Plan.required(hash, :type))
          when 'regex' then regex(Plan.required(hash, :pattern), Plan.fetch(hash, :flags) || '')
          when 'any_of' then any_of(Plan.required(hash, :words))
          else raise ArgumentError, "unknown detector type #{type.inspect}"
          end
        end

        # @return [Regex, AnyOf, Custom]
        def self.coerce(value)
          case value
          when Regex, AnyOf, Custom then value
          when Hash then from_h(value)
          when Regexp then raise ArgumentError, 'pass a Rust-syntax pattern string to Detector.regex, not a Regexp'
          else raise ArgumentError, "not a detector: #{value.inspect}"
          end
        end
      end

      # Names a section in a plan: by kind, and by label when one is given.
      # The label is matched against the section's +label+, else its
      # +source+, the same name digests use.
      SectionKey = Data.define(:kind, :label) do
        def initialize(kind:, label: nil)
          super(kind: Plan.symbol(kind, Plan::SECTION_KINDS, 'section kind'), label: label&.to_s)
        end

        # @return [SectionKey] every section of +kind+
        def self.kind(kind) = new(kind: kind)

        # @return [SectionKey] the section of +kind+ labelled +label+
        def self.labelled(kind, label) = new(kind: kind, label: label)

        # @param section [PromptSection]
        # @return [Boolean]
        def matches?(section)
          return false unless section.kind == kind
          return true if label.nil?

          (section.label || section.source) == label
        end

        # @return [Hash]
        def to_h
          hash = { 'kind' => kind.to_s }
          hash['label'] = label if label
          hash
        end

        # @return [SectionKey]
        def self.from_h(hash) = new(kind: Plan.required(hash, :kind), label: Plan.fetch(hash, :label))
      end

      # A named detector and the sections it switches on.
      #
      # @example
      #   IntentSignal.new(name: 'deck', detector: Detector.regex('\b(slides?|deck)\b', 'i'))
      #               .gating(SectionKey.labelled(:skill, 'deck'))
      IntentSignal = Data.define(:name, :detector, :gates) do
        def initialize(name:, detector:, gates: [])
          super(name: name.to_s, detector: Detector.coerce(detector),
                gates: gates.map { |g| g.is_a?(SectionKey) ? g : SectionKey.from_h(g) }.freeze)
        end

        # @return [IntentSignal] with +key+ added to the gated sections
        def gating(key) = with(gates: gates + [key])

        # @param text [String]
        # @raise [SignalError] for a regex that does not compile
        # @return [Boolean]
        def fires?(text) = detector.matches?(name, text.to_s)

        # @return [Hash] the Rust serde shape
        def to_h
          hash = { 'name' => name, 'detector' => detector.to_h }
          hash['gates'] = gates.map(&:to_h) unless gates.empty?
          hash
        end

        # @return [IntentSignal]
        def self.from_h(hash)
          new(name: Plan.required(hash, :name), detector: Plan.required(hash, :detector),
              gates: Plan.fetch(hash, :gates) || [])
        end
      end

      # What {SignalLatch#update} returns: the latch after this turn, and the
      # names that fired for the first time, sorted.
      LatchUpdate = Data.define(:latch, :newly_fired) do
        # Whether the latch changed and so needs writing back. A change means
        # one expected cache miss.
        #
        # @return [Boolean]
        def changed? = !newly_fired.empty?
      end

      # The signals that have fired in a conversation. Store it with the
      # conversation and pass it back each turn.
      #
      # It only grows. Taking a signal back would remove its section and
      # break the cached prefix a second time.
      SignalLatch = Data.define(:fired) do
        def initialize(fired: [])
          super(fired: fired.map(&:to_s).uniq.sort.freeze)
        end

        # @return [Boolean] whether +name+ has fired
        def has?(name) = fired.include?(name.to_s)

        # Runs +signals+ over the user's own text in +utterances+ and returns
        # the stored set joined with what fires now. Signals already latched
        # are not run again.
        #
        # Pass the whole conversation or only the new turns: the result is
        # the same, because nothing ever leaves the latch.
        #
        # @param utterances [Array<Utterance, Cosmos::Llm::Message>]
        # @param signals [Array<IntentSignal>]
        # @raise [SignalError] from the first detector that cannot run
        # @return [LatchUpdate]
        def update(utterances, signals)
          text = Signals.user_authored_text(utterances)
          newly = signals.reject { |s| has?(s.name) }.select { |s| s.fires?(text) }.map(&:name).uniq.sort
          LatchUpdate.new(latch: with(fired: fired + newly), newly_fired: newly.freeze)
        end

        # @return [Hash] the Rust serde shape
        def to_h = fired.empty? ? {} : { 'fired' => fired }

        # @return [SignalLatch]
        def self.from_h(hash) = new(fired: Plan.fetch(hash, :fired) || [])
      end

      # Signal gating on the plan.
      PromptPlan.class_eval do
        # Gates every section that a signal in +signals+ names: it then needs
        # one of those signals, on top of whatever it required already, and
        # its stability is raised to at least +:conversation+ so it sorts
        # after the static and session prefix.
        #
        # Position is left alone. A gated head section still works, but
        # turning it on misses the whole cached prompt instead of only what
        # follows it.
        #
        # @param signals [Array<IntentSignal>]
        # @return [PromptPlan]
        def gate_on_signals(signals)
          with(sections: sections.map { |s| gate_section(s, signals) })
        end

        private

        def gate_section(section, signals)
          names = signals.select { |sig| sig.gates.any? { |k| k.matches?(section) } }.map(&:name)
          return section if names.empty?

          gate = if names.length == 1 then ProfilePredicate.signal(names[0])
                 else ProfilePredicate.any(names.map { |n| ProfilePredicate.signal(n) })
                 end
          requires = section.requires.always? ? gate : ProfilePredicate.all(section.requires, gate)
          floor = Plan::STABILITIES.index(:conversation)
          stability = Plan::STABILITIES[[Plan::STABILITIES.index(section.stability), floor].max]
          section.with(requires: requires, stability: stability)
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
