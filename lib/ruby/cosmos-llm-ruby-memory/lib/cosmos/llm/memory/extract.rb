# frozen_string_literal: true

require 'digest'
require 'json'
require 'cosmos/llm/usage'
require 'cosmos/llm/predict'
require 'cosmos/llm/tool/idempotency_keys'

module Cosmos
  module Llm
    # Extraction from chat turns. See {Cosmos::Llm::Memory::Extract}.
    module Memory
      # Extracting memory from a chat turn with a predict signature (the
      # Rust +extract+ module).
      #
      # The model only proposes. Everything that decides what is kept (the
      # type filter, the cap, de-duplication against the store, and whether
      # anything is written) is plain code after the call, so a model that
      # misbehaves cannot flood the store, and the admission prompt can be
      # tuned on its own.
      #
      # A turn is extracted at most once per conversation. Its key is
      # recorded only after an attempt succeeds, so a failed call (an error,
      # a refusal, a reply cut off at the token limit, a reply that does not
      # parse) can be retried, while a successful one is never repeated.
      module Extract
        # The event name an attempt is published under.
        ATTEMPT_EVENT = 'extraction.attempt'

        # How many drafts one attempt keeps by default.
        DEFAULT_CAP = 6

        # How many characters of the user message and of the reply are sent.
        PAYLOAD_CHARS = 4000

        # How many characters of the user message an attempt record keeps.
        PREVIEW_CHARS = 200

        # The longest draft name kept, in characters. The prompt asks for 60.
        MAX_NAME_CHARS = 80

        # The longest draft description kept, in characters. The prompt asks for 140.
        MAX_DESCRIPTION_CHARS = 200

        # The kinds the extractor keeps unless told otherwise: the ones the
        # admission prompt asks for. The profile and rules have their own
        # writers.
        DEFAULT_KINDS = %i[user feedback project reference].freeze

        # Modes: +:propose+ returns drafts and writes nothing; +:write+
        # writes them as active entries, if the store's config has +write+ on.
        MODES = %i[propose write].freeze

        # Why an attempt did not call the model.
        SKIP_REASONS = %i[memory_disabled empty_message already_extracted no_sources].freeze

        # Why an attempt failed. None of these record the turn's key.
        FAILURE_KINDS = %i[truncated refused model parse store other].freeze

        # The admission test, used as the signature's instructions. The same
        # text as the Rust +INSTRUCTIONS+.
        INSTRUCTIONS = <<~TEXT.chomp
          You extract long-term memory from one turn of a conversation between a user and an assistant. Decide whether anything in this turn is worth remembering in future, unrelated conversations.

          A fact is worth remembering only when ALL of these are true:
          - It is about the user, their preferences, their tools, their ongoing work, or a stable reference (a project board, a channel, a teammate's name).
          - It will plausibly still be true in a week.
          - It would change how an assistant responds in a later, unrelated conversation.

          A fact is NOT worth remembering when ANY of these is true:
          - It is transient state: the current task, the file being edited right now.
          - It is already in the existing memory.
          - It is the user asking a question or describing a one-off bug.
          - It is something the assistant said about itself.
          - It is a code snippet, a tool output, or pasted content.

          Types:
          - user: who they are, their role, expertise, long-term goals.
          - feedback: corrections and preferences about how to work.
          - project: ongoing initiatives, deadlines, the reasons behind decisions.
          - reference: pointers to external systems.

          Most turns contain nothing worth remembering. Then return an empty list.
        TEXT

        # The +entries+ output field's description.
        ENTRIES_DESC = 'The facts worth remembering, each an object ' \
                       '{"type": "user|feedback|project|reference", "name": "short title, at most 60 characters", ' \
                       '"description": "one line, at most 140 characters", "body": "the fact, 1-3 sentences"}. ' \
                       'An empty array when nothing qualifies.'

        class << self
          # The +MemoryExtraction+ signature: +existing_memory, user_message,
          # assistant_reply -> entries+, with {INSTRUCTIONS} as its
          # instructions.
          #
          # @return [Class] a +Cosmos::Llm::Signature+ subclass
          def signature
            @signature ||= Cosmos::Llm::Signature.build do
              instructions INSTRUCTIONS
              input :existing_memory, desc: 'What is already remembered, as markdown, or (empty).'
              input :user_message, desc: "The user's message in this turn."
              input :assistant_reply, desc: "The assistant's reply in this turn, or (none)."
              output :entries, Array, desc: ENTRIES_DESC
            end
          end

          # A predictor for {signature} with the JSON adapter. Change its
          # instructions with +with_instructions+ and pass it to {Extractor}
          # to tune the admission test.
          #
          # @param client [Object, nil] the LLM client; defaults to predict's configured one
          # @param params [Hash] extra request parameters, such as +max_tokens:+
          # @return [Cosmos::Llm::Predict::Predict]
          def predictor(client: nil, **params)
            Cosmos::Llm::Predict::Predict.new(signature, client: client,
                                                         adapter: Cosmos::Llm::Predict::Adapters::JsonAdapter.new,
                                                         **params)
          end

          # What two drafts, or a draft and an entry, must share to be the
          # same fact: the type and the lowercased, trimmed name.
          #
          # @return [String]
          def dedupe_key(kind, name) = "#{kind}::#{Text.trim(name).downcase}"

          # The failure an error is.
          #
          # @param error [Exception]
          # @return [Symbol] one of {FAILURE_KINDS}
          def failure_kind(error)
            case error
            when Cosmos::Llm::Predict::TruncatedError then :truncated
            when Cosmos::Llm::Predict::RefusedError then :refused
            when Cosmos::Llm::Predict::ParseError then :parse
            when Cosmos::Llm::Predict::ConfigurationError, Cosmos::Llm::Predict::UnknownFieldError then :other
            when Cosmos::Llm::Predict::Error then :model
            else model_error?(error) ? :model : :other
            end
          end

          # How well extracted drafts match a devset label, from 0 to 1.
          #
          # Names are free text, so this compares types: the count of types
          # the two lists share (as multisets) over the longer list's length.
          # Two empty lists score 1, so a junk turn that yields nothing is a
          # full score, and any draft for a junk turn scores 0.
          #
          # @param predicted [Array<MemoryEntryDraft>]
          # @param expected [Array<MemoryEntryDraft>]
          # @return [Float]
          def admission_score(predicted, expected)
            longest = [predicted.length, expected.length].max
            return 1.0 if longest.zero?

            left = expected.map(&:kind)
            shared = predicted.count do |d|
              at = left.index(d.kind)
              at && left.delete_at(at)
            end
            shared.to_f / longest
          end

          # The bundled devset: rows with +existing_memory+, +user_message+
          # and +assistant_reply+ inputs and an +entries+ label, mixing turns
          # worth remembering with junk turns that should yield nothing. Read
          # from the Rust crate's +data/extraction_devset.jsonl+ (or the
          # packaged gem's copy).
          #
          # @return [Array<Hash>]
          def devset
            File.readlines(DataFiles.path('extraction_devset.jsonl'), chomp: true, encoding: Encoding::UTF_8)
                .reject { |line| Text.trim(line).empty? }.map { |line| JSON.parse(line) }
          end

          private

          def model_error?(error)
            defined?(Cosmos::Llm::Error) && error.is_a?(Cosmos::Llm::Error)
          end
        end

        # A proposed entry, in the shape the model returns (the Rust
        # +MemoryEntryDraft+).
        #
        # Serde shape: +{"type": "feedback", "name": "...", "description": "...", "body": "..."}+,
        # with an empty description left out.
        MemoryEntryDraft = Data.define(:kind, :name, :description, :body) do
          def initialize(kind:, name:, body:, description: '')
            super(kind: Memory.fetch_kind(kind), name: name.to_s.freeze, description: description.to_s.freeze,
                  body: body.to_s.freeze)
          end

          # The draft from one element of the model's +entries+, trimmed and
          # cut to length, or nil when it is not an object, its type is
          # unknown, or its name or body is empty.
          #
          # @param value [Object]
          # @return [MemoryEntryDraft, nil]
          def self.from_value(value)
            return nil unless value.is_a?(Hash)

            text = lambda do |key|
              v = value.key?(key) ? value[key] : value[key.to_sym]
              v.is_a?(String) ? Text.trim(v) : nil
            end
            kind = Memory.kind(text.call('type') || '')
            name = text.call('name')
            body = text.call('body')
            return nil if kind.nil? || name.nil? || name.empty? || body.nil? || body.empty?

            new(kind: kind, name: Text.cut(name, MAX_NAME_CHARS),
                description: Text.cut(text.call('description') || '', MAX_DESCRIPTION_CHARS), body: body)
          end

          # @return [String] see {Extract.dedupe_key}
          def dedupe_key = Extract.dedupe_key(kind, name)

          # The entry this draft becomes, with a minted id and +source+.
          #
          # @param source [Symbol]
          # @return [MemoryEntry]
          def to_entry(source = :llm)
            MemoryEntry.create(kind, name, body, description: description, source: source)
          end

          # @return [Hash] the Rust serde shape
          def to_h
            hash = { 'type' => kind.to_s, 'name' => name }
            hash['description'] = description unless description.empty?
            hash['body'] = body
            hash
          end

          # @return [String]
          def to_json(*args) = to_h.to_json(*args)

          # @param hash [Hash]
          # @return [MemoryEntryDraft]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_s)
            new(kind: h.fetch('type'), name: h.fetch('name'), description: h['description'] || '',
                body: h.fetch('body'))
          end
        end

        # One chat turn to extract from (the Rust +ExtractionInput+).
        #
        # +conversation_id+ scopes the idempotency key. Without one there is
        # no key and every call runs: an empty key would collapse identical
        # turns from unrelated conversations into one.
        ExtractionInput = Data.define(:conversation_id, :user_message, :assistant_reply) do
          def initialize(user_message:, conversation_id: nil, assistant_reply: nil)
            super(conversation_id: conversation_id&.to_s&.freeze, user_message: user_message.to_s.freeze,
                  assistant_reply: assistant_reply&.to_s&.freeze)
          end

          # @return [ExtractionInput] a copy in this conversation
          def in_conversation(id) = with(conversation_id: id.to_s)

          # @return [ExtractionInput] a copy with this reply
          def with_reply(reply) = with(assistant_reply: reply.to_s)

          # The idempotency key: SHA-256, in hex, of the compact JSON array
          # +[conversation_id, user_message, assistant_reply]+ (the reply
          # +""+ when absent), or nil without a conversation id. The same
          # recipe as the Rust crate and open-design's turn signature, so the
          # keys match across all three.
          #
          # @return [String, nil]
          def key
            return nil if conversation_id.nil? || conversation_id.empty?

            Digest::SHA256.hexdigest(JSON.generate([conversation_id, user_message, assistant_reply || '']))
          end

          # @return [Hash] the Rust serde shape
          def to_h
            hash = {}
            hash['conversation_id'] = conversation_id if conversation_id
            hash['user_message'] = user_message
            hash['assistant_reply'] = assistant_reply if assistant_reply
            hash
          end

          # @return [String]
          def to_json(*args) = to_h.to_json(*args)

          # @param hash [Hash]
          # @return [ExtractionInput]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_s)
            new(conversation_id: h['conversation_id'], user_message: h.fetch('user_message'),
                assistant_reply: h['assistant_reply'])
          end
        end

        # Drafts the post-processing dropped, by reason (the Rust
        # +DropCounts+).
        #
        # - +invalid+: not an object, an unknown or disallowed type, an empty
        #   name or body, or refused by the candidate filter.
        # - +repeated+: the same type and name as an earlier draft in the reply.
        # - +over_cap+: past the cap.
        # - +known+: already in the store, active or not.
        DropCounts = Data.define(:invalid, :repeated, :over_cap, :known) do
          def initialize(invalid: 0, repeated: 0, over_cap: 0, known: 0)
            super
          end

          # @return [Hash] the Rust serde shape
          def to_h = { 'invalid' => invalid, 'repeated' => repeated, 'over_cap' => over_cap, 'known' => known }

          # @param hash [Hash]
          # @return [DropCounts]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_s)
            new(invalid: h.fetch('invalid', 0), repeated: h.fetch('repeated', 0), over_cap: h.fetch('over_cap', 0),
                known: h.fetch('known', 0))
          end
        end

        # The model was not called. +reason+ is one of {SKIP_REASONS}.
        Skipped = Data.define(:reason) do
          def initialize(reason:)
            super(reason: Extract.symbol(reason, SKIP_REASONS, 'skip reason'))
          end

          # @return [Hash]
          def to_h = { 'status' => 'skipped', 'reason' => reason.to_s }
        end

        # The model answered and its drafts were processed; the turn's key
        # is recorded. +proposed+ holds the drafts kept, in reply order;
        # +written+ the ids written in write mode.
        Succeeded = Data.define(:proposed, :written, :dropped) do
          def initialize(proposed: [], written: [], dropped: DropCounts.new)
            super(proposed: proposed.freeze, written: written.map(&:to_s).freeze, dropped: dropped)
          end

          # @return [Hash]
          def to_h
            hash = { 'status' => 'succeeded', 'proposed' => proposed.map(&:to_h) }
            hash['written'] = written.dup unless written.empty?
            hash['dropped'] = dropped.to_h
            hash
          end
        end

        # Something failed; the turn's key is not recorded, so it can be
        # retried. +failure+ is one of {FAILURE_KINDS}.
        Failed = Data.define(:failure, :message) do
          def initialize(failure:, message:)
            super(failure: Extract.symbol(failure, FAILURE_KINDS, 'failure kind'), message: message.to_s)
          end

          # @return [Hash]
          def to_h = { 'status' => 'failed', 'failure' => failure.to_s, 'message' => message }
        end

        # The record of one extraction attempt (the Rust
        # +ExtractionAttempt+), passed to the extractor's +on_attempt+ hook
        # as {ATTEMPT_EVENT}.
        #
        # +outcome+ is a {Skipped}, {Succeeded} or {Failed}; in the serde
        # shape its fields are flattened in, tagged by +status+. +usage+ is
        # what the model call cost, as a +Cosmos::Llm::Usage+, written in
        # predict's shape (+prompt_tokens+, +completion_tokens+, +cost+).
        #
        # It carries a preview of the user message. Pass it through a
        # redactor before it leaves the process.
        ExtractionAttempt = Data.define(:v, :key, :conversation_id, :mode, :user_preview, :usage, :outcome) do
          def initialize(outcome:, v: 1, key: nil, conversation_id: nil, mode: :propose, user_preview: '', usage: nil) # rubocop:disable Naming/MethodParameterName
            super(v: v, key: key, conversation_id: conversation_id, mode: Extract.symbol(mode, MODES, 'mode'),
                  user_preview: user_preview.to_s, usage: usage, outcome: outcome)
          end

          # @return [Boolean]
          def succeeded? = outcome.is_a?(Succeeded)

          # @return [Array<MemoryEntryDraft>] the drafts kept, or none
          def proposed = succeeded? ? outcome.proposed : []

          # @return [Array<String>] the ids written, or none
          def written = succeeded? ? outcome.written : []

          # @return [Symbol] +:skipped+, +:succeeded+ or +:failed+
          def status = outcome.to_h['status'].to_sym

          # @return [Hash] the Rust serde shape
          def to_h
            hash = { 'v' => v }
            hash['key'] = key if key
            hash['conversation_id'] = conversation_id if conversation_id
            hash['mode'] = mode.to_s
            hash['user_preview'] = user_preview
            hash['usage'] = Extract.usage_h(usage) if usage
            hash.merge(outcome.to_h)
          end

          # @return [String]
          def to_json(*args) = to_h.to_json(*args)

          # @param hash [Hash]
          # @return [ExtractionAttempt]
          # @raise [ArgumentError] for an unknown +status+
          def self.from_h(hash)
            h = hash.transform_keys(&:to_s)
            new(v: h.fetch('v', 1), key: h['key'], conversation_id: h['conversation_id'], mode: h.fetch('mode'),
                user_preview: h.fetch('user_preview', ''), usage: h['usage'] && Extract.usage_from_h(h['usage']),
                outcome: Extract.outcome_from_h(h))
          end
        end

        class << self
          # @api private
          def symbol(value, allowed, what)
            sym = value.to_s.to_sym
            raise ArgumentError, "unknown #{what} #{value.inspect}" unless allowed.include?(sym)

            sym
          end

          # @api private
          def usage_h(usage)
            hash = { 'prompt_tokens' => usage.prompt_tokens.to_i, 'completion_tokens' => usage.completion_tokens.to_i }
            hash['cost'] = usage.cost if usage.cost
            hash
          end

          # @api private
          def usage_from_h(hash)
            h = hash.transform_keys(&:to_s)
            Cosmos::Llm::Usage.new(prompt_tokens: h.fetch('prompt_tokens', 0),
                                   completion_tokens: h.fetch('completion_tokens', 0), cost: h['cost'])
          end

          # @api private
          def outcome_from_h(hash)
            case hash['status']
            when 'skipped' then Skipped.new(reason: hash.fetch('reason'))
            when 'succeeded'
              Succeeded.new(proposed: hash.fetch('proposed', []).map { |d| MemoryEntryDraft.from_h(d) },
                            written: hash.fetch('written', []),
                            dropped: DropCounts.from_h(hash.fetch('dropped', {})))
            when 'failed' then Failed.new(failure: hash.fetch('failure'), message: hash.fetch('message'))
            else raise ArgumentError, "unknown attempt status #{hash['status'].inspect}"
            end
          end
        end
      end
    end
  end
end

require_relative 'extractor'
