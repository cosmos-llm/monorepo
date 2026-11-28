# frozen_string_literal: true

module Cosmos
  module Llm
    module Memory
      # See {Extract}.
      module Extract
        # Turns chat turns into memory drafts, and optionally writes them
        # (the Rust +Extractor+).
        #
        # @example
        #   extractor = Cosmos::Llm::Memory::Extract::Extractor.new(client: Cosmos::Llm.new(:anthropic))
        #   store = Cosmos::Llm::Memory::MarkdownStore.in_memory('memory')
        #   turn = Cosmos::Llm::Memory::Extract::ExtractionInput.new(user_message: 'Always indent with tabs.',
        #                                                            conversation_id: 'c1')
        #   attempt = extractor.extract(store, turn)
        #   attempt.proposed.map(&:name) # => ["Tabs"]
        #   store.snapshot.entries       # => [] (proposing writes nothing)
        class Extractor
          # @return [Symbol] +:propose+ or +:write+
          attr_reader :mode
          # @return [Integer]
          attr_reader :cap
          # @return [Array<Symbol>]
          attr_reader :kinds

          # @param predictor [#call, nil] any module that takes {Extract.signature}'s
          #   inputs and returns a prediction with an +entries+ array; defaults
          #   to {Extract.predictor} over +client+
          # @param client [Object, nil] the LLM client for the default predictor
          # @param mode [Symbol] +:propose+, or +:write+, which still only
          #   proposes while the store's config has +write+ off
          # @param cap [Integer] how many drafts one attempt keeps
          # @param kinds [Array<Symbol>] the kinds kept; drafts of any other kind are dropped
          # @param remember [Integer] how many turn keys are remembered
          # @param filter [#call, nil] drops drafts for which it returns false
          # @param on_attempt [#call, nil] called with every {ExtractionAttempt},
          #   as the {ATTEMPT_EVENT} hook
          def initialize(predictor: nil, client: nil, mode: :propose, cap: DEFAULT_CAP, kinds: DEFAULT_KINDS,
                         remember: Tool::IdempotencyKeys::DEFAULT_CAPACITY, filter: nil, on_attempt: nil)
            @predictor = predictor || Extract.predictor(client: client)
            @mode = Extract.symbol(mode, MODES, 'mode')
            @cap = cap
            @kinds = kinds.map { |k| Memory.fetch_kind(k) }.freeze
            @filter = filter
            @observer = on_attempt
            @keys = Tool::IdempotencyKeys.new(remember)
          end

          # Extracts from one turn and returns the attempt record. It never
          # raises: failures are {Failed} outcomes, and none of them records
          # the turn's key.
          #
          # @param store [MemoryStore]
          # @param input [ExtractionInput]
          # @return [ExtractionAttempt]
          def extract(store, input)
            key = input.key
            attempt = { key: key, conversation_id: input.conversation_id, mode: :propose,
                        user_preview: input.user_message[0, PREVIEW_CHARS] || '', usage: nil }
            outcome = run(store, input, key, attempt)
            record = ExtractionAttempt.new(outcome: outcome, **attempt)
            @keys.record(key) if key && record.succeeded?
            @observer&.call(record)
            record
          end

          private

          def run(store, input, key, attempt)
            user = Text.trim(input.user_message)
            return Skipped.new(reason: :empty_message) if user.empty?

            config, snapshot = read_store(store, key)
            return config if config.is_a?(Skipped) || config.is_a?(Failed)

            attempt[:mode] = :write if @mode == :write && config.write
            prediction = @predictor.call(**payload(snapshot, user, input.assistant_reply))
            attempt[:usage] = prediction.usage if prediction.respond_to?(:usage)
            raw = prediction[:entries]
            raw = [] if raw.nil?
            unless raw.is_a?(Array)
              return Failed.new(failure: :parse,
                                message: "entries is not an array: #{raw.to_json}")
            end

            succeed(store, raw, snapshot, attempt[:mode])
          rescue StandardError => e
            Failed.new(failure: Extract.failure_kind(e), message: e.message)
          end

          def read_store(store, key)
            config = store.config
            return Skipped.new(reason: :memory_disabled) unless config.read
            return Skipped.new(reason: :already_extracted) if key && @keys.include?(key)

            [config, store.snapshot]
          rescue Memory::Error => e
            Failed.new(failure: :store, message: e.message)
          end

          def payload(snapshot, user, reply)
            existing = Memory.render_text(snapshot)
            reply &&= Text.trim(reply)
            { existing_memory: existing.empty? ? '(empty)' : existing,
              user_message: Text.cut(user, PAYLOAD_CHARS),
              assistant_reply: reply.nil? || reply.empty? ? '(none)' : Text.cut(reply, PAYLOAD_CHARS) }
          end

          def succeed(store, raw, snapshot, mode)
            proposed, dropped = Extract.select_drafts(raw, snapshot, @kinds, @cap, @filter)
            written = []
            if mode == :write
              message = Extract.write_drafts(store, proposed, snapshot, :llm, written)
              return Failed.new(failure: :store, message: message) if message
            end
            Succeeded.new(proposed: proposed, written: written, dropped: dropped)
          end
        end

        class << self
          # Validation, the candidate filter, de-duplication within the
          # reply, the cap, then de-duplication against the store.
          #
          # @param raw [Array] the model's +entries+
          # @param snapshot [MemorySnapshot]
          # @param kinds [Array<Symbol>]
          # @param cap [Integer]
          # @param filter [#call, nil]
          # @return [Array(Array<MemoryEntryDraft>, DropCounts)]
          def select_drafts(raw, snapshot, kinds, cap, filter = nil)
            counts = { invalid: 0, repeated: 0, over_cap: 0, known: 0 }
            seen = {}
            kept = []
            raw.each do |value|
              draft = MemoryEntryDraft.from_value(value)
              draft = nil if draft && (!kinds.include?(draft.kind) || (filter && !filter.call(draft)))
              next counts[:invalid] += 1 unless draft
              next counts[:repeated] += 1 if seen[draft.dedupe_key]

              seen[draft.dedupe_key] = true
              kept << draft
            end
            if kept.length > cap
              counts[:over_cap] = kept.length - cap
              kept = kept.first(cap)
            end
            known = snapshot.entries.to_h { |e| [dedupe_key(e.kind, e.name), true] }
            before = kept.length
            kept = kept.reject { |d| known[d.dedupe_key] }
            counts[:known] = before - kept.length
            [kept, DropCounts.new(**counts)]
          end

          # Writes +drafts+ as active entries with +source+, each under a
          # fresh id, pushing each id to +written+ as it lands.
          #
          # @return [String, nil] an error message naming the ids already written, or nil
          def write_drafts(store, drafts, snapshot, source, written)
            taken = snapshot.entries.map(&:id)
            drafts.each do |draft|
              entry = draft.to_entry(source).touched(Time.now)
              entry = entry.with_id(unique_id(draft, taken))
              begin
                store.put(entry, active: true)
              rescue StandardError => e
                return e.message if written.empty?

                return "#{e.message} (after writing #{written.join(', ')})"
              end
              taken << entry.id
              written << entry.id
            end
            nil
          end

          # The draft's minted id, with +_2+, +_3+, ... added when another
          # entry already has it (two names that slug the same).
          #
          # @return [String]
          def unique_id(draft, taken)
            base = Memory.mint_id(draft.kind, draft.name)
            return base unless taken.include?(base)

            (2..).lazy.map { |n| "#{base}_#{n}" }.find { |id| !taken.include?(id) }
          end
        end
      end
    end
  end
end
