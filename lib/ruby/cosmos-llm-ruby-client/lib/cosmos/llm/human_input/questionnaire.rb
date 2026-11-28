# frozen_string_literal: true

require 'json'
require 'securerandom'
require 'cosmos/llm/errors'

module Cosmos
  module Llm
    module HumanInput
      # How long a {Draft} can be confirmed for, in milliseconds (15 minutes).
      DRAFT_TTL_MS = 15 * 60 * 1000

      # One question of a {Questionnaire}: its +id+ (the key of its answer),
      # the +prompt+, a JSON Schema for the answer (nil accepts anything),
      # and whether confirming needs an answer to it. Mirrors the Rust
      # +Question+.
      Question = Data.define(:id, :prompt, :schema, :required) do
        def initialize(id:, prompt:, schema: nil, required: true)
          super(id: id.to_s, prompt: prompt.to_s, schema: schema.nil? ? nil : JSON.parse(JSON.generate(schema)).freeze,
                required: required ? true : false)
        end

        # @param hash [Hash]
        # @return [Question]
        def self.from_h(hash)
          hash = hash.transform_keys(&:to_s)
          new(id: hash.fetch('id'), prompt: hash.fetch('prompt'), schema: hash['schema'],
              required: hash.fetch('required', true))
        end

        # @return [Hash] string keys, in the Rust serde shape
        def to_h = { 'id' => id, 'prompt' => prompt, 'schema' => schema, 'required' => required }
      end

      # What {Questionnaire#remaining} found: the questions still open
      # (required ones first, then in order), the ids answered, one
      # +id: value+ line per answer, and whether every required question
      # has one.
      Collected = Data.define(:remaining, :answered, :summary, :complete) do
        # @return [Hash] string keys, in the Rust serde shape
        def to_h
          { 'remaining' => remaining.map(&:to_h), 'answered' => answered, 'summary' => summary, 'complete' => complete }
        end
      end

      # An open set of answers waiting for confirmation: a random id, a
      # 24-byte nonce (hex) the confirming party presents, the digest of the
      # questionnaire it was drafted from, the answers known then, and when
      # it was opened and stops being confirmable (Unix milliseconds).
      Draft = Data.define(:id, :nonce, :questionnaire_digest, :known, :created_at_ms, :expires_at_ms) do
        # @param hash [Hash]
        # @return [Draft]
        def self.from_h(hash)
          hash = hash.transform_keys(&:to_s)
          new(id: hash.fetch('id'), nonce: hash.fetch('nonce'),
              questionnaire_digest: hash.fetch('questionnaire_digest'), known: hash['known'] || {},
              created_at_ms: hash.fetch('created_at_ms'), expires_at_ms: hash.fetch('expires_at_ms'))
        end

        # @return [Hash] string keys, in the Rust serde shape
        def to_h
          { 'id' => id, 'nonce' => nonce, 'questionnaire_digest' => questionnaire_digest, 'known' => known,
            'created_at_ms' => created_at_ms, 'expires_at_ms' => expires_at_ms }
        end
      end

      # A confirmed set of answers: the draft's known ones overridden by
      # those confirmed, and their digest, which makes confirming idempotent.
      Confirmation = Data.define(:draft_id, :answers, :answers_digest, :confirmed_at_ms) do
        # @param hash [Hash]
        # @return [Confirmation]
        def self.from_h(hash)
          hash = hash.transform_keys(&:to_s)
          new(draft_id: hash.fetch('draft_id'), answers: hash.fetch('answers'),
              answers_digest: hash.fetch('answers_digest'), confirmed_at_ms: hash.fetch('confirmed_at_ms'))
        end

        # @return [Hash] string keys, in the Rust serde shape
        def to_h
          { 'draft_id' => draft_id, 'answers' => answers, 'answers_digest' => answers_digest,
            'confirmed_at_ms' => confirmed_at_ms }
        end
      end

      # Why {Confirmations#confirm} refused, in the Rust +ConfirmError+
      # shape ({#to_h}): +:incomplete+ (+missing+ ids), +:unknown+ (+ids+),
      # +:invalid+ (+id+, +message+), +:conflict+, +:expired+ or +:mismatch+
      # (each with +draft_id+).
      class ConfirmError < LocalError
        # @return [Symbol]
        attr_reader :type

        # @return [Hash] the variant's fields, string keys
        attr_reader :fields

        # @param type [Symbol]
        # @param fields [Hash]
        def initialize(type, **fields)
          @type = type.to_sym
          @fields = fields.transform_keys(&:to_s).freeze
          super(describe)
        end

        # @param hash [Hash]
        # @return [ConfirmError]
        def self.from_h(hash)
          hash = hash.transform_keys(&:to_s)
          new(hash.fetch('type'), **hash.except('type').transform_keys(&:to_sym))
        end

        # @return [Hash] string keys
        def to_h = { 'type' => type.to_s }.merge(fields)

        private

        def describe
          f = fields
          case type
          when :incomplete then "missing answers: #{f['missing'].join(', ')}"
          when :unknown then "unknown questions: #{f['ids'].join(', ')}"
          when :invalid then "answer to #{f['id']} is invalid: #{f['message']}"
          else "draft #{f['draft_id']} #{DRAFT_PROBLEMS.fetch(type, 'does not match')}"
          end
        end

        DRAFT_PROBLEMS = { conflict: 'was already confirmed with different answers', expired: 'has expired' }.freeze
        private_constant :DRAFT_PROBLEMS
      end

      # A list of questions to collect answers for, then confirm once.
      # Mirrors the Rust +Questionnaire+:
      #
      # 1. {#remaining} is pure: the questions and what is known give the
      #    questions still open and a summary;
      # 2. {#draft} opens a {Draft} that expires after {DRAFT_TTL_MS};
      # 3. {Confirmations#confirm} checks the answers and records them,
      #    idempotent by answer digest.
      #
      # In a tool, {HumanInput.collect} asks the open questions one by one,
      # so a {Chat} pauses on each.
      #
      # @example
      #   q = Cosmos::Llm::HumanInput::Questionnaire.new([
      #     Cosmos::Llm::HumanInput::Question.new(id: 'audience', prompt: 'Who is it for?'),
      #     Cosmos::Llm::HumanInput::Question.new(id: 'tone', prompt: 'Formal or casual?',
      #                                           schema: { 'enum' => %w[formal casual] })
      #   ])
      #   q.remaining('audience' => 'developers').remaining.map(&:id) # => ["tone"]
      Questionnaire = Data.define(:questions) do
        def initialize(questions: [])
          super(questions: Array(questions).map { |q| q.is_a?(Question) ? q : Question.from_h(q) }.freeze)
        end

        # @param hash [Hash]
        # @return [Questionnaire]
        def self.from_h(hash) = new(questions: hash.transform_keys(&:to_s)['questions'] || [])

        # @return [Hash] string keys, in the Rust serde shape
        def to_h = { 'questions' => questions.map(&:to_h) }

        # A digest of the questions, so a draft cannot be confirmed against
        # a questionnaire that changed. The same as the Rust one.
        #
        # @return [String] 64 hex characters
        def digest = HumanInput.digest(to_h)

        # The questions still open given +known+, and a summary. Pure.
        #
        # @param known [Hash] answers by question id
        # @return [Collected]
        def remaining(known = {})
          known = HumanInput.stringify(known)
          answered, open = questions.partition { |q| !known[q.id].nil? }
          open = open.partition(&:required).flatten
          Collected.new(remaining: open, answered: answered.map(&:id), summary: Questionnaire.summary(answered, known),
                        complete: open.none?(&:required))
        end

        # @api private
        def self.summary(answered, known) = answered.map { |q| "#{q.id}: #{render(known[q.id])}" }.join("\n")

        # Opens a draft over +known+ at +now_ms+.
        #
        # @param known [Hash]
        # @param now_ms [Integer] Unix milliseconds
        # @return [Draft]
        def draft(known = {}, now_ms = HumanInput.now_ms)
          Draft.new(id: SecureRandom.hex(16), nonce: SecureRandom.hex(24), questionnaire_digest: digest,
                    known: HumanInput.stringify(known), created_at_ms: now_ms, expires_at_ms: now_ms + DRAFT_TTL_MS)
        end

        # The ids of required questions without an answer in +answers+.
        #
        # @param answers [Hash] string keys
        # @return [Array<String>]
        def missing(answers) = questions.select { |q| q.required && answers[q.id].nil? }.map(&:id)

        # @api private
        def self.render(value) = value.is_a?(String) ? value : JSON.generate(value)
      end

      # The confirmations made so far, by draft id, keeping the most recent
      # +capacity+. A confirmation is recorded only once the answers are
      # complete and valid, so a refused confirm can be retried. Serializes
      # with {#to_h} for a host to keep between requests.
      class Confirmations
        # Confirmations kept by default.
        DEFAULT_CAPACITY = 1024

        # @param capacity [Integer]
        def initialize(capacity = DEFAULT_CAPACITY)
          @capacity = [capacity.to_i, 1].max
          @by_draft = {}
        end

        # @param hash [Hash] {#to_h}
        # @return [Confirmations]
        def self.from_h(hash, capacity: DEFAULT_CAPACITY)
          new(capacity).tap do |book|
            Array(hash['confirmations'] || hash[:confirmations]).each { |c| book.store(Confirmation.from_h(c)) }
          end
        end

        # @param draft_id [String]
        # @return [Confirmation, nil]
        def get(draft_id) = @by_draft[draft_id.to_s]

        # Confirms +draft+ with +answers+ (merged over its known ones),
        # presenting +nonce+, at +now_ms+. Confirming the same answers again
        # returns the same {Confirmation}, even after the draft expired.
        #
        # @param questionnaire [Questionnaire]
        # @param draft [Draft]
        # @param nonce [String]
        # @param answers [Hash]
        # @param now_ms [Integer]
        # @return [Confirmation]
        # @raise [ConfirmError]
        def confirm(questionnaire, draft, nonce, answers, now_ms = HumanInput.now_ms)
          match!(questionnaire, draft, nonce)
          merged = draft.known.merge(HumanInput.stringify(answers))
          digest = HumanInput.digest(merged)
          done = repeat(draft, digest)
          return done if done
          raise ConfirmError.new(:expired, draft_id: draft.id) if now_ms > draft.expires_at_ms

          check(questionnaire, merged)
          store(Confirmation.new(draft_id: draft.id, answers: merged, answers_digest: digest, confirmed_at_ms: now_ms))
        end

        # @api private
        def store(confirmation)
          @by_draft.delete(confirmation.draft_id)
          @by_draft[confirmation.draft_id] = confirmation
          @by_draft.shift while @by_draft.size > @capacity
          confirmation
        end

        # @return [Hash] string keys, oldest first
        def to_h = { 'confirmations' => @by_draft.values.map(&:to_h) }

        private

        # The confirmation already made for +draft+ with the same answers;
        # raises when it was made with others.
        def repeat(draft, digest)
          done = get(draft.id)
          raise ConfirmError.new(:conflict, draft_id: draft.id) if done && done.answers_digest != digest

          done
        end

        def match!(questionnaire, draft, nonce)
          return if nonce == draft.nonce && questionnaire.digest == draft.questionnaire_digest

          raise ConfirmError.new(:mismatch, draft_id: draft.id)
        end

        def check(questionnaire, merged)
          questions = questionnaire.questions
          unknown = (merged.keys - questions.map(&:id)).sort
          raise ConfirmError.new(:unknown, ids: unknown) unless unknown.empty?

          questions.each { |q| check_one(q, merged[q.id]) }
          missing = questionnaire.missing(merged)
          raise ConfirmError.new(:incomplete, missing: missing) unless missing.empty?
        end

        def check_one(question, value)
          problem = value.nil? ? nil : AnswerCheck.problem(question.schema, value)
          raise ConfirmError.new(:invalid, id: question.id, message: problem) if problem
        end
      end
    end
  end
end
