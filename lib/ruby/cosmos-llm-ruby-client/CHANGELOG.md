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
- Added Isoquant provider (`:isoquant`): OpenAI-compatible chat completions, tool calls,
  streaming, and model listing; optional `zero_data_retention:` sends `Isoquant-ZDR: required`.

## [0.1.4] - 2024-10-13

- Enhanced version.rb with Version class for semantic version parsing and comparison
- Added comprehensive tests for version functionality

## [0.1.0] - 2024-10-09

- Initial release
