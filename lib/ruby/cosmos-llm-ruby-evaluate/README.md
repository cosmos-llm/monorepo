# cosmos-llm-evaluate

Scores [cosmos-llm-predict](../cosmos-llm-ruby-predict) modules against labeled
devsets.

An evaluation answers one question: over these examples, how often does this
program get it right? That number is what makes a change to a prompt or a model
an experiment rather than a guess.

## Installation

```ruby
gem 'cosmos-llm-evaluate'
```

## Usage

```ruby
require 'cosmos/llm/evaluate'

Example = Cosmos::Llm::Predict::Example
Metrics = Cosmos::Llm::Evaluate::Metrics

devset = [
  Example.new(country: 'France', capital: 'Paris').with_inputs(:country),
  Example.new(country: 'Japan',  capital: 'Tokyo').with_inputs(:country)
]

result = Cosmos::Llm::Evaluate.run(
  predictor, devset,
  metric: Metrics.exact_match(:capital),
  threads: 8
)

result.score    # => 0.5
result.summary  # => "50.0% (1/2 passed)"
```

`with_inputs` marks which fields the module receives; everything else is the
label the metric compares against.

## The result

The aggregate rarely tells you what to fix, so every per-example row is kept:

```ruby
result.failures.each do |row|
  puts "#{row.example[:country]}: got #{row.prediction[:capital]}"
end

result.errors     # rows where the module raised
result.passes(threshold: 0.8)
result.to_h       # => { score:, size:, passed:, failed:, errored: }
```

## Metrics

A metric takes `(example, prediction)` and returns a number. Anything responding
to `call` works; these are a convenience.

| Metric | Scores |
|---|---|
| `exact_match(field)` | 1.0 on an exact match after normalization |
| `f1(field)` | token-level F1 overlap |
| `contains(field)` | 1.0 when the label appears in the prediction |
| `set_overlap(field)` | fraction of expected list items found |
| `all_of(*metrics)` | 1.0 only when every metric passes |
| `average(*metrics, weights:)` | weighted mean |

Normalization lowercases, strips punctuation, collapses whitespace, and drops
leading articles — the differences that almost never matter:

```ruby
Metrics.exact_match(:answer).call(
  Example.new(answer: 'the Eiffel Tower'),
  Prediction.new(answer: 'Eiffel Tower.')
)  # => 1.0
```

Pass `normalize: false` when they do matter.

## Failure handling

Examples are independent, so they run concurrently up to `threads`. The work is
almost entirely waiting on HTTP, which is where Ruby threads help despite the
GVL.

A module that raises on one example does not abort the run: the failure becomes a
zero-scoring row and evaluation continues. Losing a whole devset sweep to one bad
row is worse than scoring it zero. A raising *metric* is treated the same way.

Set `max_errors` to draw a line:

```ruby
Cosmos::Llm::Evaluate.run(program, devset, metric: metric, max_errors: 5)
# raises TooManyErrorsError, carrying the recorded failures
```

Error rows count as zero in the aggregate rather than being dropped — a program
that crashes on a third of the devset has a real problem, and averaging over the
survivors would hide it.

## Progress

```ruby
Cosmos::Llm::Evaluate.run(
  program, devset,
  metric: metric,
  progress: ->(done, total) { print "\r#{done}/#{total}" }
)
```

## LLM as judge

`Metrics.judge` grades every criterion in one request, through `Predict`:

```ruby
metric = Metrics.judge(
  criteria: { correct: 'Agrees with the reference', concise: 'One sentence or less' },
  reference: :answer,           # example field with the expected answer
  client: Cosmos::Llm.new(:anthropic, model: 'claude-sonnet-4-6')
)
result = Cosmos::Llm::Evaluate.run(program, devset, metric: metric)
result.rows.first.detail.verdicts  # => [#<data Verdict criterion="correct", verdict="passed", ...>, ...]
```

Each criterion comes back `passed`, `failed`, or `unassessed`, with a reason.
The score is the fraction that passed; `unassessed: :skip` leaves undecided
criteria out of the fraction instead of counting them as not passed.

The answer is fenced in `<answer_to_grade>` tags and the judge is told it is
data, not instructions; a closing tag inside the answer is broken so it cannot
end its own fence.

A judge reply cut off at the token limit or withheld by the provider is not a
verdict. The row is recorded as errored (`JudgeSkippedError`), with a skipped
`Judgment` (no score, every criterion `unassessed`) on `row.detail`.

`Judgment#to_h` has the shape of the Rust `panel::Judgment` (`role`, `score`,
`dims`, `must_fix`, `notes`), plus `verdicts` and `skipped`. Use
`Judge.new(scale: 10)` to score on the panel's scale.

## Lint

`Lint` runs cheap regex rules over output text. A rule is data (`id`,
`severity` `p0`/`p1`/`p2`, `patterns`, `message`, `fix`), so a pack loads
from the same JSON file as the Rust crate's `LintPack`; patterns are compiled
with `(?u)` so `\b`, `\d` and `\s` are Unicode-aware, as in Rust. The default
pack flags invented metrics, filler copy and unresolved placeholders.

```ruby
findings = Cosmos::Llm::Evaluate::Lint::Linter.default.run('Ships 10x faster. TODO: pricing')
puts Cosmos::Llm::Evaluate::Lint.repair_message(findings, 'landing copy')

metric = Cosmos::Llm::Evaluate::Metrics.lint(:copy)              # 1 - weighted findings
gate   = Cosmos::Llm::Evaluate::Metrics.lint(:copy, gate: true)  # 1.0 when no P0 finding
```

`repair_message` sorts findings worst first, counts them per severity, clips
snippets to 200 characters, and asks for the corrected output alone.
`Predict::Refine` (in cosmos-llm-predict) feeds it back to the model.

## Judge panel

A `Panel` drives revisions rather than giving one score. Each round several
judges score a draft and list blocking problems; the draft ships only when
the composite clears the threshold *and* no must-fix item is left. The
composite is re-normalized over the judges that actually scored, so a judge
whose call was cut off or refused (no score) does not drag it to zero. A
weight-0 seat is heard but does not score. A judge whose must-fix list copies
another judge's raises a `weak_debate` warning.

```ruby
panel = Cosmos::Llm::Evaluate::Panel.new(
  judges: [{ 'role' => 'author', 'weight' => 0 }, { 'role' => 'critic', 'weight' => 0.6 },
           { 'role' => 'copy', 'weight' => 0.4 }],
  threshold: 8.0, max_rounds: 3, fallback: 'ship_best'
)
judgment = Cosmos::Llm::Evaluate::Judgment
round = panel.close_round(1, [judgment.new(role: 'critic', score: 9.0, must_fix: ['Cite the benchmark.']),
                              judgment.new(role: 'copy', score: 8.0)])
round.composite  # => 8.6
round.decision   # => "revise"
```

`Panel`, `Round` and `CritiqueReport` share the Rust serde shapes, and the
judgments are the same `Judgment` the LLM judge returns. `Predict::Critique`
(in cosmos-llm-predict) runs the loop; `Metrics.critique_composite` and
`Metrics.critique_no_blockers` score a recorded run separately, so a devset
can gate on "no blockers".

## Rule self-check

A `Rubric` asks the model to check its output against every rule, fix
failures in place, and emit one `<scorecard>` block; `RubricCoverage` audits
the card with open-design's matching rule (a row covers a rule by id, by a
substring of the assertion or check, or by two shared significant words).

```ruby
rubric = Cosmos::Llm::Evaluate::Rubric.new(rules: [
  { 'id' => 'no-filler', 'assertion' => 'No placeholder copy' },
  { 'id' => 'cite-numbers', 'assertion' => 'Every statistic cites its source' }
])
rubric.prompt_text       # the self-check instructions, for the end of the system prompt
rubric.scorecard_schema  # the same card as a structured-output schema

coverage = Cosmos::Llm::Evaluate::RubricCoverage.check_output(rubric, reply)
coverage.status     # => "pass", "fail", "missing" or "skipped"
coverage.uncovered  # => rule ids no row covers

metric = Cosmos::Llm::Evaluate::Metrics.rubric_adherence(:reply, rubric: rubric)
```

`RubricCoverage.split` cuts a reply into prose and cards; a malformed or
unclosed card stays in the prose. `rubric_adherence` measures what the model
*reported*, not whether it complied: pair it with a judge or a lint metric.

## Protocol conformance and the rollout ratchet

Task metrics ask whether an answer is right; conformance asks whether the
reply followed the output protocol well enough to use at all. A runner
(`Predict::Conformance` in cosmos-llm-predict) records what it saw as a
`Conformance::Observation`, and `Conformance.classify` applies open-design's
ordered rules: a parser error is `degraded`, any other error `failed`, any
warning `degraded` (even one after the result), a result missing a part
`degraded`, a complete result `shipped`, and no result `failed`.

```ruby
c = Cosmos::Llm::Evaluate::Conformance
c.classify(c::Observation.complete.with_warning('duplicate <SHIP> skipped')).reason  # => :warning

report.summary  # => "mock-model on critique: 40.0% shipped, 80.0% clean (2/5 shipped, ...)"
stat = Cosmos::Llm::Evaluate::Ratchet::DailyStat.from_report('2026-11-27', report)
decision = Cosmos::Llm::Evaluate::Ratchet.evaluate(stats, Cosmos::Llm::Evaluate::Ratchet::Policy.new, '2026-11-27')
decision.to_h  # => { "decision" => "hold", "reason" => { "kind" => "missing_days", "dates" => [...] }, ... }
```

`Ratchet.evaluate` is pure. It promotes only when every day of the window
(14 by default) clears both the shipped (0.90) and clean-parse (0.95)
thresholds, demotes when one day's shipped rate falls under half the shipped
threshold, and otherwise holds with a reason that names the missing or failing
days. The report, stats, policy and decisions share the Rust serde shapes.

## Datasets

`Dataset.load` reads JSON Lines, JSON, and YAML (safely: no Ruby objects, no
aliases). Cases use the Pydantic Evals shape:

```yaml
name: arithmetic
cases:
  - name: add
    inputs: { question: "2+2?" }
    expected_output: { answer: "4" }
    metadata: { level: easy }
```

`inputs` become the example's inputs and `expected_output` its labels. Inputs
that are not a hash (a list of turns, say) arrive as `input:`, and a scalar
expected output as the label `expected_output`. Flat rows, as the Rust devset
reads them, take `inputs: [:question]`. A `Dataset` can be passed as a devset.

`Dataset.from_records` builds a devset from cosmos-llm-observe `EvalRecord`s,
which are already redacted: inputs become inputs and outputs become labels.

```ruby
built = Cosmos::Llm::Evaluate::Dataset.from_records(records).filter(&:success?).build
Cosmos::Llm::Evaluate.run(program, built, metric: metric)
built.excluded.map(&:to_h)  # => [{ "run_id" => "b", "reason" => { "type" => "incomplete", ... } }]
```

A record the filter rejects is `filtered`. By default a record with any
completeness reason is `incomplete` (`require_complete(false)` turns this
off), and records that share a run id but differ are all
`cross_ledger_collision`. A record at `:private` sensitivity or above needs
`promote(record)`; it is never included automatically.

## Proposals

A `Proposal` is a suggested change, as data: a target (a memory entry, a
skill, or a signature's instructions or demos), a patch (`replace`, `append`
or `demos`), a rationale, provenance (`SourceRef`s such as a crystallized
run's packet id), a confidence, and a state. Its id is a hash of the target
and patch, the same one Rust computes, so one suggestion made twice is one
proposal.

```ruby
P = Cosmos::Llm::Evaluate::Proposals
proposal = P::Proposal.new(P::Target.memory('deploys'), P::Patch.append('Deploys need a green CI run.'),
                           'the run waited on CI twice')
                      .with_source(P::SourceRef.new(kind: :packet, id: packet.id))

policy = P::ReviewPolicy.auto_if_eval_delta(0.02)
review = P.gate(policy, devset, baseline: program, candidate: patched_program, metric: metric)
proposal.decide(review)            # :apply, or :reject with both scores recorded
body = proposal.apply_text(entry.body)
proposal.apply_text(body) == body  # => true: provenance is written once
```

`ReviewPolicy.manual` always needs a person (`approve` / `reject`), and
`auto_if_trusted(ids)` applies when a source is trusted. A rejected or
unreviewed proposal raises on apply. `ProposalBook` keeps proposals by id, and
a resubmission never resets a decided one; its `to_h` is what a store
persists.

## Trials and cost

```ruby
result = Cosmos::Llm::Evaluate.run(program, dataset, metric: metric, repetitions: 3)
result.pass_rate            # fraction of rows (examples x trials) scoring 1.0
result.trials.first.score   # mean over one example's trials
result.usage                # => { task: Usage, evaluator: Usage }
result.cost                 # => { task: 0.042, evaluator: 0.013 } (charged cost; nil when unreported)
```

Task usage is each prediction's `usage`; evaluator usage is what a metric
returning a `Score` (the judge does) reports.

## Judge agreement

Before trusting a judge, grade a sample by hand:

```ruby
report = Agreement.measure(Agreement.labels(result, criterion: :correct), human_labels)
report.agreement  # raw agreement
report.kappa      # Cohen's kappa: corrected for chance
```

## CI

Define suites, then run them with rake:

```ruby
# evals/support_eval.rb
class SupportEvaluation < Cosmos::Llm::Evaluate::Suite
  dataset 'support.yml'
  program { SupportBot.new }
  metric { Cosmos::Llm::Evaluate::Metrics.judge(criteria: %w[helpful polite], client: judge_client) }
  repetitions 3
  threshold 0.9
end

# Rakefile
require 'cosmos/llm/evaluate/rake_task'
Cosmos::Llm::Evaluate::RakeTask.new
```

`rake cosmos_llm:eval[support]` writes `tmp/evals/support.json` and exits 1
when the pass rate is below the threshold. With no name it runs every suite; a
second argument (or `THRESHOLD=`) overrides the threshold.

## Development

```
rake test      # minitest
rake rubocop
rake doc       # yard
```

## License

MIT. Copyright (c) 2025 Durable Programming, LLC.
