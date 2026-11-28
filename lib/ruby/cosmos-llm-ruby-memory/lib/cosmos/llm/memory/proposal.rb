# frozen_string_literal: true

require 'cosmos/llm/evaluate'

module Cosmos
  module Llm
    # Memory entries as evaluate proposals. See {Memory.entry_proposal}.
    module Memory
      # Why a proposal could not be written to memory (the Rust
      # +ApplyError+). A proposal that was rejected or not approved raises
      # +Cosmos::Llm::Evaluate::ProposalError+ instead, and a store failure
      # raises the store's {Error}.
      class ApplyError < Error
        # @return [String] the proposal's id
        attr_reader :proposal_id

        # @param message [String]
        # @param proposal_id [String]
        def initialize(message, proposal_id:)
          @proposal_id = proposal_id
          super(message)
        end
      end

      # The proposal targets something other than a memory entry.
      class WrongTargetError < ApplyError; end

      # The patched text is not a valid entry file.
      class UnreadableProposalError < ApplyError; end

      # What {Memory.apply_proposal} did: the entry as it now stands, and
      # whether anything was written (false when the entry already carried
      # the proposal's +Proposal:+ line).
      Applied = Data.define(:entry, :written) do
        # @return [Boolean]
        def written? = written
      end

      class << self
        # A pending proposal to write +entry+ (the Rust +entry_proposal+):
        # target +memory+ with the entry's id, and a +replace+ patch holding
        # the entry's +<id>.md+ text.
        #
        # Some writers should not write memory directly. A rule distilled
        # from feedback ends up in the self-check rubric at the tail of every
        # prompt, so a bad one costs every later reply. Such writers hand out
        # proposals; a +ReviewPolicy+ (a person, a trusted source, an eval
        # delta) decides, and {apply_proposal} writes the approved ones.
        #
        # The text has no +updated_at+ unless the entry has one, so the
        # content-derived proposal id is the same each time the same entry
        # is proposed.
        #
        # @param entry [MemoryEntry]
        # @param rationale [String]
        # @return [Cosmos::Llm::Evaluate::Proposals::Proposal]
        def entry_proposal(entry, rationale)
          proposals = Cosmos::Llm::Evaluate::Proposals
          proposals::Proposal.new(proposals::Target.memory(entry.id), proposals::Patch.replace(entry.to_markdown),
                                  rationale)
        end

        # Writes an approved memory proposal to +store+ as an active entry,
        # and marks the proposal applied (the Rust +apply_proposal+).
        #
        # The patch applies to the entry's current +<id>.md+ text (empty when
        # there is none) through +Proposal#apply_text+, which adds the
        # provenance lines (+Source feedback: ...+, +Proposal: ...+) under
        # the body. Applying the same proposal again writes nothing, and in
        # particular does not turn back on an entry someone has since
        # unlinked from the index.
        #
        # @param store [MemoryStore]
        # @param proposal [Cosmos::Llm::Evaluate::Proposals::Proposal]
        # @return [Applied]
        # @raise [WrongTargetError] when it does not target memory
        # @raise [UnreadableProposalError] when the patched text is not a valid entry
        # @raise [Cosmos::Llm::Evaluate::ProposalError] when it is rejected or not approved
        # @raise [Error] when the store fails
        def apply_proposal(store, proposal)
          unless proposal.target.type == :memory
            raise WrongTargetError.new("proposal #{proposal.id} does not target a memory entry",
                                       proposal_id: proposal.id)
          end

          id = proposal.target.name
          existing = store.get(id)
          current = existing ? existing.to_markdown : ''
          text = proposal.apply_text(current)
          return Applied.new(entry: existing, written: false) if existing && text == current

          entry = read_proposed(id, text, proposal).touched(Time.now)
          store.put(entry, active: true)
          Applied.new(entry: entry, written: true)
        end

        private

        def read_proposed(id, text, proposal)
          raise InvalidIdError, id unless valid_id?(id)

          MemoryEntry.from_markdown(id, text)
        rescue InvalidEntryError, InvalidIdError => e
          raise UnreadableProposalError.new("proposal #{proposal.id}: #{e.message}", proposal_id: proposal.id)
        end
      end
    end
  end
end
