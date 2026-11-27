# frozen_string_literal: true

require 'json'

module Cosmos
  module Llm
    # Progress tracking for the tool loop: effects, the loop guard and its IRs.
    module Tool
      # What one tool call can change, for progress tracking:
      #
      # - +:read_only+ only reads (+read+, +grep+, +cat+, +git status+)
      # - +:mutating+ changes files or other state (+write+, +edit+)
      # - +:unknown+ not known; treated as a change
      #
      # Separate from any approval hint: this only tells the {LoopGuard}
      # whether a success counts as progress. The serde shape of the Rust
      # +ToolEffect+.
      EFFECTS = %i[read_only mutating unknown].freeze

      # Coerces an effect from a symbol or string.
      #
      # @param value [Symbol, String, nil] nil means +:unknown+
      # @return [Symbol] one of {EFFECTS}
      # @raise [ArgumentError] for anything else
      def self.effect(value)
        return :unknown if value.nil?

        sym = value.to_sym
        return sym if EFFECTS.include?(sym)

        raise ArgumentError, "unknown tool effect #{value.inspect} (expected one of #{EFFECTS.join(', ')})"
      end

      # Detects an agent that keeps calling tools without making progress.
      #
      # A step cap counts calls; it cannot tell twenty productive edits from
      # the same failing command run twenty times. {LoopGuard} watches what
      # each call did and fires on two patterns:
      #
      # - **Consecutive failures.** Any success resets the count.
      # - **The same failing call, again.** Counted per {CallSignature}, built
      #   from the full shell command, the edited path plus +old_string+, or the
      #   canonical JSON input, so two long commands sharing a prefix do not
      #   collide.
      #
      # Progress decides what a success clears:
      #
      #   a +:read_only+ call (read, grep, cat)       only the consecutive count
      #   the failing call itself, now succeeding     also that signature's count
      #   any other call (+:mutating+, +:unknown+)    every count
      #
      # So "fail, re-read the file, fail the same way" still adds up, while a
      # real edit between attempts starts over.
      #
      # This mirrors the Rust +cosmos_llm_tool::loop_guard+ module; the IRs
      # here ({LoopPolicy}, {CallSignature}, {LoopDetection}) have the same
      # serde shape, and both run the crate's +tests/fixtures/loop_guard.json+.
      #
      # Each threshold fires at most once per streak: the consecutive triggers
      # re-arm when a success breaks the streak, a signature's triggers when
      # its count is cleared. Holds at most {MAX_TRACKED} signatures. Not
      # thread-safe; {Loop.run} makes one per run.
      #
      # @example
      #   guard = LoopGuard.new(LoopPolicy.new)
      #   fail = CallObservation.of('bash', { 'command' => 'cargo test' }, failed: true)
      #   3.times { guard.observe(fail) } # => nil each time
      #   guard.observe(fail).count        # => 4
      class LoopGuard
        # Most signatures the guard remembers; the oldest is forgotten first.
        MAX_TRACKED = 512

        # Longest {CallSignature#display}, in characters.
        DISPLAY_CHARS = 160

        # The modes a {LoopPolicy} may name: +:off+ never fires, +:warn+ warns
        # at both thresholds, +:halt+ warns at the warn threshold and ends the
        # run at the halt threshold.
        MODES = %i[off warn halt].freeze

        # The patterns a {LoopDetection} reports.
        TRIGGERS = %i[consecutive_failures repeated_failure].freeze

        # What a {LoopDetection} asks the caller to do.
        ACTIONS = %i[warn halt].freeze

        # @api private
        def self.enum(value, allowed, what)
          sym = value.to_sym
          return sym if allowed.include?(sym)

          raise ArgumentError, "unknown #{what} #{value.inspect} (expected one of #{allowed.join(', ')})"
        end

        # @api private
        def self.fetch(hash, key)
          hash.key?(key.to_s) ? hash[key.to_s] : hash[key.to_sym]
        end

        # +text+ cut to +max+ characters, with an ellipsis when cut.
        #
        # @api private
        def self.cut(text, max)
          text.length > max ? "#{text[0, max]}…" : text
        end

        # JSON with object keys sorted, as the Rust guard writes it.
        #
        # Floats are written by Ruby's JSON, which differs from Rust's for
        # exponents (+1e+20+ against +1e20+); tool inputs rarely hold them.
        #
        # @api private
        def self.canonical_json(value)
          case value
          when Hash
            pairs = value.map { |k, v| [k.to_s, v] }.sort_by(&:first)
            "{#{pairs.map { |k, v| "#{JSON.generate(k)}:#{canonical_json(v)}" }.join(',')}}"
          when Array then "[#{value.map { |v| canonical_json(v) }.join(',')}]"
          when Symbol then JSON.generate(value.to_s)
          else JSON.generate(value)
          end
        end
      end

      # Thresholds and mode for a {LoopGuard}.
      #
      # Loads from JSON; every field is optional. A threshold of 0 is
      # disabled.
      #
      # @example
      #   LoopPolicy.from_h('mode' => 'halt').repeat_warn # => 4
      LoopPolicy = Data.define(:consecutive_warn, :consecutive_halt, :repeat_warn, :repeat_halt, :mode) do
        def initialize(consecutive_warn: 5, consecutive_halt: 10, repeat_warn: 4, repeat_halt: 8, mode: :warn)
          super(consecutive_warn: Integer(consecutive_warn), consecutive_halt: Integer(consecutive_halt),
                repeat_warn: Integer(repeat_warn), repeat_halt: Integer(repeat_halt),
                mode: LoopGuard.enum(mode, LoopGuard::MODES, 'loop guard mode'))
        end

        # @return [LoopPolicy] a policy that never fires
        def self.off
          new(mode: :off)
        end

        # @param hash [Hash] string or symbol keys; missing fields take the defaults
        # @return [LoopPolicy]
        def self.from_h(hash)
          new(**members.each_with_object({}) do |m, h|
            v = LoopGuard.fetch(hash, m)
            h[m] = v unless v.nil?
          end)
        end

        # Lowers what {Loop.run} accepts as +loop_guard:+.
        #
        # @param value [LoopPolicy, Hash, Symbol, String, nil] a policy, its
        #   hash form, a mode, or nil for the default
        # @return [LoopPolicy]
        def self.coerce(value)
          case value
          when LoopPolicy then value
          when nil then new
          when Hash then from_h(value)
          when false then off
          else new(mode: value)
          end
        end

        # @return [Hash{String => Object}] the serde shape
        def to_h
          { 'consecutive_warn' => consecutive_warn, 'consecutive_halt' => consecutive_halt,
            'repeat_warn' => repeat_warn, 'repeat_halt' => repeat_halt, 'mode' => mode.to_s }
        end
      end

      # Identifies "the same call" for the repeat trigger.
      #
      # +key+ is compared in full; +display+ is for people and is cut to
      # {LoopGuard::DISPLAY_CHARS} characters.
      #
      # @example
      #   CallSignature.of('bash', { 'command' => 'ls', 'timeout_ms' => 5 }).display # => "bash: ls"
      # The +display+ member shadows Object#display, as in the Rust field name.
      CallSignature = Data.define(:key, :display) do # rubocop:disable Lint/DataDefineOverride
        # The signature of calling +tool+ with +input+.
        #
        # - A string +command+ field (shell tools) is used alone, so a changed
        #   timeout or description does not hide a repeat.
        # - A string +old_string+ with +file_path+ or +path+ (edit tools) uses
        #   those two.
        # - Anything else uses the whole input as canonical JSON (keys sorted).
        #
        # @param tool [Symbol, String]
        # @param input [Object] usually a Hash with string or symbol keys
        # @return [CallSignature]
        def self.of(tool, input)
          tool = tool.to_s
          body = body_of(input)
          new(key: "#{tool}\u0000#{body}", display: LoopGuard.cut("#{tool}: #{body}", LoopGuard::DISPLAY_CHARS))
        end

        # @api private
        def self.body_of(input)
          return LoopGuard.canonical_json(input) unless input.is_a?(Hash)

          command = LoopGuard.fetch(input, :command)
          return command if command.is_a?(String)

          old = LoopGuard.fetch(input, :old_string)
          path = edit_path(input)
          return "#{path}: #{old}" if old.is_a?(String) && path.is_a?(String)

          LoopGuard.canonical_json(input)
        end

        # +file_path+ when present at all, else +path+.
        #
        # @api private
        def self.edit_path(input)
          key = [:file_path, 'file_path'].find { |k| input.key?(k) }
          key ? input[key] : LoopGuard.fetch(input, :path)
        end

        # @param hash [Hash]
        # @return [CallSignature]
        def self.from_h(hash)
          new(key: LoopGuard.fetch(hash, :key), display: LoopGuard.fetch(hash, :display))
        end

        # @return [Hash{String => String}] the serde shape
        def to_h
          { 'key' => key, 'display' => display }
        end
      end

      # What the guard is told about one finished call.
      #
      # @example
      #   CallObservation.of('bash', { 'command' => 'cargo test' }, effect: :unknown, failed: true)
      CallObservation = Data.define(:tool, :signature, :effect, :failed) do
        def initialize(tool:, signature:, effect: :unknown, failed: false)
          signature = CallSignature.from_h(signature) if signature.is_a?(Hash)
          super(tool: tool.to_s, signature: signature, effect: Tool.effect(effect), failed: failed ? true : false)
        end

        # An observation of +tool+ called with +input+.
        #
        # @return [CallObservation]
        def self.of(tool, input, effect: :unknown, failed: false)
          new(tool: tool, signature: CallSignature.of(tool, input), effect: effect, failed: failed)
        end

        # @param hash [Hash]
        # @return [CallObservation]
        def self.from_h(hash)
          new(tool: LoopGuard.fetch(hash, :tool), signature: LoopGuard.fetch(hash, :signature),
              effect: LoopGuard.fetch(hash, :effect), failed: LoopGuard.fetch(hash, :failed))
        end

        # @return [Hash{String => Object}] the serde shape
        def to_h
          { 'tool' => tool, 'signature' => signature.to_h, 'effect' => effect.to_s, 'failed' => failed }
        end
      end

      # A threshold was reached.
      #
      # - +trigger+: +:consecutive_failures+ or +:repeated_failure+
      # - +action+: +:warn+ (tell the model to change approach) or +:halt+ (end the run)
      # - +count+: the count that reached the threshold
      # - +tool+, +call+: the tool and {CallSignature#display} of the call that tipped it
      LoopDetection = Data.define(:trigger, :action, :count, :tool, :call) do
        def initialize(trigger:, action:, count:, tool:, call:)
          super(trigger: LoopGuard.enum(trigger, LoopGuard::TRIGGERS, 'loop trigger'),
                action: LoopGuard.enum(action, LoopGuard::ACTIONS, 'loop action'),
                count: Integer(count), tool: tool.to_s, call: call.to_s)
        end

        # @param hash [Hash]
        # @return [LoopDetection]
        def self.from_h(hash)
          new(**members.to_h { |m| [m, LoopGuard.fetch(hash, m)] })
        end

        # @return [Boolean]
        def halt?
          action == :halt
        end

        # The text told to the model.
        #
        # @return [String]
        def reminder
          if trigger == :repeated_failure
            "The same tool call has now failed #{count} times without progress in between: " \
              "#{call}. Repeating it will not help. Change approach: read the error, check " \
              'your assumptions, try a different command or edit, or stop and explain ' \
              'what is blocking you.'
          else
            "The last #{count} tool calls all failed (most recently #{call}). Stop and change " \
              'approach: read the errors, check your assumptions, or stop and explain ' \
              'what is blocking you.'
          end
        end

        # @return [Hash{String => Object}] the serde shape
        def to_h
          { 'trigger' => trigger.to_s, 'action' => action.to_s, 'count' => count, 'tool' => tool, 'call' => call }
        end
      end

      # The detector itself; the rules are documented above.
      class LoopGuard
        # One threshold counter.
        # @api private
        Count = Struct.new(:n, :warned, :halted) do
          def self.fresh
            new(0, false, false)
          end
        end

        # @return [LoopPolicy]
        attr_reader :policy

        # @param policy [LoopPolicy, Hash, Symbol, nil] see {LoopPolicy.coerce}
        def initialize(policy = LoopPolicy.new)
          @policy = LoopPolicy.coerce(policy)
          @consecutive = Count.fresh
          # Insertion-ordered, so the first key is the oldest.
          @repeats = {}
        end

        # @return [Integer] failures in a row so far
        def consecutive_failures
          @consecutive.n
        end

        # @param signature [CallSignature]
        # @return [Integer] failures of +signature+ since its count was last cleared
        def failures_of(signature)
          @repeats[signature.key]&.n || 0
        end

        # @return [Integer] signatures currently tracked
        def tracked
          @repeats.size
        end

        # Records one call and says whether a threshold was reached.
        #
        # When several are reached at once, the most severe is returned and
        # all are spent.
        #
        # @param obs [CallObservation]
        # @return [LoopDetection, nil]
        def observe(obs)
          return nil if @policy.mode == :off
          return succeed(obs) unless obs.failed

          @consecutive.n += 1
          consecutive = fire(@consecutive, @policy.consecutive_warn, @policy.consecutive_halt)
          entry = entry(obs.signature.key)
          entry.n += 1
          repeat = fire(entry, @policy.repeat_warn, @policy.repeat_halt)
          detection(obs, pick(repeat && [repeat, entry.n], consecutive && [consecutive, @consecutive.n]))
        end

        private

        def succeed(obs)
          @consecutive = Count.fresh
          if obs.effect == :read_only
            @repeats.delete(obs.signature.key)
          else
            @repeats.clear
          end
          nil
        end

        # The repeat trigger wins, unless only the consecutive one halts.
        def pick(repeat, consecutive)
          consecutive_halts = consecutive && consecutive[0] == :halt
          if repeat && !(consecutive_halts && repeat[0] == :warn)
            [:repeated_failure, repeat]
          elsif consecutive
            [:consecutive_failures, consecutive]
          end
        end

        def detection(obs, picked)
          return nil unless picked

          trigger, (action, count) = picked
          action = :warn unless @policy.mode == :halt
          LoopDetection.new(trigger: trigger, action: action, count: count, tool: obs.tool,
                            call: obs.signature.display)
        end

        def entry(key)
          @repeats.fetch(key) do
            @repeats.delete(@repeats.first[0]) while @repeats.size >= LoopGuard::MAX_TRACKED
            @repeats[key] = Count.fresh
          end
        end

        # Spends the highest threshold +count+ has reached that has not fired yet.
        def fire(count, warn, halt)
          if halt.positive? && count.n >= halt && !count.halted
            count.halted = true
            count.warned = true
            :halt
          elsif warn.positive? && count.n >= warn && !count.warned
            count.warned = true
            :warn
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
