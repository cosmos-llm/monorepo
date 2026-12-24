# cosmos-llm-evaluate

Score LLM programs against labeled devsets, and check that quoted evidence
actually appears in its source.

An evaluation answers one question: over these examples, how often does this
program get it right? That number is what turns a prompt change or a model
swap into an experiment instead of a guess. This crate computes it, keeps
every row behind it so you can see what to fix, and stays out of the way of
however you built the program.

```rust
use cosmos_llm_evaluate::{metrics, Evaluator, ProgramError, Values};
use cosmos_llm_example::devset;

let dev = devset::load("dev.jsonl", &["question"])?;

let program = |inputs: Values| async move {
    // Call a predictor, a pipeline, a lookup table — anything async.
    answer(inputs).await
};

let report = Evaluator::new(metrics::f1("answer"))
    .concurrency(8)
    .max_errors(Some(5))
    .run(&program, &dev)
    .await?;

println!("{}", report.summary());          // 72.0% (18/25 passed, 1 errored)
for row in report.failures(1.0).iter().take(5) {
    println!("row {}: {:?}", row.index, row.prediction);
}
```

Mirrors the Ruby `cosmos-llm-evaluate` gem.

## What is in it

- **`Program`** — any async function from input values to output values. The
  evaluator does not know or care how a program is built, so this crate does
  not depend on the predictor, adapter, or client crates.
- **`Metric`** — any function from an example and a prediction to a score.
  Built in: `exact_match`, `f1`, `contains`, `set_overlap`, `grounded`,
  `lint`, `rubric_adherence`, `critique_composite`, and
  `critique_no_blockers`, plus the `all_of` and `average` combinators.
- **`Evaluator`** — runs a program over a devset concurrently and scores it.
- **`score_predictions`** — scores predictions produced somewhere else.
- **`evidence`** — verifies quotes against a source document.
- **`lint`**, **`panel`**, **`rubric`** — rule lint, judge panels, and the
  rule self-check scorecard, below.
- **`conformance`**, **`ratchet`** — protocol conformance and the rollout
  ratchet, below.

## Why it behaves the way it does

**One bad row does not lose the run.** A program or metric that fails on an
example is recorded as a zero-scoring row with its error, and evaluation
continues. Errors count as zero in the average rather than being dropped: a
program that crashes on a third of the devset has a real problem, and
averaging over the survivors would hide it.

**`max_errors` stops early.** Once more than the limit have failed, the run
stops and returns `TooManyErrors` with the first failure's message. The Ruby
gem finishes the sweep first; here every further call would be money spent on
a result that is about to be discarded.

**Rows stay in devset order.** Examples finish in whatever order the model
answers them, but `report.rows()[i]` is always `devset[i]`.

**Non-finite scores are errors.** A metric returning NaN or infinity marks its
row as an error scoring zero, because one NaN would make the whole average
NaN. Finite scores outside `0.0..=1.0` are kept as returned — a custom metric
may have its own scale — but `percent()` and the default pass threshold of
`1.0` assume the unit range.

**Missing means wrong.** A field absent from the example or the prediction, or
`null`, scores zero.

**No runtime is chosen for you.** The evaluator uses `futures-util` to poll
examples concurrently on whatever executor awaits it.

## Grounding

When a model extracts claims and quotes the text supporting each, the
`grounded` metric scores how many of those quotes are really in the document:

```rust
let metric = metrics::grounded("findings", "document", "evidence", 1.0);
```

The check is a contiguous substring match, not a similarity score. A claim
stitched together from words scattered through the document is exactly the
invention it exists to catch. What it does forgive is what text conversion
rewrites: Unicode compatibility forms (NFKC), curly quotes, long dashes, line
wrapping, and case. A prediction with no quotes scores `empty_score`, so you
decide whether "found nothing" is a pass.

To tell a near miss from an invention, `evidence::find(quote, text, threshold)`
returns `Exact`, `Fuzzy(score)` or `Missing(score)`. The score is the best share
of the quote's words found in a stretch of text as long as the quote. It is for
triage and review; no metric here accepts a fuzzy match.

## Lint and repair

`lint` runs cheap regex rules over output text. Rules are data, so a pack
loads from JSON or TrongoScript:

```rust
use cosmos_llm_evaluate::lint::{repair_message, Linter};

let linter = Linter::default_pack();          // invented metrics, filler, placeholders
let findings = linter.run(&reply);
if !findings.is_empty() {
    let prompt = repair_message(&findings, "landing copy");
    // send `prompt` back to the model that wrote `reply`
}
```

`repair_message` sorts findings P0 first, counts them per severity, clips
each snippet to 200 characters, and asks for the corrected output with no
commentary. `metrics::lint` scores the same findings as `1 - Σ weight`
(P0 1.0, P1 0.25, P2 0.05), or as a gate on "no P0". `Refine` in
`cosmos-llm-predict` is the loop that feeds the prompt back.

## Judge panels

`panel` is the data and arithmetic behind a critique loop; `Critique` in
`cosmos-llm-predict` runs it.

```rust
use cosmos_llm_evaluate::panel::{Decision, JudgeSpec, Judgment, Panel};

let panel = Panel::new(vec![
    JudgeSpec::new("author", 0.0),   // heard, not scored
    JudgeSpec::new("critic", 0.6),
    JudgeSpec::new("copy", 0.4),
]);
let round = panel.close_round(1, vec![
    Judgment::new("critic").score(9.0).must_fix(["Cite the benchmark."]),
    Judgment::new("copy").score(8.0),
]);
assert_eq!(round.decision, Decision::Revise);   // 8.6, but a blocker is left
```

- The composite is re-normalized over the judges that scored, so a judge
  whose call failed is left out rather than counted as zero.
- A round ships only when the composite reaches the threshold (default 8 of
  10) and no must-fix item is left. After `max_rounds` (default 3) the
  fallback picks `ship_best` (ties to the later round), `ship_last`, or
  `fail`.
- A composite a model reports is recomputed; a difference over 0.01 is a
  `composite_mismatch` warning. A judge whose must-fix list repeats another
  judge's, ignoring case and whitespace, is a `weak_debate` warning.
- `metrics::critique_composite` and `metrics::critique_no_blockers` score a
  recorded `CritiqueReport`, separately.

## Rule self-check

`rubric` asks the model to check its own output against a list of rules and
report a scorecard, then audits the card with a pure function.

```rust
use cosmos_llm_evaluate::rubric::{check_output, CoverageStatus, Rubric, RubricRule};

let rubric = Rubric::new(vec![
    RubricRule::new("no-filler", "No placeholder copy").check("No lorem ipsum."),
    RubricRule::new("cite-numbers", "Every statistic cites its source"),
]);
let system_tail = rubric.prompt_text();     // or rubric.scorecard_schema() for structured output

let coverage = check_output(&rubric, Some(&reply));
match coverage.status {
    CoverageStatus::Pass => {}
    CoverageStatus::Fail => eprintln!("uncovered {:?}, failed {:?}", coverage.uncovered, coverage.failed),
    CoverageStatus::Missing => eprintln!("no scorecard"),
    _ => {}                                   // skipped: no rules, or no output
}
```

- The card is `<scorecard>{json}</scorecard>` in the reply. `split` cuts a
  reply into prose and cards; a malformed or unclosed card stays in the
  prose. The first well-formed card is the one checked.
- `fail` means a row said `fail` or a rule went uncovered. The card's own
  `status` is reported as `claimed` and ignored.
- A row covers a rule when it names the rule's id, when either text
  contains the other (assertion at least 5 characters, check at least 8),
  or when they share two significant words (4+ characters, stopwords
  dropped). This is open-design's rule, ported as is.
- `metrics::rubric_adherence` scores the fraction of rules covered by a
  row that did not fail, or with `gate` 1.0 only on `pass`.

This measures what the model **reported**, not whether it complied: a
model can mark a rule `pass` that it broke. Pair it with a judge panel or a
lint pack for that question. `cosmos-llm-memory` builds a rubric from the
active `rule` entries and renders it as a tail prompt section.

## Model qualification

Task metrics ask whether an answer is right. `conformance` asks whether the
reply followed the output protocol a module depends on, and `ratchet`
decides when a model has earned, or lost, a module's default.

`conformance::classify` turns what a runner saw while draining a reply (an
`Observation`) into an `Outcome`, by the first rule that matches:

1. a parser error is `degraded` (`parse_error`);
2. any other error is `failed` (`error`);
3. any parser warning is `degraded` (`warning`), even one after the result;
4. a result missing a required part is `degraded` (`incomplete_result`);
5. a complete result is `shipped`;
6. no result is `failed` (`no_result`).

A `ConformanceReport` holds one row per example, with shipped and
clean-parse rates. `Conformance` in `cosmos-llm-predict` is the runner.

```rust
use cosmos_llm_evaluate::ratchet::{evaluate, DailyStat, RatchetDecision, RatchetPolicy};

let stats: Vec<DailyStat> = history.iter().map(|(date, r)| DailyStat::from_report(date, r)).collect();
match evaluate(&stats, &RatchetPolicy::default(), "2026-11-27") {
    RatchetDecision::Promote { .. } => make_default(model),
    RatchetDecision::Demote { date, .. } => revert_default(model, &date),
    RatchetDecision::Hold { reason, .. } => println!("holding: {reason}"),
    _ => {}
}
```

- **Promote** only when all 14 days of the window have data and each clears
  shipped ≥ 0.90 and clean parse ≥ 0.95.
- **Demote** when any day's shipped rate is under half the shipped
  threshold. The floor is well below the bar, so one day at 0.50 holds
  rather than bouncing the model.
- **Hold** otherwise, always with a reason: the missing dates, the days
  below the bar, bad rows, or a bad policy. Demote is checked first, so a
  gap in the data cannot hide a breakage.
- Days are run-weighted: rows on the same date add their runs.

## Devsets from production runs

`dataset::Dataset::from_records` turns `cosmos-llm-observe` eval records
(already redacted) into a devset: inputs become input fields, outputs become
labels. Rules, in order: the caller's `filter`; under `require_complete`
(the default) any completeness reason excludes the record, and records that
disagree about the same run all collide (`cross_ledger_collision`); records
at `private` or above need `promote(&record)`. `build()` returns the
examples, the run ids behind them, and every exclusion with its reason.

```rust
use cosmos_llm_evaluate::dataset::Dataset;

let built = Dataset::from_records(&records)
    .filter(|r| r.outcome().is_success())
    .promote(&reviewed)
    .build();
for e in &built.excluded {
    eprintln!("{}: {:?}", e.run_id, e.reason);
}
let report = evaluator.run(&program, &built.examples).await?;
```

## Proposals

`proposal::Proposal` is a suggested change as data: a target (`memory`,
`skill`, `instructions` or `demos`), a patch (`replace`, `append`, `demos`),
a rationale, provenance (`SourceRef`s to packets, runs, records, feedback),
a confidence, and a state (`pending`, `applied`, `rejected` with a reason).
Its id is a hash of target and patch unless set, so the same suggestion
made twice is one proposal.

A `ReviewPolicy` decides who may apply it: `manual`; `auto_if_trusted`
(any source on a list); or `auto_if_eval_delta`, where `proposal::gate`
runs the devset with the program as it is and with the patch, and applies
only when the score rises by at least `min_delta`, recording both scores on
the `Review`.

```rust
use cosmos_llm_evaluate::proposal::{gate, ReviewPolicy};

let policy = ReviewPolicy::AutoIfEvalDelta { min_delta: 0.02 };
let review = gate(&policy, &evaluator, &devset, &current, &patched).await?;
proposal.decide(review);
let text = proposal.apply_text(&memory_body)?; // provenance written once
```

Applying is idempotent by id: `apply_text` appends `Source …:` and
`Proposal: <id>` lines that are not already present, and returns text that
already carries the proposal unchanged. `ProposalBook` keeps proposals by id
for a store to persist.

## Adding or replacing a metric

Metrics are registered by name through
[`inventory`](https://docs.rs/inventory), which is what the CLI's `--metric`
and any config file resolve against. Register a new name to add one:

```rust
use cosmos_llm_evaluate::{EvaluateError, Metric, MetricOptions, MetricPlugin, Values};
use cosmos_llm_evaluate::registry::meta;
use cosmos_llm_example::Example;

fn brevity(options: &MetricOptions) -> Result<Box<dyn Metric>, EvaluateError> {
    options.expect_only("brevity", &["max"])?;
    let field = options.field.clone();
    let max = options.f64_param("max", 280.0)?;
    Ok(Box::new(move |_: &Example, prediction: &Values| {
        let len = prediction.get(&field).and_then(|v| v.as_str()).map_or(0, str::len);
        if (len as f64) <= max { 1.0 } else { 0.0 }
    }))
}

cosmos_llm_evaluate::registry::inventory::submit! {
    MetricPlugin { meta: meta!("brevity").summary("Short enough to post"), build: brevity }
}
```

Register under a built-in's name — `f1`, say — and yours replaces it. Built-ins
use the lowest priority, so no other configuration is needed. If two plugins
claim a name at the same priority, `cosmos-llm-evaluate plugins` warns about it.

`inventory` collects registrations from every crate linked into the binary. A
plugin crate that is a dependency but never referenced from code can be
dropped by the linker, so name it once:

```rust
use my_metrics as _;
```

To get the command line with your metrics in it, make a two-line binary:

```rust
use my_metrics as _;

fn main() -> std::process::ExitCode {
    cosmos_llm_evaluate::cli::main()
}
```

## Command line

Built with the `cli` feature:

```sh
cargo install --path . --features cli
```

`score` is the offline half of an evaluation. Produce predictions however you
like, one JSON object per devset row and in the same order, then score them:

```sh
cosmos-llm-example inputs dev.jsonl --inputs question \
  | my-program > preds.jsonl \
  && cosmos-llm-evaluate score dev.jsonl preds.jsonl --metric f1
```

```text
f1 on answer: 72.0% (18/25 passed)

Worst 5 of 7 below 1:
  row 4    score 0.00  expected "Madrid"  got "Barcelona"
  ...
```

Useful flags: `--param key=value` (repeatable; values parse as JSON when they
can), `--threshold`, `--show-failures N`, `--json` for the full report, and
`--fail-under 0.9` to make CI fail on a regression.

```sh
cosmos-llm-evaluate score dev.jsonl preds.jsonl --metric exact_match --param normalize=false
cosmos-llm-evaluate score dev.jsonl preds.jsonl --metric grounded --field findings \
    --param source=document --param empty_score=0
cosmos-llm-evaluate evidence --source report.txt finding.json   # exits 1 if any quote is missing
cosmos-llm-evaluate plugins
```

Exit codes: 0 on success, 1 when the command fails (including a score under
`--fail-under` or an unverified quote), 2 on a usage error.

## Requirements

Rust 1.75 or later. The `cli` feature caps `clap` below 4.6, which requires
Rust 1.85.

## Development

```sh
cargo test
cargo test --features cli
cargo clippy --all-targets --features cli -- -D warnings
```

## License

MIT. Enterprise support from [Durable Programming](https://durableprogramming.com).
