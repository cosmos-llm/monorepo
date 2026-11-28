# frozen_string_literal: true

require 'cosmos/llm'

module Cosmos
  module Llm
    module Tool
      # Did a run that ended "successfully" actually finish? The Ruby half
      # of the Rust +cosmos_llm_tool::completion+ module (+lib/TODO/-1120+).
      #
      # A run's +reason+ says why the loop stopped. Once it says
      # +:finished+, {Completion.assess} answers whether the model finished,
      # ran out of output tokens, handed control back with a question, or
      # left work open. It is a pure function of {CompletionEvidence}. The
      # first rule that applies wins:
      #
      # 1. +truncated+: the final reply stopped for length (+length+,
      #    +max_tokens+, +max_output_tokens+, +model_length+, any case),
      #    however complete the text looks.
      # 2. +no_signal+: the run did not finish (step cap, budget, cancel,
      #    timeout, ...).
      # 3. +unfinished+: the caller reported open todo items.
      # 4. +done_authenticated+: the final turn carries an authenticated
      #    done marker ({Cosmos::Llm::Integrity::MarkerProtocol}) outside a
      #    code fence, followed by visible text.
      # 5. +asked_user+: the final turn's last line of prose is a question.
      # 6. +no_signal+: a done marker was expected and is missing.
      # 7. +done+.
      #
      # {Completion}, {CompletionEvidence} and {RunVerdict} have the Rust
      # serde shape and round-trip its goldens. A stop reason is
      # +{"type": "finished"}+ on the wire and a Symbol here.
      #
      # @example
      #   e = Cosmos::Llm::Tool::CompletionEvidence.new(stop: :finished, final_text: 'All tests pass.',
      #                                                 finish_reason: 'max_tokens')
      #   Cosmos::Llm::Tool::Completion.assess(e).type # => :truncated
      module Completions
        # Finish reasons that mean the model ran out of output tokens.
        LENGTH_REASONS = %w[length max_tokens max_output_tokens model_length].freeze

        # @param reason [String, Symbol, nil]
        # @return [Boolean] whether a provider finish reason means the
        #   output was cut for length
        def self.length_finish?(reason) = !reason.nil? && LENGTH_REASONS.include?(reason.to_s.downcase)

        # Whether the last line of prose in +text+ (outside code fences)
        # is a question.
        #
        # @param text [String]
        # @return [Boolean]
        def self.ends_with_question?(text)
          fenced = false
          last = nil
          text.to_s.each_line do |line|
            trimmed = line.strip
            if trimmed.start_with?('```', '~~~')
              fenced = !fenced
              last = nil
            elsif !fenced && !trimmed.empty?
              last = trimmed
            end
          end
          !fenced && !last.nil? && last.end_with?('?', '？')
        end

        # @api private
        def self.stop_h(stop) = { 'type' => stop.to_s }

        # @api private
        def self.stop_of(value)
          value = value['type'] || value[:type] if value.is_a?(Hash)
          value&.to_sym
        end
      end

      # Completion types, as the Rust +Completion+ tags.
      COMPLETION_TYPES = %i[done done_authenticated truncated asked_user unfinished no_signal].freeze

      # Whether the work finished; see {Completions}. +finish_reason+ is
      # set for +truncated+, +todos+ for +unfinished+, +stop+ for
      # +no_signal+.
      Completion = Data.define(:type, :finish_reason, :todos, :stop) do
        def initialize(type:, finish_reason: nil, todos: nil, stop: nil)
          type = type.to_sym
          raise ArgumentError, "unknown completion #{type.inspect}" unless COMPLETION_TYPES.include?(type)

          super(type: type, finish_reason: finish_reason&.to_s, todos: todos && Array(todos).map(&:to_s).freeze,
                stop: Completions.stop_of(stop))
        end

        # Assesses a run. Pure: the same evidence gives the same verdict.
        #
        # @param evidence [CompletionEvidence]
        # @return [Completion]
        def self.assess(evidence)
          e = evidence
          return new(type: :truncated, finish_reason: e.finish_reason) if Completions.length_finish?(e.finish_reason)
          return new(type: :no_signal, stop: e.stop) unless e.stop == :finished
          return new(type: :unfinished, todos: e.open_todos) unless e.open_todos.empty?
          return new(type: :done_authenticated) if e.signalled?
          return new(type: :asked_user) if Completions.ends_with_question?(e.final_text)

          e.done_marker ? new(type: :no_signal, stop: e.stop) : new(type: :done)
        end

        # @param hash [Hash, Completion] the serde shape, string or symbol keys
        # @return [Completion]
        def self.from_h(hash)
          return hash if hash.is_a?(Completion)

          h = hash.transform_keys(&:to_sym)
          new(type: h[:type], finish_reason: h[:finish_reason], todos: h[:todos], stop: h[:stop])
        end

        # @return [Boolean] whether the run reads as finished: +done+,
        #   +done_authenticated+ or +asked_user+
        def complete? = %i[done done_authenticated asked_user].include?(type)

        # @return [Hash] the Rust serde shape
        def to_h
          h = { 'type' => type.to_s }
          h['finish_reason'] = finish_reason if type == :truncated
          h['todos'] = todos.dup if type == :unfinished
          h['stop'] = Completions.stop_h(stop) if type == :no_signal
          h
        end

        def to_json(*args) = to_h.to_json(*args)
      end

      # What {Completion.assess} reads: why the loop stopped, the final
      # reply's finish reason, its visible text (markers removed) and the
      # markers found in it, open todo items, and the name of the done
      # marker the model was told to write.
      CompletionEvidence = Data.define(:stop, :finish_reason, :final_text, :markers, :open_todos, :done_marker) do
        def initialize(stop:, finish_reason: nil, final_text: '', markers: [], open_todos: [], done_marker: nil)
          super(stop: Completions.stop_of(stop), finish_reason: finish_reason&.to_s, final_text: final_text.to_s,
                markers: Array(markers).map { |m| Cosmos::Llm::Integrity::Marker.from_h(m) }.freeze,
                open_todos: Array(open_todos).map(&:to_s).freeze, done_marker: done_marker&.to_s)
        end

        # The final turn's text and markers, read from a run's events:
        # what follows the last +turn_started+.
        #
        # @param events [Array<Hash>] AgentEvents in their serde shape
        # @param stop [Symbol]
        # @param finish_reason [String, nil]
        # @return [CompletionEvidence]
        def self.from_events(events, stop:, finish_reason: nil)
          events = Array(events)
          type = ->(e) { (e['type'] || e[:type]).to_s }
          start = events.rindex { |e| type.call(e) == 'turn_started' } || 0
          tail = events.drop(start)
          text = tail.select { |e| type.call(e) == 'text_delta' }.map { |e| e['text'] || e[:text] }.join
          markers = tail.select { |e| type.call(e) == 'marker' }.map { |e| e['marker'] || e[:marker] }
          new(stop: stop, finish_reason: finish_reason, final_text: text, markers: markers)
        end

        # @param hash [Hash] the serde shape, string or symbol keys
        # @return [CompletionEvidence]
        def self.from_h(hash)
          h = hash.transform_keys(&:to_sym)
          new(**h.slice(*members).compact)
        end

        # Whether the final turn carries the expected done marker,
        # authenticated, outside a fence, with visible text after it.
        #
        # @return [Boolean]
        def signalled?
          return false unless done_marker

          markers.any? do |m|
            m.name == done_marker && m.authenticated && !m.fenced &&
              !final_text.byteslice(m.offset..).to_s.strip.empty?
          end
        end

        # @return [Hash] the Rust serde shape
        def to_h
          h = { 'stop' => Completions.stop_h(stop) }
          h['finish_reason'] = finish_reason if finish_reason
          h['final_text'] = final_text
          h['markers'] = markers.map(&:to_h) unless markers.empty?
          h['open_todos'] = open_todos.dup unless open_todos.empty?
          h['done_marker'] = done_marker if done_marker
          h
        end

        def to_json(*args) = to_h.to_json(*args)
      end

      # What a run's +run_verdict+ event carries and its result holds:
      # whether the work finished, and the output contract's result when
      # the run declared one.
      RunVerdict = Data.define(:completion, :deliverable) do
        def initialize(completion:, deliverable: nil)
          super(completion: Completion.from_h(completion),
                deliverable: deliverable && DeliverableCheck.from_h(deliverable))
        end

        # @param hash [Hash, RunVerdict]
        # @return [RunVerdict]
        def self.from_h(hash)
          return hash if hash.is_a?(RunVerdict)

          new(completion: hash['completion'] || hash[:completion],
              deliverable: hash['deliverable'] || hash[:deliverable])
        end

        # @return [Boolean] complete, and any contract met
        def success? = completion.complete? && (deliverable.nil? || deliverable.valid?)

        # @return [Hash] the Rust serde shape
        def to_h
          h = { 'completion' => completion.to_h }
          h['deliverable'] = deliverable.to_h if deliverable
          h
        end

        def to_json(*args) = to_h.to_json(*args)
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
