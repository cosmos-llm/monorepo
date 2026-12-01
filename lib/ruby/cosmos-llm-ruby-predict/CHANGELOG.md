## [Unreleased]

- Added: `Predict.retryable?(error)` and `Predict.retry_after(error)`, and the same as
  `Predict::Error#retryable?` / `#retry_after` (Rust `PredictError::is_retryable`). A model error
  defers to the first `ClassifiedError`, or other error answering `retryable?` (every
  `Cosmos::Llm::AnyError`), in its cause chain, and is retryable when there is none. `ParseError`
  is retryable; `TruncatedError`, `RefusedError`, `ConfigurationError`, `UnknownFieldError` and
  signature errors are not. `ClassifiedError` (`.permanent`, `.transient`, `retry_after:`) lets
  a non-HTTP model keep its classification.
- Changed: a client that answers `identity` adds it to the cache key, so cached replies never
  cross backends (`Cosmos::Llm::Backend::HarnessModel`). Other clients' keys are unchanged.
- Added: `Protocol` and `Conformance`, the Ruby half of the Rust `conformance` runner.
  `Protocol.critique(panel, render:)` is the one-call critique protocol (complete when every panel
  role reported in the shipped round; host panel warnings count). `Conformance#run` drains each
  reply through a lenient `Tagged::StreamParser`, so a warning after the result still counts, and
  returns an `Evaluate::Conformance::Report` in devset order; a failed call is a `failed` row.
  `Conformance.record_health` marks the model in a `Cosmos::Llm::ModelHealth` on a protocol problem,
  never on a failed call. cosmos-llm-evaluate is still loaded lazily.
- Added: the one-call critique path, where a model plays the whole panel in one tagged reply.
  `Critique.critique_grammar(panel)` is the format (the panel's roles, scores capped by the run's
  `scale`); `Critique.parse_transcript(panel, reply)` reads it with `Tagged::StreamParser`, and
  `Critique.lower_transcript(panel, events)` lowers already-parsed (e.g. streamed) events.
  The host re-scores every round with the panel: a claimed composite more than 0.01 off is a
  `composite_mismatch` warning, a repeated round number is ignored whole with `round_not_open`,
  and a `SHIP` for a round that never closed is dropped with `round_not_open`. The result is a
  `Critique::Transcript` (report, per-round artifacts, the accepted `Critique::ShipClaim`,
  warnings, parser warnings), which round-trips the Rust `critique_transcript.json` golden.

- Added: `Tagged`, a streaming parser for XML-ish tagged replies and the Ruby half of the Rust
  `cosmos_llm_adapter::tagged` module. `Tagged::Grammar` (`TagSpec`, `AttrSpec`, `AttrType`,
  `AttrRef`) declares the tags as data and round-trips the Rust `critique_grammar.json` golden.
  `Tagged::StreamParser#feed` / `#finish` emit `Open`, `Body`, `Close` and `Warning` events with
  the same byte offsets as Rust (the `critique_events.json` golden), whatever the chunking. Block
  and tag caps count UTF-8 bytes, also while a block is still arriving; CDATA is never scanned for
  tags; numbers are clamped to their range or an enclosing attribute (`max_attr`, e.g. the run's
  `scale`). Recoverable problems are `ParserWarning`s; `strict: true` raises `StrictError` instead.
  Structural problems raise `Tagged::ParseError` subclasses (`MalformedError`, `OversizeError`,
  `MissingError`, `EmptyBodyError`, `GrammarError`).
- Added: `Adapters::TaggedAdapter`, which lays each output field inside its own tag, wraps a value
  holding its own close tag in CDATA, and reads replies with `Tagged::StreamParser`
  (`max_field_bytes:` caps each field).

- Added: `Critique`, which runs an author, then every seated judge (concurrently, `threads:`),
  lowers their results into `Evaluate::Judgment`s and lets an `Evaluate::Panel` decide, feeding the
  revision message back as `feedback` until it ships or the rounds run out. A judge that raises
  (including `TruncatedError` and `RefusedError`), returns output that does not lower, or returns a
  skipped judgment is left out with a `judge_failed` warning. `#run` returns a `CritiqueResult`;
  `#call` returns the chosen draft with a `critique` field, or raises `NotConvergedError`.
  `Critique.judge_signature` is the judge signature.
- Added: `Refine`, which re-runs a module with lint findings (cosmos-llm-evaluate's `Lint`, loaded on
  first use) as `feedback` and the rejected text as `draft` until no P0 finding is left, keeping the
  best round when out of rounds. The prediction gains `refine_rounds`, `refine_clean`,
  `refine_findings` and, when a later round failed, `refine_error`; usage is summed over rounds.
  `Predict.repair_inputs` adds the two optional inputs to a signature.
- Added: `TruncatedError` and `RefusedError`. A reply whose `finish_reason` says it was cut off at
  the token limit (`length`, `max_tokens`, `MAX_TOKENS`, `model_context_window_exceeded`) or
  withheld (`content_filter`, `refusal`, `SAFETY`, `RECITATION`, ...) now raises instead of being
  parsed, retried as a parse failure, or cached, matching the Rust `PredictError::Truncated` /
  `Refused`. A `finish_reason` of `error` raises `Predict::Error`. Both errors carry the call's
  `usage`.
- Changed: `Prediction#usage` is the sum over every attempt, so parse retries are counted.
- Changed: `JsonAdapter.new(native_structured_output: true)` now works on Anthropic and
  Gemini as well as OpenAI-compatible providers. The client lowers the schema to each
  provider's native structured output. When the client reports none
  (`client.structured_output?` is false, e.g. Cohere), the schema is left out and the call
  uses the prompt and parse retries, as without the flag.
- Changed: the schema's `strict` flag is set only when every output field is required.
  OpenAI's strict mode rejects a schema with optional properties.
- `Adapters::Base#request_params` takes `client:` (as `**options`). `Predict` passes the
  client to adapters whose `request_params` accepts it; an adapter that overrides
  `request_params(signature)` alone still works.
