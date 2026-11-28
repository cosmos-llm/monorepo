# frozen_string_literal: true

module Cosmos
  module Llm
    # Readable transcripts. See {Cosmos::Llm::Observe}.
    module Observe
      # The schema name in a transcript header.
      TRANSCRIPT_SCHEMA = 'cosmos-llm-transcript'

      # The transcript format version.
      TRANSCRIPT_V = 1

      # A readable JSONL transcript of a run, the human-oriented sibling of
      # the session log. A port of the Rust +Transcript+; its lines are the
      # Rust +TranscriptLine+ serde shape (+header+, +user+, +text+,
      # +thinking+, +tool_call+, +tool_result+, +error+), as string-keyed
      # hashes in Rust's field order.
      #
      # Adjacent text deltas become one +text+ block and adjacent reasoning
      # deltas one +thinking+ block; tool calls and results are kept whole;
      # telemetry (turn boundaries, usage, approvals, streaming argument and
      # output fragments, timelines) is dropped.
      #
      # Every line passes through an {AgentEventRedactor}. Text blocks are
      # redacted after merging, so a secret split across deltas is still
      # caught. Tool inputs and results follow the payload policy, which
      # drops unlisted tools by default.
      #
      # @example
      #   t = Cosmos::Llm::Observe::Transcript.new
      #   t.user('Say hi')
      #   t.push('type' => 'text_delta', 'text' => 'Hi ')
      #   t.push('type' => 'text_delta', 'text' => 'there')
      #   t.to_jsonl.lines.last # => "{\"type\":\"text\",\"text\":\"Hi there\"}\n"
      class Transcript
        # Streaming fragments of a call: not boundaries between blocks.
        FRAGMENTS = %w[tool_call_started tool_call_args_delta tool_output_delta].freeze

        # @param redactor [AgentEventRedactor]
        # @param run_id [String, nil] named in the header
        def initialize(redactor: AgentEventRedactor.new, run_id: nil)
          @redactor = redactor
          @run_id = run_id
          @lines = []
          @pending = nil
        end

        # The transcript of +events+, after an optional +prompt+, as JSONL.
        # Rust's +transcript::export_jsonl+.
        #
        # @param prompt [String, nil]
        # @param events [Array<Hash>]
        # @return [String]
        def self.export_jsonl(prompt, events, redactor: AgentEventRedactor.new, run_id: nil)
          t = new(redactor: redactor, run_id: run_id)
          t.user(prompt) if prompt
          events.each { |e| t.push(e) }
          t.to_jsonl
        end

        # Adds a user message, such as the prompt that started the run.
        #
        # @return [self]
        def user(text)
          flush
          @lines << { 'type' => 'user', 'text' => redact_text(text) }
          self
        end

        # Adds one event.
        #
        # @param event [Hash]
        # @return [self]
        def push(event)
          event = Observe.plain_json(event)
          type = event['type']
          return delta(type == 'thinking_delta', event['text'].to_s) if %w[text_delta thinking_delta].include?(type)

          # Still seen by the redactor, which learns call ids from them.
          return tap { @redactor.redact_event(event) } if FRAGMENTS.include?(type)

          flush
          line = line_for(@redactor.redact_event(event))
          @lines << line if line
          self
        end

        # Lets a transcript stand where an +events:+ sink goes.
        alias << push

        # @return [Array<Hash>] the lines so far, header first
        def lines
          flush
          [{ 'type' => 'header', 'schema' => TRANSCRIPT_SCHEMA, 'v' => TRANSCRIPT_V, 'run_id' => @run_id }.compact,
           *@lines]
        end

        # @return [String] the lines as JSON, each ending in a newline
        def to_jsonl = lines.map { |l| "#{JSON.generate(l)}\n" }.join

        private

        def delta(thinking, text)
          if @pending && @pending.first == thinking
            @pending[1] += text
          else
            flush
            @pending = [thinking, text.dup]
          end
          self
        end

        def line_for(event)
          case event['type']
          when 'input_delivered' then { 'type' => 'user', 'text' => event['text'] }
          when 'tool_call_ready'
            { 'type' => 'tool_call', 'call_id' => event['call_id'], 'name' => event['name'], 'input' => event['input'] }
          when 'tool_finished' then { 'type' => 'tool_result', 'call_id' => event['call_id'],
                                      'result' => event['result'] }
          when 'error' then { 'type' => 'error', 'message' => event['message'] }
          end
        end

        def redact_text(text) = @redactor.redact_event('type' => 'text_delta', 'text' => text.to_s)['text']

        def flush
          return unless @pending

          thinking, text = @pending
          @pending = nil
          # Empty reasoning frames carry nothing worth a line.
          return if text.empty?

          @lines << { 'type' => thinking ? 'thinking' : 'text', 'text' => redact_text(text) }
        end
      end
    end
  end
end
