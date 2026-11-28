# frozen_string_literal: true

require 'cosmos/llm'
require 'cosmos/llm/tool/failure'

module Cosmos
  module Llm
    module Tool
      # Retrying a whole tool-loop run, only when doing so cannot repeat a
      # side effect, and resuming a run whose tools already ran. Mirrors the
      # Rust +cosmos_llm_tool::run_retry+ (+cosmos-llm-rust-tool/src/run_retry.rs+);
      # {SideEffects}, {RetryDecision} and {RunRetryPolicy} have its serde
      # shape and round-trip its golden files.
      #
      # The pieces, each usable on its own:
      #
      # - {SideEffects.from_events}: what a run's AgentEvents say it already
      #   did (visible output, executed calls, writes, paid submits).
      # - {RunRetry.decide}: a pure decision from a {RunFailure}, the attempt
      #   number, the side effects and a {RunRetryPolicy}: +retry+ from
      #   scratch, +resume+ the transcript, or +stop+ with one reason from
      #   {RETRY_SUPPRESSIONS}.
      # - {RunRetry#run} (through +Loop.run(run_retry:)+): runs, classifies a
      #   failure with {Tool.classify_run}, decides, waits and runs again.
      #
      # ## The decision, in order
      #
      # The first rule that applies wins: +not_failed+, +cancel_requested+,
      # +missing_failure_signal+, +hard_quota+, +non_retryable_category+ (a
      # rate limit must be a real 429, a server or network failure must not
      # carry a status below 500; only rate limit, server, network, timeout
      # and empty output qualify), +not_retryable+, the paid-request rule
      # (+billable_network_rejection+, +billable_status_not_retryable+),
      # +retry_after_too_long+, +unsafe_failure_stage+ (a timeout or empty
      # reply must come before the first token, or right after tool results
      # when resuming), +attempt_limit_reached+, then *resume* when tools ran
      # and the model had not answered their results yet, then
      # +user_visible_output_seen+, +tool_call_seen+, +artifact_write_seen+,
      # and otherwise *retry*.
      #
      # ## How it stacks with transport retries and fallbacks
      #
      # Each failure is retried by one layer only:
      #
      # 1. The **transport** ({Cosmos::Llm::Transport}) replays one request
      #    on a 429, a 5xx or a failed connection, before any byte of the
      #    response reached the caller. It never replays a POST after stream
      #    bytes, or one that was sent and then timed out.
      # 2. **Fallbacks** ({Cosmos::Llm::ChatFallbacks}, on a +Chat+) move a
      #    request the transport gave up on to another model. +Tool::Loop+
      #    builds its own chat and has none.
      # 3. **Run-level retry** (this) sees only what escaped both. A failure
      #    the transport already retried (its +stopped_because+ is
      #    +:attempts_exhausted+, or, for a status error, which carries no
      #    attempt history, the client's transport retries are on and the
      #    error is one it retries before the first byte) counts as having
      #    used the run's recoveries: it stops with +attempt_limit_reached+
      #    (or an earlier reason) instead of sending another round of
      #    transport attempts. What is left for this layer is what the
      #    transport will not replay: a stream that broke, a request that
      #    timed out after it was sent, and anything at all when the client
      #    runs with +max_retries: 0+, which is how to hand every retry to
      #    this layer (and the way to get the paid-request rule on a billable
      #    run).
      #
      # So with the defaults a run makes at most the transport's attempts
      # per request, plus one run-level recovery for a failure the transport
      # did not retry.
      #
      # @example
      #   failure = Tool.classify_run([{ 'type' => 'turn_started', 'turn' => 1 }],
      #                               Cosmos::Llm::TimeoutError.new('timed out'))
      #   Tool::RunRetry.decide(failure, 1, Tool::SideEffects.new, Tool::RunRetryPolicy.new, 0.0)
      #   # => #<data RetryDecision type=:retry, delay_ms=250, ...>
      class RunRetry
        # Version of the {RetryDecision} rules, as in Rust.
        RUN_RETRY_VERSION = 1

        # Rate-limit and server categories that may be retried, with the
        # stage rules below.
        RETRYABLE_CATEGORIES = %i[rate_limit server network timeout empty_output].freeze

        # Stages a resume may continue from.
        RESUMABLE_STAGES = %i[post_tool_resume tool_outstanding first_token_wait].freeze
      end

      # The user message appended when a run resumes after its tools ran
      # (the Rust text).
      CONTINUATION_MESSAGE = 'The previous request failed with a transient error after some tool calls had ' \
                             'already run. Treat every tool result already committed in this session as ' \
                             'completed and do not repeat those tool calls. Continue from where you left off.'

      # The result given to a tool call left without one when a run resumes.
      LOST_RESULT_TEXT = "The run failed before this tool call's result was recorded. It may or may not have " \
                         'taken effect; check before repeating it.'

      # Why a failed run is not retried or resumed, in the order the rules
      # are checked (the Rust +RetrySuppression+ names).
      RETRY_SUPPRESSIONS = %i[not_failed cancel_requested missing_failure_signal hard_quota non_retryable_category
                              not_retryable billable_network_rejection billable_status_not_retryable
                              retry_after_too_long unsafe_failure_stage attempt_limit_reached
                              user_visible_output_seen tool_call_seen artifact_write_seen].freeze

      # The traits of one tool call that matter to {SideEffects}.
      CallTraits = Data.define(:effect, :destructive, :idempotent, :billable) do
        def initialize(effect: :unknown, destructive: false, idempotent: false, billable: false)
          super(effect: (effect || :unknown).to_sym, destructive: destructive ? true : false,
                idempotent: idempotent ? true : false, billable: billable ? true : false)
        end

        # The static traits of a {Spec} (or anything with +spec+).
        #
        # @param spec [Spec, #spec]
        # @return [CallTraits]
        def self.from_spec(spec)
          spec = spec.spec if spec.respond_to?(:spec)
          new(effect: spec.static_effect, idempotent: spec.idempotent, billable: spec.billable)
        end

        # The traits of one call to +tool+: its effect for +input+
        # ({Definition#call_effect}), so a shell tool can report +cat+ as
        # read-only. A +:mutating+ effect is what Rust's destructive hint
        # adds; the Ruby gem has no hints.
        #
        # @param tool [Definition, nil]
        # @param input [Hash]
        # @return [CallTraits]
        def self.of(tool, input)
          return new if tool.nil?

          spec = tool.respond_to?(:spec) ? tool.spec : nil
          effect = tool.respond_to?(:call_effect) ? tool.call_effect(input || {}) : spec&.static_effect
          new(effect: effect, idempotent: spec&.idempotent, billable: spec&.billable)
        end

        # @return [Boolean] whether a successful call writes something
        def writes? = effect == :mutating || destructive
      end

      # What a run already did that a replay would do again, counted from
      # its AgentEvents over every attempt in the log: a tool that ran in
      # attempt 1 still ran. Mirrors the Rust +SideEffects+.
      #
      # @example
      #   SideEffects.from_events([{ 'type' => 'text_delta', 'text' => 'Looking' }]).visible_output # => 1
      SideEffects = Data.define(:visible_output, :tool_calls, :non_idempotent_calls, :writes, :billable_submits) do
        def initialize(visible_output: 0, tool_calls: 0, non_idempotent_calls: 0, writes: 0, billable_submits: 0)
          super
        end

        # @param hash [Hash] the serde shape; missing counts are 0
        # @return [SideEffects]
        def self.from_h(hash)
          new(**members.to_h { |m| [m, RunFailures.field(hash, m) || 0] })
        end

        # Counts the side effects in +events+, looking tools up in +specs+
        # by name. A tool missing from +specs+ counts as not idempotent, not
        # billable, and not a write.
        #
        # @param events [Array<Hash>] AgentEvents in their serde shape
        # @param specs [Array<Spec, Definition>]
        # @return [SideEffects]
        def self.from_events(events, specs = [])
          by_name = specs.to_h do |s|
            spec = s.respond_to?(:spec) ? s.spec : s
            [spec.name.to_s, CallTraits.from_spec(spec)]
          end
          from_events_with(events) { |name, _input| by_name.fetch(name.to_s) { CallTraits.new } }
        end

        # As {.from_events}, with each call's traits from the block, given
        # its tool name and input.
        #
        # @param events [Array<Hash>]
        # @yieldparam name [String]
        # @yieldparam input [Hash]
        # @yieldreturn [CallTraits]
        # @return [SideEffects]
        def self.from_events_with(events)
          calls = {}
          started = {}
          counts = Hash.new(0)
          Array(events).each do |event|
            f = ->(k) { RunFailures.field(event, k) }
            case RunFailures.type_of(event)
            when 'text_delta', 'thinking_delta' then counts[:visible_output] += 1 unless f.call(:text).to_s.empty?
            when 'tool_call_ready' then calls[f.call(:call_id).to_s] = yield(f.call(:name).to_s, f.call(:input) || {})
            when 'tool_started', 'tool_in_flight'
              id = f.call(:call_id).to_s
              traits = calls[id] || CallTraits.new
              started[id] = true
              counts[:tool_calls] += 1
              counts[:non_idempotent_calls] += 1 unless traits.idempotent
              counts[:billable_submits] += 1 if traits.billable
            when 'tool_finished'
              id = f.call(:call_id).to_s
              failed = RunFailures.field(f.call(:result) || {}, :is_error)
              counts[:writes] += 1 if started[id] && !failed && (calls[id] || CallTraits.new).writes?
            end
          end
          new(**counts)
        end

        # @return [Hash{String => Integer}] the serde shape
        def to_h = super.transform_keys(&:to_s)
      end

      # What to do about a failed run: +:retry+ (wait, undo the attempt and
      # run again), +:resume+ (wait, keep the transcript, answer calls left
      # without a result, append +message+ and run again) or +:stop+ with a
      # +reason+ from {RETRY_SUPPRESSIONS}. Mirrors the Rust +RetryDecision+,
      # a +type+-tagged object with the delay in milliseconds.
      RetryDecision = Data.define(:type, :delay_ms, :message, :reason) do
        def initialize(type:, delay_ms: nil, message: nil, reason: nil)
          type = type.to_sym
          raise ArgumentError, "unknown retry decision #{type.inspect}" unless %i[retry resume stop].include?(type)

          if type == :stop
            reason = reason&.to_sym
            known = RETRY_SUPPRESSIONS.include?(reason)
            raise ArgumentError, "unknown retry suppression #{reason.inspect}" unless known

            super(type: type, delay_ms: nil, message: nil, reason: reason)
          else
            super(type: type, delay_ms: Integer(delay_ms), message: type == :resume ? message.to_s : nil, reason: nil)
          end
        end

        # @param delay_ms [Integer]
        # @return [RetryDecision]
        def self.retry(delay_ms) = new(type: :retry, delay_ms: delay_ms)

        # @param delay_ms [Integer]
        # @param message [String]
        # @return [RetryDecision]
        def self.resume(delay_ms, message = CONTINUATION_MESSAGE)
          new(type: :resume, delay_ms: delay_ms, message: message)
        end

        # @param reason [Symbol] one of {RETRY_SUPPRESSIONS}
        # @return [RetryDecision]
        def self.stop(reason) = new(type: :stop, reason: reason)

        # @param hash [Hash] the serde shape, string or symbol keys
        # @return [RetryDecision]
        def self.from_h(hash)
          f = ->(k) { RunFailures.field(hash, k) }
          new(type: f.call(:type), delay_ms: f.call(:delay_ms), message: f.call(:message), reason: f.call(:reason))
        end

        def retry? = type == :retry

        def resume? = type == :resume

        def stop? = type == :stop

        # @return [Float, nil] the wait before the next attempt, in seconds
        def delay = delay_ms && (delay_ms / 1000.0)

        # @return [Symbol, nil] the reason, for a stop
        def stop_reason = reason

        # @return [Hash{String => Object}] the serde shape
        def to_h
          case type
          when :retry then { 'type' => 'retry', 'delay_ms' => delay_ms }
          when :resume then { 'type' => 'resume', 'delay_ms' => delay_ms, 'message' => message }
          else { 'type' => 'stop', 'reason' => reason.to_s }
          end
        end

        def to_json(*args) = to_h.to_json(*args)
      end

      # The knobs of {RunRetry}. Plain data with the Rust +RunRetryPolicy+
      # shape and defaults; loads from JSON with missing fields defaulted.
      #
      # - +max_retries+: recoveries (retries plus resumes) per run, 1.
      # - +resume+: allow resuming after tool calls, on.
      # - +replay_idempotent_tools+: let a run whose executed calls were all
      #   to idempotent tools, and that wrote nothing, be retried, off.
      # - +billable+: every model request is a paid submission, so the
      #   paid-request rule applies (never retry a network failure or a
      #   timeout, only a 429 or 503, once), off.
      # - +rate_limit_base_delay_ms+ 1000, +base_delay_ms+ 500,
      #   +max_delay_ms+ 8000: the doubling, equal-jitter backoff.
      # - +max_retry_after_ms+: longest +Retry-After+ to obey, 60000.
      RunRetryPolicy = Data.define(:max_retries, :resume, :replay_idempotent_tools, :billable,
                                   :rate_limit_base_delay_ms, :base_delay_ms, :max_delay_ms, :max_retry_after_ms) do
        def initialize(max_retries: 1, resume: true, replay_idempotent_tools: false, billable: false,
                       rate_limit_base_delay_ms: 1_000, base_delay_ms: 500, max_delay_ms: 8_000,
                       max_retry_after_ms: 60_000)
          super(max_retries: Integer(max_retries), resume: resume ? true : false,
                replay_idempotent_tools: replay_idempotent_tools ? true : false, billable: billable ? true : false,
                rate_limit_base_delay_ms: Integer(rate_limit_base_delay_ms), base_delay_ms: Integer(base_delay_ms),
                max_delay_ms: Integer(max_delay_ms), max_retry_after_ms: Integer(max_retry_after_ms))
        end
        # rubocop:enable Metrics/ParameterLists

        # @return [RunRetryPolicy] a policy that never retries
        def self.none = new(max_retries: 0)

        # @param hash [Hash] the serde shape, string or symbol keys
        # @return [RunRetryPolicy]
        def self.from_h(hash)
          new(**members.filter_map { |m| (v = RunFailures.field(hash, m)).nil? ? nil : [m, v] }.to_h)
        end

        # @param value [RunRetryPolicy, Hash, true, nil]
        # @return [RunRetryPolicy]
        def self.coerce(value)
          case value
          when RunRetryPolicy then value
          when Hash then from_h(value)
          when true then new
          else raise ArgumentError, "cannot read a run retry policy from #{value.inspect}"
          end
        end

        # The jittered backoff before the recovery after attempt +attempt+
        # (from 1): base 1 s for rate limits, 0.5 s otherwise, doubling,
        # capped at +max_delay_ms+, then a point in its upper half picked by
        # +random+ in [0, 1).
        #
        # @param category [Symbol]
        # @param attempt [Integer]
        # @param random [Float]
        # @return [Integer] milliseconds
        def backoff_ms(category, attempt, random)
          base = category.to_sym == :rate_limit ? rate_limit_base_delay_ms : base_delay_ms
          curve = Cosmos::Llm::Transport::RetryPolicy.new(initial_backoff_ms: base, max_backoff_ms: max_delay_ms,
                                                          multiplier: 2.0)
          r = random.is_a?(Numeric) && random.to_f.finite? ? random.to_f.clamp(0.0, 1.0) : 0.0
          (curve.backoff_ms(attempt) * (0.5 + (r * 0.5))).floor
        end

        # @return [Hash{String => Object}] the serde shape
        def to_h = super.transform_keys(&:to_s)

        def to_json(*args) = to_h.to_json(*args)
      end

      # See the docs at the top of this file.
      class RunRetry
        class << self
          # Decides what to do after attempt +attempt+ (from 1) failed with
          # +failure+, given what the run already did. Pure: the same input
          # gives the same decision. A nil +failure+ means the run did not
          # fail.
          #
          # @param failure [RunFailure, nil]
          # @param attempt [Integer]
          # @param side_effects [SideEffects]
          # @param policy [RunRetryPolicy]
          # @param random [Float] in [0, 1), picks the jitter
          # @return [RetryDecision]
          def decide(failure, attempt, side_effects, policy, random = 0.0)
            reason = admission(failure, policy, side_effects)
            return RetryDecision.stop(reason) if reason

            resume = resumable?(failure, side_effects, policy)
            reason = stage_or_limit(failure, attempt, resume, paid?(policy, side_effects), policy)
            return RetryDecision.stop(reason) if reason

            delay = failure.evidence.retry_after_ms || policy.backoff_ms(failure.category, attempt, random)
            return RetryDecision.resume(delay) if resume

            reason = repeat_reason(side_effects, policy)
            reason ? RetryDecision.stop(reason) : RetryDecision.retry(delay)
          end

          # Reads +Loop.run+'s +run_retry:+.
          #
          # @param value [RunRetry, RunRetryPolicy, Hash, true, false, nil]
          # @return [RunRetry, nil] nil for nil or false
          def coerce(value)
            case value
            when nil, false then nil
            when RunRetry then value
            else new(RunRetryPolicy.coerce(value))
            end
          end

          private

          # Rules 1 to 9's first half: whether the failure may be retried at all.
          def admission(failure, policy, effects)
            return :not_failed if failure.nil?
            return :cancel_requested if %i[cancelled aborted].include?(failure.category)
            return :missing_failure_signal if failure.evidence_level == :none
            return :hard_quota if failure.category == :insufficient_quota
            return :non_retryable_category unless category_allows?(failure)
            return :not_retryable unless failure.retryable

            paid = paid_reason(failure) if paid?(policy, effects)
            return paid if paid

            after = failure.evidence.retry_after_ms
            :retry_after_too_long if after && after > policy.max_retry_after_ms
          end

          def stage_or_limit(failure, attempt, resume, paid, policy)
            if %i[timeout empty_output].include?(failure.category)
              safe = failure.stage == :first_token_wait || (resume && failure.stage == :post_tool_resume)
              return :unsafe_failure_stage unless safe
            end
            limit = paid ? [policy.max_retries, 1].min : policy.max_retries
            :attempt_limit_reached if attempt > limit
          end

          def repeat_reason(effects, policy)
            return :user_visible_output_seen if effects.visible_output.positive?

            unrepeatable = policy.replay_idempotent_tools ? effects.non_idempotent_calls : effects.tool_calls
            return :tool_call_seen if unrepeatable.positive?

            :artifact_write_seen if effects.writes.positive?
          end

          def paid?(policy, effects) = policy.billable || effects.billable_submits.positive?

          def paid_reason(failure)
            if %i[network timeout].include?(failure.category) || failure.mechanism == :transport_failure
              :billable_network_rejection
            elsif !(real_429?(failure) || failure.evidence.http_status == 503)
              :billable_status_not_retryable
            end
          end

          def real_429?(failure)
            failure.evidence.error_variant == 'rate_limit' || failure.evidence.http_status == 429
          end

          def category_allows?(failure)
            case failure.category
            when :rate_limit then real_429?(failure)
            when :server, :network
              status = failure.evidence.http_status
              status.nil? || status >= 500
            else RETRYABLE_CATEGORIES.include?(failure.category)
            end
          end

          def resumable?(failure, effects, policy)
            policy.resume && effects.tool_calls.positive? && RESUMABLE_STAGES.include?(failure.stage)
          end
        end

        # @return [RunRetryPolicy]
        attr_reader :policy

        # @param policy [RunRetryPolicy, Hash]
        # @param sleeper [#call, nil] waits the delay, in seconds; defaults
        #   to the transport's ({Cosmos::Llm::Transport.sleeper}), and to
        #   the run's cancel token when there is none set
        # @param random [#call, nil] a Float in [0, 1) for the jitter;
        #   defaults to {Cosmos::Llm::Transport.random}
        def initialize(policy = RunRetryPolicy.new, sleeper: nil, random: nil)
          @policy = RunRetryPolicy.coerce(policy)
          @sleeper = sleeper
          @random = random
        end

        # Completes +run+, recovering from failures the policy allows.
        #
        # Each failed attempt is classified with {Tool.classify_run} over
        # every event in +log+, decided with {.decide} and announced as a
        # +retry_decided+ event (also for the final stop). A retry undoes
        # the attempt's messages ({Cosmos::Llm::Chat#rewind_to}); a resume
        # answers calls left without a result with {LOST_RESULT_TEXT} and
        # appends {CONTINUATION_MESSAGE}. Each attempt numbers its turns from
        # 1, so {Tool.classify_run} reads it as an attempt of its own. A
        # cancel during the wait ends the run with the original error.
        #
        # @param run [Loop::Run]
        # @param log [Array<Hash>] the run's events, as its +events:+ sink
        #   records them
        # @return [Hash] the run's result
        # @raise [StandardError] the last attempt's error, when the policy
        #   gives up
        def run(run, log:)
          attempt = 0
          loop do
            attempt += 1
            mark = run.begin_attempt
            begin
              return run.complete
            rescue Cosmos::Llm::CancelledError
              raise
            rescue StandardError => e
              decision = decide_after(e, attempt, run, log)
              run.retry_decided(attempt, decision)
              raise e if decision.stop? || !wait(decision.delay, run.token)

              decision.retry? ? run.rewind(mark) : run.resume(decision.message)
            end
          end
        end

        # Whether the transport already retried the request that failed:
        # see "How it stacks" above.
        #
        # @param error [Exception]
        # @param failure [RunFailure]
        # @param transport [Cosmos::Llm::Transport::RetryPolicy, nil] the
        #   client's transport retry policy
        # @return [Boolean]
        def self.transport_retried?(error, failure, transport)
          stopped = error.respond_to?(:stopped_because) ? error.stopped_because : nil
          return stopped == :attempts_exhausted if stopped
          return false unless transport && transport.max_attempts > 1
          return false if failure.stage == :mid_stream

          if error.is_a?(Cosmos::Llm::ServerError)
            status = failure.evidence.http_status
            return status.nil? || Cosmos::Llm::Transport::RETRY_STATUSES.include?(status)
          end
          error.is_a?(Cosmos::Llm::RateLimitError) || error.is_a?(Cosmos::Llm::NetworkError)
        end

        private

        def decide_after(error, attempt, run, log)
          # A cancel, or a run deadline that passed, is not retried.
          return RetryDecision.stop(:cancel_requested) if run.token&.cancelled?

          failure = Tool.classify_run(log, error)
          effects = SideEffects.from_events_with(log) { |name, input| run.call_traits(name, input) }
          # A failure the transport already retried has used the recoveries.
          retried = RunRetry.transport_retried?(error, failure, run.transport_policy)
          counted = retried ? attempt + policy.max_retries : attempt
          RunRetry.decide(failure, counted, effects, policy, random)
        end

        def random = (@random || Cosmos::Llm::Transport.random).call

        # Waits; false when a cancel came first or meanwhile.
        def wait(seconds, cancel)
          return false if cancel&.cancelled?

          sleeper = @sleeper || Cosmos::Llm::Transport.custom_sleeper
          Cosmos::Llm::CancelToken.with_current(cancel) { Cosmos::Llm::CancelToken.pause(seconds, sleeper: sleeper) }
          !cancel&.cancelled?
        rescue Cosmos::Llm::CancelledError
          false
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
