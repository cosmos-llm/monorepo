# frozen_string_literal: true

module Cosmos
  module Llm
    # Feedback scores. See {Cosmos::Llm::Observe}.
    module Observe
      # The default score name.
      USER_RATING = 'user_rating'

      # Which way a score points.
      VERDICTS = %i[positive neutral negative].freeze

      # Feedback as a label on a run, for building eval records (+-1114+).
      # +reason+ is unredacted: a label stays in-process, so redact it
      # before writing it anywhere. The Rust +FeedbackLabel+.
      FeedbackLabel = Data.define(:run_id, :name, :verdict, :value, :reason) do
        def initialize(run_id:, name:, verdict:, value:, reason: nil)
          super(run_id: run_id.to_s, name: name.to_s, verdict: Observe.enum(verdict, VERDICTS, 'verdict'),
                value: Float(value), reason: reason)
        end

        # @param hash [Hash]
        # @return [FeedbackLabel]
        def self.from_h(hash) = new(**members.to_h { |m| [m, Observe.fetch(hash, m)] })

        # @return [Hash] the serde shape
        def to_h
          { 'run_id' => run_id, 'name' => name, 'verdict' => verdict.to_s, 'value' => value,
            'reason' => reason }.compact
        end

        def to_json(*args) = to_h.to_json(*args)
      end

      # A score for a run: usually a user's thumbs up (+1) or down (-1) and
      # why. Goes out through every exporter as a +score+ event, and becomes
      # a {FeedbackLabel} for eval records. The Rust +Feedback+.
      #
      # @example
      #   f = Cosmos::Llm::Observe::Feedback.thumbs('run-7', false, 'wrong file, see bob@example.com')
      #   e = f.to_batch.events.first
      #   e.body # => { "name" => "user_rating", "reason" => "wrong file, see [REDACTED:email]", "value" => -1.0 }
      #   f.label.verdict # => :negative
      Feedback = Data.define(:run_id, :name, :value, :reason, :timestamp_ms) do
        def initialize(run_id:, value:, name: USER_RATING, reason: nil, timestamp_ms: nil)
          super(run_id: run_id.to_s, name: name.to_s, value: Float(value), reason: reason, timestamp_ms: timestamp_ms)
        end

        # +1 for up, -1 for down.
        #
        # @return [Feedback]
        def self.thumbs(run_id, thumbs_up, reason = nil)
          new(run_id: run_id, value: thumbs_up ? 1.0 : -1.0, reason: reason)
        end

        # @param hash [Hash]
        # @return [Feedback]
        def self.from_h(hash)
          new(**members.to_h { |m| [m, Observe.fetch(hash, m)] }.compact)
        end

        # @return [Hash] the serde shape
        def to_h
          { 'run_id' => run_id, 'name' => name, 'value' => value, 'reason' => reason,
            'timestamp_ms' => timestamp_ms }.compact
        end

        def to_json(*args) = to_h.to_json(*args)

        # @return [Feedback] renamed
        def named(name) = with(name: name.to_s)

        # @return [Feedback] with when it was given, in Unix milliseconds
        def at(timestamp_ms) = with(timestamp_ms: timestamp_ms)

        # @return [Symbol] +:positive+, +:neutral+ or +:negative+
        def verdict
          if value.positive? then :positive
          elsif value.negative? then :negative
          else :neutral
          end
        end

        # The stable id: purpose +score+, body +{run_id}/{name}+, so scoring
        # a run again replaces the earlier score in a store keyed by id.
        #
        # @return [String]
        def id = Observe.event_id('score', 'score', "#{run_id}/#{name}")

        # The score as a one-event batch, with the reason masked.
        #
        # @param redactor [Redactor]
        # @return [ExportBatch]
        def to_batch(redactor = Redactor.builtin)
          masked = reason&.then { |r| redactor.mask(r).first }
          event = TraceEvent.new(id: id, run_id: run_id, seq: 0, kind: :task_run, observation_id: run_id,
                                 event_type: 'score', timestamp_ms: timestamp_ms,
                                 body: { 'name' => name, 'value' => value, 'reason' => masked })
          Observe.redacted_batch([event])
        end

        # @return [FeedbackLabel]
        def label = FeedbackLabel.new(run_id: run_id, name: name, verdict: verdict, value: value, reason: reason)
      end
    end
  end
end
