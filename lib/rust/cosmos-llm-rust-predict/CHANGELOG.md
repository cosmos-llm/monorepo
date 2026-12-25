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

- `Predict::prepare` / `prepare_with`: the first request as a `Prepared`
  (messages, options, its cache key, and a key over the inputs alone)
  without sending it. `Predict::accept` and `accept_reply` turn an answer
  from outside the model, as values or as text, into a `Prediction` checked
  against the signature.
- `Router`: a `LanguageModel` that picks a backend by a prefix on the model
  id (`claude:opus`), with a fallback and reasons for backends that are not
  set up.
- `LanguageModel::identity_for(options)`, defaulting to `identity()`. Cache
  keys use it, so a routed reply is cached under the backend that gave it.
- `PredictError::is_retryable()` and `retry_after()`: a model error defers to
  a `cosmos_llm::CosmosError` or a `ClassifiedError` in its source chain, so
  an exhausted quota or bad credentials are no longer retried; other model
  errors and parse failures stay retryable. `PredictError` implements
  `retry_policy::Retryable`.
- `ClassifiedError`, for `LanguageModel`s that are not the HTTP client to
  keep their classification readable.

- `conformance` module: `Protocol` (a tagged grammar, a render function,
  and a result reader; `Protocol::critique` for the one-call critique
  format, which requires every panel role in the shipped round and counts
  host re-scoring warnings), `Protocol::observe`, which drains a whole reply
  through a lenient parser, and `Conformance`, which runs a model over a
  devset concurrently into a `cosmos_llm_evaluate::conformance`
  `ConformanceReport`. With `client`, `record_health` marks the model in a
  `cosmos_llm::ModelHealth` on the first protocol problem.
- `Critique`, which runs an author module and a panel of judge modules
  (concurrently) each round, feeds must-fix items back as the next round's
  `feedback`, and stops when the `cosmos_llm_evaluate::panel::Panel` ships a
  draft or its rounds run out. A judge whose call is truncated, refused, or
  fails gives no verdict and is left out of the composite. As a `Module` it
  returns the chosen draft with the report in `meta.critique`, or the new
  `PredictError::NotConverged`. `judge_signature` is a ready-made judge
  signature.
- `critique::critique_grammar`, `parse_transcript` and `lower_transcript`:
  the host side of a one-call critique reply, read with the streaming tagged
  parser and re-scored with the panel. Claimed composites are checked, a
  repeated round is ignored, and a ship claim for a round that never closed
  is dropped.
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
