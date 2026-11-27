# Changelog

## Unreleased

### Fixed

- The `cosmos_llm::Client` backend no longer treats every reply as a success.
  A reply cut off at the token limit is `PredictError::Truncated { max_tokens,
  completion }`, a filtered or refused one is `PredictError::Refused { reason }`,
  and a provider error mid-reply is `PredictError::Model`. Previously these were
  parsed, counted as successes, and written to the cache, so every rerun
  replayed them. They are now never cached and never retried as parse failures.

### Added

- `Refine`, which re-runs a module with lint findings from
  `cosmos-llm-evaluate` as feedback until no P0 finding is left, and
  `repair_inputs`, which adds the optional `feedback` and `draft` inputs it
  fills. The crate now depends on `cosmos-llm-evaluate` (default features
  off).
- `Completion::finish_reason` and `Prediction::finish_reason`, the provider's
  reason for stopping, as reported.

- Initial release, porting the predictors from the Ruby `cosmos-llm-predict`
  gem.
- `Predict`: coerce inputs, render through an adapter, call a model, parse,
  and retry unparseable replies with a correction turn.
- `Predict::chain_of_thought`, adding a leading `reasoning` output.
- `BestOfN`, sampling any `Module` with a reward function, an optional
  early-stop threshold, and a per-draw cache salt.
- `Module` trait, with layered `CallOptions` passed down to nested modules.
- `LanguageModel` trait, implemented for `cosmos_llm::Client` under the
  default `client` feature.
- `BackendPlugin` (built-in `cosmos`) and `StrategyPlugin` (built-ins
  `predict`, `chain_of_thought`) registries.
- Reply caching through any `cosmos_llm_cache::CacheStore`.
- `Prediction` with typed `deserialize`, usage, cache status, and attempts.
- `Predict::dump_state` / `load_state` for instructions and demonstrations.
- `cosmos-llm-predict` CLI behind the `cli` feature: `run` (single or
  `--jsonl`, with ordered concurrency) and `plugins`.
