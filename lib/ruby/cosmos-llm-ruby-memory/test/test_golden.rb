# frozen_string_literal: true

require_relative 'test_helper'

# The Rust crate's JSON golden files load into the same values the Rust
# fixtures build, and serialize back to the same JSON.
class TestGolden < Minitest::Test
  Memory = Cosmos::Llm::Memory

  def check(rel, klass, value)
    json = RustCrate.json("tests/golden/#{rel}.json")
    loaded = json.is_a?(Array) ? json.map { |h| klass.from_h(h) } : klass.from_h(json)
    assert_equal value, loaded, "#{rel}: golden differs from the fixture"
    back = loaded.is_a?(Array) ? loaded.map(&:to_h) : loaded.to_h
    assert_equal json, back, "#{rel}: json round trip"
    assert_equal json, JSON.parse(JSON.generate(back)), "#{rel}: to_json"
  end

  def entries
    tabs = Memory::MemoryEntry.create(:feedback, 'Tabs, not spaces', 'Indent with tabs.')
                              .with_description('indentation preference').with_source(:llm)
                              .touched(Time.at(1_795_789_845, 123, :millisecond))
    claude = Memory::MemoryEntry.from_markdown(
      'staging-dashboard', RustCrate.read("#{RustCrate::CLAUDE_CODE}/staging-dashboard.md")
    )
    [tabs, claude]
  end

  def test_memory_entry
    check('memory_entry', Memory::MemoryEntry, entries)
  end

  def test_memory_index
    check('memory_index', Memory::MemoryIndex, Memory::MemoryIndex.new(active: %w[feedback_tabs_not_spaces
                                                                                  staging-dashboard]))
  end

  def test_memory_config
    check('memory_config', Memory::MemoryConfig, Memory::MemoryConfig.new)
  end

  def test_render_options
    check('render_options', Memory::RenderOptions, Memory::RenderOptions.new(order: %i[profile feedback rule]))
  end

  def test_memory_snapshot
    snap = Memory::MemorySnapshot.new(entries: entries, index: Memory::MemoryIndex.new(active: ['staging-dashboard']),
                                      warnings: ["weird.md: skipped, unknown type 'mood'"])
    check('memory_snapshot', Memory::MemorySnapshot, snap)
  end

  Extract = Memory::Extract

  def drafts
    [Extract::MemoryEntryDraft.new(kind: :feedback, name: 'Short replies', description: 'Keep replies brief',
                                   body: 'The user wants short replies.'),
     Extract::MemoryEntryDraft.new(kind: :reference, name: 'PAY board',
                                   body: 'Bugs are tracked on the Linear board PAY.')]
  end

  def test_memory_entry_draft
    check('memory_entry_draft', Extract::MemoryEntryDraft, drafts)
  end

  def test_extraction_input
    input = Extract::ExtractionInput.new(user_message: 'I lead the payments team.').in_conversation('conv-1')
                                    .with_reply('Noted.')
    check('extraction_input', Extract::ExtractionInput, input)
    assert_equal 64, input.key.length
    refute_equal input.key, input.in_conversation('conv-2').key
  end

  def test_extraction_attempt
    attempts = [
      Extract::ExtractionAttempt.new(key: 'ab12', conversation_id: 'conv-1', user_preview: 'thanks!',
                                     outcome: Extract::Skipped.new(reason: :already_extracted)),
      Extract::ExtractionAttempt.new(
        key: 'cd34', conversation_id: 'conv-1', mode: :write, user_preview: 'Please keep replies short.',
        usage: Cosmos::Llm::Usage.new(prompt_tokens: 420, completion_tokens: 38),
        outcome: Extract::Succeeded.new(proposed: drafts, written: %w[feedback_short_replies reference_pay_board],
                                        dropped: Extract::DropCounts.new(invalid: 1, known: 2))
      ),
      Extract::ExtractionAttempt.new(
        user_preview: 'Why does this fail?',
        outcome: Extract::Failed.new(failure: :truncated,
                                     message: Cosmos::Llm::Predict::TruncatedError.new(max_tokens: 256).message)
      )
    ]
    check('extraction_attempt', Extract::ExtractionAttempt, attempts)
    assert_equal %i[skipped succeeded failed], attempts.map(&:status)
    assert_raises(ArgumentError) { Extract::ExtractionAttempt.from_h('v' => 1, 'mode' => 'propose', 'status' => 'odd') }
  end
end

# The connector and distillation IRs against the Rust goldens.
class TestGoldenConnector < Minitest::Test
  Memory = Cosmos::Llm::Memory
  C = Memory::Connector
  D = Memory::Distill
  Extract = Memory::Extract

  def round_trip(rel, klass, value)
    json = RustCrate.json("tests/golden/#{rel}.json")
    back = value.is_a?(Array) ? value.map(&:to_h) : value.to_h
    assert_equal json, back, "#{rel}: the fixture serializes to the golden"
    assert_equal json, JSON.parse(JSON.generate(value)), "#{rel}: to_json"
    loaded = json.is_a?(Array) ? json.map { |h| klass.from_h(h) } : klass.from_h(json)
    assert_equal value, loaded, "#{rel}: the golden loads to the fixture"
  end

  def tools
    list = { 'query' => { 'type' => 'string' }, 'limit' => { 'type' => 'integer' } }
    [C::ConnectorTool.new(server: 'linear', name: 'list_issues', description: 'Recent issues assigned to me',
                          input_schema: { 'type' => 'object', 'properties' => list }, read_only: true),
     C::ConnectorTool.new(server: 'linear', name: 'get_issue', read_only: true,
                          input_schema: { 'type' => 'object', 'properties' => { 'issue_id' => { 'type' => 'string' } },
                                          'required' => ['issue_id'] }),
     C::ConnectorTool.new(server: 'linear', name: 'create_issue', read_only: false),
     C::ConnectorTool.new(server: 'slack', name: 'list_channels', read_only: true),
     C::ConnectorTool.new(server: 'slack', name: 'post_message')]
  end

  def hints
    C::ArgHints.new.query('payments').query('ledger').with_limit(20).with_since('2026-11-01')
               .value('workspace_id', 'W1')
  end

  def the_plan = C.plan(tools, C::ExploreBudget.new, hints, %w[list recent])

  def test_connector_tool = round_trip('connector_tool', C::ConnectorTool, tools)
  def test_arg_hints = round_trip('arg_hints', C::ArgHints, hints)
  def test_explore_budget = round_trip('explore_budget', C::ExploreBudget, C::ExploreBudget.new)

  def test_synthesized
    both = tools.first(2).map { |t| C::ToolArgSynth.from_schema(t.input_schema, hints) }
    round_trip('synthesized', C::Synthesized, both)
  end

  def test_explore_plan = round_trip('explore_plan', C::ExplorePlan, the_plan)

  def test_explore_report
    report = C::ExploreReport.new(
      budget: C::ExploreBudget.new(chars_total: 80),
      sources: [C::ExploreSource.new(server: 'linear', tool: 'list_issues',
                                     args: { 'query' => 'payments', 'limit' => 20 },
                                     text: "PAY-1 Ledger migration\nPAY-2 Refund flow"),
                C::ExploreSource.new(server: 'slack', tool: 'list_channels', args: {},
                                     text: '#payments-eng #ledger-oncall', truncated: true)],
      chars_used: 68, skipped: the_plan.skipped,
      unreached: [C::Unreached.new(server: 'linear', tool: 'list_issues', reason: :char_budget),
                  C::Unreached.new(server: 'drive', reason: :server_budget)],
      failed: [C::FailedCall.new(server: 'notion', message: 'tools/list: connection refused')], empty: 1
    )
    round_trip('explore_report', C::ExploreReport, report)
  end

  def notes
    [D::FeedbackNote.new(id: 'n1', text: 'The hero still says lorem ipsum.', verdict: :negative),
     D::FeedbackNote.new(id: 'n2', text: 'Make THIS button green.')]
  end

  def drafts
    [D::RuleDraft.new(assertion: 'No placeholder text ships',
                      check: 'No lorem ipsum or TODO copy anywhere in the output.',
                      verified_by: 'lint', source: :llm, notes: ['n1']),
     D::RuleDraft.new(assertion: 'Charts need axis labels.',
                      check: 'Verify future artifacts satisfy: Charts need axis labels.',
                      verified_by: 'self-check scorecard', source: :heuristic, notes: ['n3'])]
  end

  def test_feedback_note = round_trip('feedback_note', D::FeedbackNote, notes)
  def test_rule_draft = round_trip('rule_draft', D::RuleDraft, drafts)

  def test_distillation
    truncated = Cosmos::Llm::Predict::TruncatedError.new(max_tokens: 256).message
    ds = [
      D::Distillation.new(drafts: drafts, model: D::ModelPass.succeeded(1, 0),
                          usage: Cosmos::Llm::Usage.new(prompt_tokens: 310, completion_tokens: 64), one_off: ['n2']),
      D::Distillation.new(drafts: drafts.drop(1), model: D::ModelPass.failed(:truncated, truncated),
                          notes_dropped: ['n25'], known: 1)
    ]
    round_trip('distillation', D::Distillation, ds)
  end

  def test_connector_attempt
    draft = Extract::MemoryEntryDraft.new(kind: :reference, name: 'PAY board',
                                          body: 'Payments issues live on the Linear board PAY.')
    attempts = [
      C::ConnectorAttempt.new(outcome: Extract::Skipped.new(reason: :no_sources)),
      C::ConnectorAttempt.new(mode: :write, sources: 2,
                              outcome: Extract::Succeeded.new(proposed: [draft], written: ['reference_pay_board'],
                                                              dropped: Extract::DropCounts.new(known: 1)))
    ]
    round_trip('connector_attempt', C::ConnectorAttempt, attempts)
  end
end
