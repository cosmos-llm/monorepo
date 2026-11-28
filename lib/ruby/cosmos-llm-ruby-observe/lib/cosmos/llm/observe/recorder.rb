# frozen_string_literal: true

module Cosmos
  module Llm
    # Eval records from a run's events. See {Cosmos::Llm::Observe}.
    module Observe
      # The completions that count as complete (the Rust +Completion::is_complete+).
      COMPLETE_COMPLETIONS = %w[done done_authenticated asked_user].freeze

      # Maps a +run_verdict+'s verdict (the Rust +RunVerdict+ serde shape:
      # +completion+ and an optional +deliverable+) to a record outcome.
      #
      # @param verdict [Hash]
      # @return [Symbol] one of {RECORD_OUTCOMES}
      def self.outcome_of(verdict)
        verdict = plain_json(verdict)
        completion = verdict['completion'].is_a?(Hash) ? verdict['completion']['type'].to_s : verdict['completion'].to_s
        deliverable = verdict['deliverable']
        complete = COMPLETE_COMPLETIONS.include?(completion)
        return :success if complete && (deliverable.nil? || deliverable['status'] == 'valid')

        case completion
        when 'truncated' then :truncated
        when 'asked_user' then :asked_user
        when 'unfinished' then :unfinished
        when 'no_signal' then :no_signal
        else complete ? :deliverable_invalid : :unknown
        end
      end

      # Builds one run's {EvalRecord} from its events; the Rust
      # +EvalRecorder+. Push each event (the Rust +AgentEvent+ serde shape,
      # as +Cosmos::Llm::Tool::Loop+'s +events:+ log has it) as it happens,
      # then {#finish}. It takes from the stream:
      #
      # - the final answer: the text of the last turn that wrote any, merged
      #   from its deltas and masked whole (so a secret split across deltas is
      #   still caught), as output field +answer+ (see +output_field:+);
      # - usage, from the last +usage+ event's running total;
      # - the outcome, from +run_verdict+ (or +failed+ after an +error+ with
      #   no verdict).
      #
      # Inputs, the prompt digest and the model come from the host, through
      # {#builder}: the loop's events do not carry them. Tool payloads are
      # never recorded.
      #
      # @example
      #   rec = Cosmos::Llm::Observe::EvalRecorder.new('run-1')
      #   rec.builder { |b| b.input('question', 'hi').model('m').prompt_digest('abc') }
      #   rec << { 'type' => 'turn_started', 'turn' => 1 }
      #   rec << { 'type' => 'text_delta', 'text' => 'key sk-ant-api03-' }
      #   rec << { 'type' => 'text_delta', 'text' => 'abcdefghijklmnopqrstuvwxyz0123456789' }
      #   rec << { 'type' => 'run_verdict', 'verdict' => { 'completion' => { 'type' => 'done' } } }
      #   rec.finish.outputs['answer']  # => "key [REDACTED:anthropic]"
      class EvalRecorder
        # The output field the final answer goes in unless set otherwise.
        DEFAULT_OUTPUT_FIELD = 'answer'

        # @param run_id [String]
        # @param redactor [Redactor] everything recorded is masked with it
        # @param output_field [String]
        def initialize(run_id, redactor: Redactor.builtin, output_field: DEFAULT_OUTPUT_FIELD)
          @builder = EvalRecord.builder(run_id, redactor: redactor)
          @output_field = output_field.to_s
          @turn_text = +''
          @last_text = nil
          @usage = nil
          @outcome = nil
          @traced = false
        end

        # Adds what the host knows: inputs, the prompt digest, the model,
        # feedback.
        #
        # @yield [builder] a {RecordBuilder}; the block's value replaces it
        #   when it is one
        # @return [self]
        def builder
          result = yield @builder
          @builder = result if result.is_a?(RecordBuilder)
          self
        end

        # Adds one event.
        #
        # @param event [Hash]
        # @return [self]
        def push(event)
          event = Observe.plain_json(event)
          @traced = true
          case event['type']
          when 'turn_started', 'turn_finished' then end_turn
          when 'text_delta' then @turn_text << event['text'].to_s
          when 'usage' then record_usage(event['total'])
          when 'run_verdict' then @outcome = Observe.outcome_of(event['verdict'])
          when 'error' then @outcome ||= :failed
          end
          self
        end
        alias << push

        # @return [EvalRecord]
        def finish
          end_turn
          b = @builder
          b = b.output(@output_field, @last_text) if @last_text
          b = b.usage(@usage) if @usage
          b = b.outcome(@outcome) if @outcome
          b = b.traced if @traced
          b.build
        end

        private

        def end_turn
          return if @turn_text.empty?

          @last_text = @turn_text
          @turn_text = +''
        end

        def record_usage(total)
          return unless total.is_a?(Hash)

          @usage = RecordUsage.new(prompt_tokens: total['prompt_tokens'].to_i,
                                   completion_tokens: total['completion_tokens'].to_i,
                                   total_tokens: total['total_tokens'], cost: total['cost'])
        end
      end
    end
  end
end
