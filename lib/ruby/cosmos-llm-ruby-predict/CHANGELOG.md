## [Unreleased]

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
