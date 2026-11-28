# frozen_string_literal: true

require_relative 'test_helper'
require 'json'
require 'cosmos/llm'
require 'cosmos/llm/test_helper'
require 'cosmos/llm/evaluate'

# Critique against scripted replies: an author, a weighted judge panel, and
# revisions until the panel ships.
class TestCritique < Minitest::Test
  include Cosmos::Llm::TestHelper

  P = Cosmos::Llm::Predict
  E = Cosmos::Llm::Evaluate
  JsonAdapter = P::Adapters::JsonAdapter

  # A judge that answers from a list and records what it was asked.
  class ListJudge < P::Module
    attr_reader :seen

    def initialize(*replies)
      super()
      @replies = replies
      @seen = []
    end

    def forward(candidate:, role:, round:)
      @seen << [candidate, role, round]
      reply = @replies.shift
      raise reply if reply.is_a?(Exception)

      reply.is_a?(Hash) ? P::Prediction.new(**reply) : reply
    end
  end

  def draft(text)
    reply(JSON.generate('copy' => text), usage: usage(prompt_tokens: 100))
  end

  def verdict(score, must_fix = [], notes = '')
    reply(JSON.generate('score' => score, 'must_fix' => must_fix, 'notes' => notes), usage: usage(prompt_tokens: 100))
  end

  def client
    Cosmos::Llm.new(:scripted)
  end

  def panel(**options)
    E::Panel.new(judges: [E::JudgeSpec.new(role: 'critic', weight: 0.6, rubric: 'Is it clear and specific?'),
                          E::JudgeSpec.new(role: 'copy', weight: 0.4, dimensions: %w[tone length])], **options)
  end

  def author
    P::Predict.new(P.repair_inputs('brief -> copy'), client: client, adapter: JsonAdapter.new)
  end

  def judge
    P::Predict.new(P::Critique.judge_signature, client: client, adapter: JsonAdapter.new)
  end

  # Judges run one at a time so the scripted replies line up with them.
  def critique(panel = self.panel, **judges)
    judges = { critic: judge, copy: judge } if judges.empty?
    P::Critique.new(author, panel: panel, field: :copy, judges: judges, threads: 1)
  end

  def prompt(script, index)
    script.requests[index].messages.map { |m| m.respond_to?(:text) ? m.text : m[:content].to_s }.join("\n")
  end

  def test_revises_on_a_blocker_then_ships
    script = stub_replies(draft('Builds, faster.'),
                          verdict(8.5, ['Say how much faster.'], 'Vague.'), verdict(8.5, [], 'Fine.'),
                          draft('Builds in four minutes.'),
                          verdict(9.0, [], 'Specific now.'), verdict(8.0))

    result = critique.run(brief: 'launch page for a build tool')
    report = result.report

    assert_equal 'converged', report.status.type
    assert_equal 2, report.chosen
    assert_in_delta 8.5, report.rounds[0].composite
    assert_equal 'revise', report.rounds[0].decision, '8.5 with a must-fix revises'
    assert_in_delta 8.6, report.rounds[1].composite
    assert_equal 2, result.drafts.length

    judged = prompt(script, 1)
    assert_includes judged, 'Builds, faster.'
    assert_includes judged, 'Is it clear and specific?'
    assert_includes prompt(script, 2), 'tone'
    revision = prompt(script, 3)
    assert_includes revision, '- [critic] Say how much faster.'
    assert_includes revision, 'Builds, faster.'

    prediction = result.prediction
    assert_equal 'Builds in four minutes.', prediction.copy
    assert_equal 'converged', prediction.critique.status.type
    assert_equal 600, prediction.usage.prompt_tokens, 'six calls'
    assert_in_delta 0.86, E::Metrics.critique_composite.call(nil, prediction)
  end

  def test_a_truncated_or_refused_judge_is_not_a_verdict
    stub_replies(draft('Builds in four minutes.'), reply('{"score": 2', finish_reason: 'length'), verdict(9.0))
    report = critique.run(brief: 'b').report

    assert_equal 'converged', report.status.type
    assert_in_delta 9.0, report.rounds[0].composite, 0.001, 'the copy judge alone scores'
    assert_equal ['copy'], report.rounds[0].judgments.map(&:role)
    warning = report.rounds[0].warnings.first
    assert_equal 'judge_failed', warning.type
    assert_equal 'critic', warning[:role]
    assert_includes warning[:reason], 'cut off'

    stub_replies(draft('Builds.'), reply('', finish_reason: 'content_filter'), reply('', finish_reason: 'refusal'),
                 draft('Builds.'), reply('', finish_reason: 'content_filter'), reply('', finish_reason: 'refusal'),
                 draft('Builds.'), reply('', finish_reason: 'content_filter'), reply('', finish_reason: 'refusal'))
    report = critique.run(brief: 'b').report
    assert(report.rounds.all? { |r| r.composite.nil? }, 'refusals never score')
    assert_equal({ 'type' => 'fallback', 'kind' => 'ship_best' }, report.status.to_h)
  end

  def test_a_skipped_llm_judge_is_not_a_verdict_and_a_seated_judge_grades
    stub_replies(draft('Builds in four minutes.'),
                 reply(JSON.generate('verdicts' => [{ 'criterion' => 'specific', 'verdict' => 'passed' }])),
                 reply('{"verdicts": [', finish_reason: 'length'))
    critic = E::Judge.new(criteria: { specific: 'Gives a concrete number' }, client: client, scale: 10.0)
    copy = E::Judge.new(criteria: { tone: 'Plain words' }, client: client, scale: 10.0)

    report = critique(critic: critic, copy: copy).run(brief: 'b').report

    assert_equal ['critic'], report.rounds[0].judgments.map(&:role)
    assert_in_delta 10.0, report.rounds[0].composite
    assert_equal 'judge_failed', report.rounds[0].warnings.first.type
    assert_includes report.rounds[0].warnings.first[:reason], 'truncated'
  end

  def test_no_convergence_falls_back_or_fails
    replies = Array.new(3) { [draft('Draft.'), verdict(7.0), verdict(7.0)] }.flatten
    stub_replies(*replies)
    result = critique.run(brief: 'b')
    assert_equal({ 'type' => 'fallback', 'kind' => 'ship_best' }, result.report.status.to_h)
    assert_equal 3, result.report.chosen, 'ties go to the later round'
    assert_equal %w[revise revise stop], result.report.rounds.map(&:decision)

    stub_replies(*replies)
    error = assert_raises(P::NotConvergedError) { critique(panel(fallback: 'fail')).call(brief: 'b') }
    assert_equal 3, error.rounds
    assert_in_delta 7.0, error.best
  end

  def test_an_author_failure_after_round_one_stops_with_what_is_in_hand
    stub_replies(draft('Draft.'), verdict(6.0, ['More detail.']), verdict(6.0),
                 reply('{"copy": "cut', finish_reason: 'length'))
    result = critique.run(brief: 'b')

    assert_includes result.report.stopped, 'the author failed in round 2'
    assert_equal 1, result.report.chosen
    assert_equal 'Draft.', result.prediction.copy

    stub_replies(reply('{"copy": "cut', finish_reason: 'length'))
    assert_raises(P::TruncatedError) { critique.run(brief: 'b') }
  end

  def test_judges_run_concurrently_and_custom_judges_get_only_what_they_take
    critic = ListJudge.new({ score: 9, must_fix: [], notes: 'ok' })
    copy = ListJudge.new(RuntimeError.new('boom'))
    writer = Class.new(P::Module) { define_method(:forward) { |brief:| P::Prediction.new(copy: "About #{brief}.") } }

    result = P::Critique.new(writer.new, panel: panel, field: :copy, judges: { critic: critic, copy: copy }).run(
      brief: 'tools'
    )

    assert_equal [['About tools.', 'critic', 1]], critic.seen
    assert_equal 'converged', result.report.status.type
    assert_equal E::PanelWarning.judge_failed('copy', 'boom'), result.report.rounds[0].warnings.first
  end

  def test_seating_is_checked
    assert_raises(P::ConfigurationError) { critique(critic: judge, intern: judge) }
    assert_raises(P::ConfigurationError) { P::Critique.new(author, panel: E::Panel.new(judges: []), field: :copy) }
    seated = critique(critic: judge)
    assert_raises(P::ConfigurationError) { seated.judge(:critic, judge) }

    unweighted = E::Panel.new(judges: [E::JudgeSpec.new(role: 'author', weight: 0),
                                       E::JudgeSpec.new(role: 'critic', weight: 1)])
    lonely = P::Critique.new(author, panel: unweighted, field: :copy, judges: { author: judge })
    assert_raises(P::ConfigurationError) { lonely.run(brief: 'b') }
  end
end
