## [Unreleased]

- Added `Cosmos::Llm::Message` and `Cosmos::Llm::Block` content blocks (text, image,
  document, audio, thinking, redacted thinking, tool use, tool result). `to_h`/`from_h`
  match the Rust client's JSON shape; older hash shapes are still read.
- Anthropic, OpenAI and Google lower `Message` values in `messages:` to their wire
  formats; other providers get chat-completions messages from the client. Hash
  messages pass through unchanged.
- Added `to_message` on Anthropic, Google and chat-completions responses. Tool calls
  get our own ids, with the provider's id kept as `provider_id`.
- Thinking is replayed only to the provider and model that produced it.
- `Client#with_system` sends a leading system message when `messages:` holds
  `Message` values.
- Now requires Ruby 3.2 or later (`Data.define`).
- Split provider from protocol. `Cosmos::Llm::Protocol` subclasses (`Protocols::ChatCompletions`,
  `AnthropicMessages`, `Gemini`, `CohereChat`, `HuggingfaceInference`) turn a
  `Cosmos::Llm::CompletionRequest` into a request body and parse the response;
  `Cosmos::Llm::Provider` subclasses hold the base URL, key and headers. The eleven
  chat-completions providers share one set of response classes; their old names
  (`GroqResponse`, ...) are kept as constants.
- Added `Cosmos::Llm::CompletionRequest`, the request IR, with the Rust client's JSON
  shape. `completion` and `stream` accept one, or the options hash as before.
- Added `Providers.register(:slug, Klass)`.
- Every chat-completions provider now lowers `Message` values itself, including when
  called directly rather than through `Client`.
- Added `UnsupportedParameterError`. Gemini raises it for `stop` and `tool_choice`,
  which it used to drop without a word.
- Changed: Anthropic streaming sends `max_tokens: 1024` when none is given, as
  completion already did. Providers no longer modify the options hash passed in.
  Error messages read the provider's error text from parsed bodies too.
- Deprecated `Cosmos::Llm::Wire`; its modules are now aliases of the protocol classes.
- Added Isoquant provider (`:isoquant`): OpenAI-compatible chat completions, tool calls,
  streaming, and model listing; optional `zero_data_retention:` sends `Isoquant-ZDR: required`.
- Added `Cosmos::Llm::Egress::Policy` (`mode`, `base_urls`, `models`, `deny_routes`, the
  Rust client's JSON shape). The client checks it before every completion, chat, stream,
  embedding and model listing, and raises `Egress::DeniedError` with a typed `Denial`
  without sending anything. Set it with the `egress_policy:` option or
  `Client#with_egress_policy`; the default allows everything. Added `Client#models`, and
  `Cosmos::Llm.models` goes through it.

## [0.1.4] - 2024-10-13

- Enhanced version.rb with Version class for semantic version parsing and comparison
- Added comprehensive tests for version functionality

## [0.1.0] - 2024-10-09

- Initial release
