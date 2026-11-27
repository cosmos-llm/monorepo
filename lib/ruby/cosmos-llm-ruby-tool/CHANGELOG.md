## [Unreleased]

- Changed: `Tool::Loop.run` runs on a `Cosmos::Llm::Chat` and keeps a provider-neutral
  history of `Cosmos::Llm::Message` values. The client's protocol lowers the history and
  the tool schemas for each request, so the loop sends valid tool turns on every
  provider the client speaks (OpenAI and the other chat-completions providers,
  Anthropic, Gemini), including a scripted client standing in for any of them.
  Before, it picked between an Anthropic and an OpenAI hash format from the provider
  class.
- Changed: `result[:messages]` holds `Message` values (led by the system message when
  `system:` is given), not wire hashes. The result also has `chat:`, the
  `Cosmos::Llm::Chat` the run used, which can be continued.
- Changed: the loop-guard reminder is a user message after the turn's tool results.
  Anthropic and Gemini send it inside the tool-result turn, after the results; chat
  completions sends it as a user message after the `tool` messages.
- Changed: tool results answer the call by the client's own tool-call id (the
  provider's id is `ToolCall#provider_id`), and a result whose tool raised is sent with
  `is_error` set.
- Changed: `client:` must answer `reply` (a `Cosmos::Llm::Client`); other objects raise
  `ArgumentError`.
- Deprecated: `format:` and `schema:` on `Loop.run` are ignored.
