## [Unreleased]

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
