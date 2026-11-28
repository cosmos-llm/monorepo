## [Unreleased]

- Added: `Proposals`, the Ruby half of the Rust `proposal` module. `Proposal` (aliased
  `Evaluate::Proposal`) holds a `Target`, a `Patch`, a rationale, `SourceRef` provenance, a
  confidence and a state; its id is the Rust content id. `ReviewPolicy` is `manual`,
  `auto_if_trusted` or `auto_if_eval_delta`, and `Proposals.gate` runs the devset without and with
  the patch and records both scores on the `Review`. `apply_text` writes provenance lines once and
  is idempotent by id; `apply_demos` adds each demo once. `ProposalBook` keeps decisions and merges
  sources into pending resubmissions. Round-trips the Rust `proposal_book.json` and
  `review_policies.json` goldens.
- Added: `Dataset.from_records`, the Ruby half of the Rust `Dataset::from_records`. It turns
  cosmos-llm-observe `EvalRecord`s (or their hashes) into a devset with a `filter`, `require_complete`
  (the default) and `promote`, and lists every record left out as an `Exclusion` (`filtered`,
  `incomplete` with its reasons, or `needs_promotion`). Records that share a run id but differ are
  all `cross_ledger_collision`; a record at `private` or above is never included without `promote`.
  `Exclusion` round-trips the Rust `dataset_exclusions.json` golden.
- Changed: cosmos-llm-evaluate now depends on cosmos-llm-observe, as the Rust crate does.
- Added: `Conformance`, the Ruby half of the Rust `conformance` module. `Observation`,
  `ResultState`, `Outcome`, `Row` and `Report` share the Rust serde shapes and round-trip its
  `conformance_observation.json` and `conformance_report.json` goldens. `Conformance.classify`
  applies open-design's ordered rules (parser error, other error, any warning, incomplete result,
  shipped, no result); `Report` gives shipped and clean-parse rates, a summary line, and the first
  protocol problem to mark a model's health with.
- Added: `Ratchet`, the Ruby half of the Rust `ratchet` module. `Ratchet.evaluate(stats, policy,
  today)` is pure and returns a `Decision`: promote only when every day of the window clears both
  thresholds, demote below half the shipped threshold, otherwise hold with a `HoldReason` naming
  the missing or failing days. `DailyStat`, `Policy` and `Decision` round-trip the Rust
  `ratchet_*.json` goldens.
- Added: `Rubric`, `RubricRule`, `Scorecard`, `ScorecardRow`, `Segment` and `Coverage`, the Ruby
  half of the Rust `rubric` module; they round-trip its `rubric.json`, `scorecard.json` and
  `rubric_coverage.json` goldens. `Rubric#prompt_text` and `#scorecard_schema` match Rust.
  `RubricCoverage.split` cuts a reply into prose and `<scorecard>` cards (a malformed or unclosed
  card stays as text), and `RubricCoverage.check` / `check_output` return `pass`, `fail`, `missing`
  or `skipped` with open-design's matching rule, also by rule id.
- Added: `Metrics.rubric_adherence`, which scores the covered-and-not-failed fraction of a rubric
  from a reply or a scorecard, or gates on `pass`. It measures what the model reported, not what it
  did.
- Added: `Panel`, `JudgeSpec`, `Round`, `PanelWarning`, `CritiqueStatus` and `CritiqueReport`, the
  Ruby half of the Rust `panel` module. They round-trip its `panel.json` and `critique_report.json`
  goldens and reuse `Judgment`. `Panel#composite` re-normalizes over the judges that scored,
  `#decide` ships only at or above the threshold with no must-fix item (a weight-0 seat's blocker
  still blocks), `#close_round` drops unknown and repeated roles, clamps scores and warns
  `weak_debate`, `#select_fallback` implements `ship_best` (later round on a tie), `ship_last` and
  `fail`, `#check_claim` re-checks a claimed composite, and `#revision_message` renders the Rust
  revision prompt.
- Added: `Metrics.critique_composite` and `Metrics.critique_no_blockers`, which read a recorded
  `CritiqueReport`, and `MetricError` for a field of the wrong shape.
- Added: `Lint`, the Ruby half of the Rust `lint` module. `Lint::Rule`, `Lint::Pack` and
  `Lint::Finding` share the Rust serde shapes and round-trip its `lint_pack.json` and
  `lint_findings.json` goldens. `Lint::Linter` compiles patterns with `(?u)` so they match as in
  Rust, reports byte offsets, and takes checks written in code (`with_check`). `Lint.repair_message`
  renders the same repair prompt as Rust; `Lint.score` and `Lint.count` back `Metrics.lint`, which
  scores `1 - weighted findings` or gates on no P0 finding.
- Added: `Metrics.judge` and `Judge`, an LLM-as-judge metric. One `Predict` call per example grades
  every criterion as `passed`, `failed`, or `unassessed` with a reason. The graded answer is fenced
  and treated as data. A judge reply cut off at the token limit or refused is not a verdict: the
  row is errored (`JudgeSkippedError`) and carries a skipped `Judgment`.
- Added: `Judgment` and `Verdict` IRs. `Judgment#to_h` matches the Rust `panel::Judgment` shape
  (`role`, `score`, `dims`, `must_fix`, `notes`) and adds `verdicts` and `skipped`;
  `Judgment.from_h` reads Rust judgments.
- Added: `Dataset.load` for JSONL, JSON, and YAML (safe load) dataset files in the Pydantic Evals
  case shape (`name`, `inputs`, `expected_output`, `metadata`), or flat rows with `inputs:` keys.
- Added: `repetitions:` on the evaluator. `Result#pass_rate`, `Result#trials`, and the `index` and
  `trial` of each row.
- Added: a task / evaluator cost split: `Result#usage` and `Result#cost`. A metric may return a
  `Score` (value, usage, detail) to report its own usage.
- Added: `Agreement.measure` (agreement and Cohen's kappa against human labels) and
  `Agreement.labels`.
- Added: `Suite`, `CI.run`, and `RakeTask` (`rake cosmos_llm:eval[Name]`), which write a JSON report
  per suite and exit 1 below the threshold.
- Changed: `Result::Row` has new members (`index`, `trial`, `task_usage`, `evaluator_usage`,
  `detail`). The evaluator accepts any devset responding to `to_a`.
