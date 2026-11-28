# frozen_string_literal: true

require_relative 'test_helper'
require 'cosmos/llm/evaluate'

# An evaluate proposal that targets a memory entry, applied to its body.
class TestProposal < Minitest::Test
  M = Cosmos::Llm::Memory
  P = Cosmos::Llm::Evaluate::Proposals

  def test_a_memory_proposal_patches_the_entry_body_once
    entry = M::MemoryEntry.create(:project, 'Deploys', 'Deploy from main.')
    proposal = P::Proposal.new(P::Target.memory(entry.id), P::Patch.append('Deploys need a green CI run first.'),
                               'the run waited on CI twice')
                          .with_source(P::SourceRef.new(kind: :packet, id: 'pk-1'))
    proposal.approve
    patched = entry.with(body: proposal.apply_text(entry.body))
    again = M::MemoryEntry.from_markdown(entry.id, patched.to_markdown)

    assert_equal patched.body, proposal.apply_text(again.body)
    assert_includes patched.body, "Source packet: pk-1\nProposal: #{proposal.id}"
    assert_equal entry.id, proposal.target.name
  end
end
