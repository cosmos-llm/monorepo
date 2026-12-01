# `PredictError::is_retryable()`: keep the client's classification visible

**Status:** Done in Rust and Ruby. · **Ruby:** `cosmos-llm-predict` · **Rust:** `cosmos-llm-predict` · **Priority:** P2 · **Size:** XS

## What is wrong

`cosmos_llm::CosmosError::is_retryable()` already knows that
`InsufficientQuota`, `Authentication` and `ModelNotFound` are not worth
retrying (`cosmos-llm-rust/src/error.rs:289`). Once the error passes through
predict it becomes `PredictError::Model(Box<dyn Error>)`
(`cosmos-llm-rust-predict/src/error.rs:121`), and callers lose that.

content-pipeline's job queue retried an out-of-credits OpenRouter call for
minutes, while the UI kept saying the stage was running. The fix there
(`content-pipeline/lib/rust/llm-stage/src/error.rs`, `StageError::is_retryable`)
walks the source chain and downcasts to `CosmosError`. Every predict caller
would need the same walk.

## Proposal

1. `PredictError::is_retryable() -> bool`: `Model` defers to a
   `CosmosError` in the source chain, or to a `Retryable` marker trait that
   other model errors (`-1033`) can implement; unknown model errors stay
   retryable. `Truncated`, `Refused` and `Config` are not; `Parse` is
   decided by the caller as now.
2. `PredictError::retry_after() -> Option<Duration>`, the same way.
3. Ruby: the same predicates on the predict error classes.

## Tests

- `InsufficientQuota` → false; `RateLimit` → true with `retry_after`;
  a plain boxed string error → true.
- A `HarnessModel` usage-limit error (`-1033`) → false.

## Outcome

- `PredictError::is_retryable()` / `retry_after()`, and
  `retry_policy::Retryable for PredictError`.
- The "marker trait" became a concrete `ClassifiedError` wrapper: predict
  can only downcast to types it knows, so a trait object in the chain
  could not be found.
- `Parse` is retryable (matches content-pipeline's `StageError`: output
  problems may not recur). `Cache` errors are retryable; `Truncated`,
  `Refused`, `Config`, `Signature`, `Adapter`, `NotFound`, `NotConverged`
  are not.
- Ruby: `Predict.retryable?(error)` / `Predict.retry_after(error)` work on
  any exception (Ruby predict does not wrap model errors), and
  `Predict::Error#retryable?`. A cause chain is searched for a
  `ClassifiedError` or anything answering `retryable?`.
