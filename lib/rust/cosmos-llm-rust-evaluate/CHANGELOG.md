# Changelog

## Unreleased

### Added

- `evidence::find` and `evidence::coverage`: grade a quote that is not
  verbatim as `QuoteMatch::{Exact, Fuzzy(score), Missing(score)}`.
  `is_present`, `unverified` and the `grounded` metric are unchanged and
  still accept only contiguous matches.

- `proposal` module: `Proposal` (target, patch, rationale, provenance,
  confidence, state, latest review) with content-derived ids,
  `ReviewPolicy` (`manual`, `auto_if_eval_delta`, `auto_if_trusted`),
  `Review` with both scores for an eval gate, the async `gate` that runs a
  devset without and with the patch, idempotent `apply_text` /
  `apply_demos` that write provenance once, and `ProposalBook`. JSON and
  trongo golden files for `ProposalBook` and `ReviewPolicy`.

- `dataset` module: `Dataset::from_records` builds a devset from
  `cosmos-llm-observe` `EvalRecord`s, with a filter, `require_complete`
  (default on; collisions between records of one run count as incomplete)
  and an explicit `promote` for records at `private` or above. `Exclusion`
  and `ExclusionReason` report every record left out; JSON and trongo golden
  files for them.
- Depends on `cosmos-llm-observe` with default features off (no client).

- `conformance` module: `Observation` (parser error, other error, parser
  warnings, result state), `classify` with open-design's ordered rules
  (`shipped`, `degraded: parse_error | warning | incomplete_result`,
  `failed: error | no_result`), and `ConformanceReport` with shipped and
  clean-parse rates and the first protocol problem.
- `ratchet` module: `evaluate(stats, policy, today)`, a pure promote / hold
  / demote decision over run-weighted `DailyStat`s. Promote needs every day
  of the window (14) at shipped ≥ 0.90 and clean parse ≥ 0.95; any day
  under half the shipped threshold demotes; everything else holds with a
  `HoldReason` naming missing or failing dates, bad rows, or a bad policy.
- JSON and trongo golden files for `Observation`, `ConformanceReport`,
  `RatchetPolicy`, `DailyStat` and `RatchetDecision`.
- `rubric` module: a versioned `Rubric` of `RubricRule`s (id, assertion,
  check) that lowers to self-check prompt text and a scorecard JSON schema;
  the `Scorecard` IR (claimed status, summary, `pass | fail | fixed` rows);
  `split`, which cuts a reply into prose and `<scorecard>` cards and keeps
  malformed or unclosed cards as prose; and `check`, a pure audit returning
  `Coverage` (`pass | fail | missing | skipped`, uncovered, failed and fixed
  rule ids). Rows match rules by id or by open-design's substring and
  shared-significant-word rule. JSON and trongo golden files for `Rubric`,
  `Scorecard` and `Coverage`.
- `metrics::rubric_adherence` and the registered `rubric_adherence` metric
  (params `rules`, `gate`): the fraction of rules a self-reported scorecard
  covers without a failing row.
- `panel` module: a weighted judge `Panel` (roles, weights, dimensions,
  rubrics, threshold, scale, max rounds, fallback), `Judgment`, `Round`, and
  `CritiqueReport`, all versioned serde IRs with golden files. Pure
  functions re-normalize the composite over the judges that scored, count
  distinct must-fix items, ship only when the composite clears the threshold
  with no blocker, pick a `ship_best` / `ship_last` / `fail` fallback (ties
  go to the later round), recheck claimed composites, flag a judge whose
  must-fix list copies another's as `weak_debate`, and render the revision
  note for the author. `Judgment::from_values` lowers a judge's outputs.
- `critique_composite` and `critique_no_blockers` metrics, which read a
  recorded `CritiqueReport` so a devset can gate on blockers separately from
  the score.
- `lint` module: data-defined `LintRule`s (regex patterns, severity P0-P2,
  message, fix) in a versioned `LintPack`, code checks through
  `Linter::with_check`, `Finding`s with offsets and occurrence counts, and
  `repair_message`, which renders findings worst first with per-severity
  counts and snippets clipped to 200 characters. A default pack flags
  invented metrics, filler copy, and unresolved placeholders.
- `metrics::lint` and the registered `lint` metric: `1 - Σ weight(severity)`,
  or a no-P0 gate, with an optional `rules` parameter.
- A `trongo` feature, on by default, with `from_trongo`/`to_trongo` and JSON
  and TrongoScript golden files for `LintPack` and `Finding`.

- Initial release, porting the Ruby `cosmos-llm-evaluate` gem.
- `Program` trait for anything that maps input values to output values
  asynchronously, with a blanket impl for async closures.
- `Metric` trait, with a blanket impl for `Fn(&Example, &Values) -> f64`.
- Built-in metrics `exact_match`, `f1`, `contains`, `set_overlap`, and
  `grounded`, registered by name through `MetricPlugin`, plus the `all_of`
  and `average` combinators.
- `MetricOptions` for building registered metrics from a field and
  parameters; unknown parameters are rejected rather than ignored.
- `Evaluator`, which runs a program over a devset with bounded concurrency,
  records per-example failures as zero-scoring rows, reports progress, and
  stops early once `max_errors` is exceeded. Runtime-agnostic.
- `score_predictions` for scoring predictions produced elsewhere.
- `Report` and `Row`: mean score, passes, worst-first failures, errors, a
  one-line summary, and JSON serialization.
- `evidence` module: contiguous, NFKC- and punctuation-normalized,
  case-insensitive quote verification against a source document.
- `cosmos-llm-evaluate` CLI (behind the `cli` feature) with `score`,
  `evidence`, and `plugins` subcommands.

### Differences from the Ruby gem

- `max_errors` stops the run as soon as it is exceeded instead of finishing
  the sweep first.
- A metric returning NaN or infinity marks its row as an error.
- `contains` scores 0.0 when the label normalizes to an empty string.
- `average` rejects negative or non-finite weights.
