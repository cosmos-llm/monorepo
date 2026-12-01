# Cosmos-LLM

Cosmos-LLM is a Ruby gem providing a unified interface for interacting with multiple Large Language Model APIs. It simplifies the integration of AI capabilities into Ruby applications by offering a consistent way to access various LLM providers.

Part of the Cosmos LLM series. Enterprise support available from [Durable Programming](https://durableprogramming.com).

## Installation

Add this line to your application's Gemfile:

```ruby
gem 'cosmos-llm'
```

And then execute:

```bash
$ bundle install
```

Or install it yourself as:

```bash
$ gem install cosmos-llm
```

## Quick Start

### Simple Completion

```ruby
require 'cosmos-llm'

# Quick and simple - just provide an API key and model
client = Cosmos::Llm.new(:openai, api_key: 'your-api-key', model: 'gpt-4')
response = client.complete('What is the capital of France?')
puts response # => "The capital of France is Paris."
```

### Using Global Configuration

```ruby
require 'cosmos-llm'

# Configure once, use everywhere
Cosmos::Llm.configure do |config|
  config.openai.api_key = 'your-openai-api-key'
  config.anthropic.api_key = 'your-anthropic-api-key'
end

# Create clients without passing API keys
client = Cosmos::Llm.new(:openai, model: 'gpt-4')
response = client.complete('Hello, world!')
puts response
```

### Chat Conversations

```ruby
client = Cosmos::Llm.new(:openai, model: 'gpt-4')

response = client.chat(
  messages: [
    { role: 'system', content: 'You are a helpful assistant.' },
    { role: 'user', content: 'What is Ruby?' }
  ]
)
puts response.choices.first.message.content
```

`Cosmos::Llm.chat` without messages returns a `Chat`, which keeps the history
and settings between turns and returns a `Message` from `ask`:

```ruby
chat = Cosmos::Llm.chat(provider: :anthropic, model: 'claude-sonnet-4-6')
                  .with_instructions('You are terse.')
                  .with_temperature(0.2)       # settings stick for every turn
                  .with_tools(calculator)      # a Tool::Definition is run when called
reply = chat.ask('2+2?') { |chunk| print chunk.text }  # streams when given a block
chat.with_model('gpt-4o', provider: :openai).ask('and 3+3?')  # same history
chat.usage                                    # summed Usage
chat.before_request { |body| body['metadata'] = { 'trace' => 'abc' } }

saved = chat.to_h                             # ChatState: messages, settings, tools, usage
Cosmos::Llm::Chat.from_h(saved, api_key: ENV['ANTHROPIC_API_KEY']).ask('go on')
```

Keys, the egress policy and transport settings belong to the client and are
not saved in `to_h`; a provider switch keeps the egress policy and timeouts.

The loop behind `ask` is also there as separate verbs: `ask_later` stages a
message, `generate` makes one request without running tools, `run_tools`
runs the open calls, `step` does whichever comes next and `complete` steps
until done. `chat.phase` (`:needs_generate`, `:needs_tools`, `:waiting`,
`:tool_calls`, `:complete`, `:halted`, `:aborted`) is read from the
transcript alone, so a chat saved between two verbs carries on elsewhere. A
tool that returns `Cosmos::Llm::ToolHalt.new(result)` ends the turn without
another request. [WORKFLOWS.md](WORKFLOWS.md) shows routing, handoff,
fan-out and evaluator patterns in plain Ruby.

```ruby
chat.ask_later('Triage ticket 42').generate   # one request, tools not run
saved = chat.to_json                          # ...another job:
chat = Cosmos::Llm::Chat.from_h(JSON.parse(saved)).with_tools(OrderLookup)
chat.run_tools.complete
```

`with_tool_options` sets how the tools are offered and run. `choice:` is
portable across providers; `calls:` caps the calls of one reply (the rest
get an error result); `concurrency: :threads` runs a reply's calls together,
in call order, with approvals still decided per call and `exclusive` tools
alone; `rounds:` raises `ToolRoundLimitError` after that many tool rounds.

```ruby
chat.with_tool_options(choice: :required, calls: 4, concurrency: :threads, workers: 4)
```

`with_context_budget` keeps big tool results from filling the window. It
works on each request, never on `chat.messages`: a result over
`per_result:` is sent as its head and tail with a marker line, and a request
over `per_request:` leaves out the oldest results the model has already
seen, a few at a time (`step:`), so the prompt-cache prefix holds between
requests. Limits are a share of the window (from the model registry, or
`window:`) or a token count. A result a preset tool already spilled to a
file is sent as it is.

```ruby
chat.with_context_budget(per_result: 0.1, per_request: 0.6)
chat.context_fit # => what the next request would cut (Cosmos::Llm::ContextBudget::Fit)
```

`client.reply(messages: [...])` is the one-shot call that returns a `Message`.

### Messages and Content Blocks

`Cosmos::Llm::Message` is a provider-neutral message: a role and an ordered
list of content blocks (`Cosmos::Llm::Block::Text`, `Image`, `Document`,
`Audio`, `Thinking`, `RedactedThinking`, `ToolUse`, `ToolResult`). Pass
messages in `messages:` and the provider lowers them to its own wire format.
Plain hashes still work as before.

```ruby
B = Cosmos::Llm::Block
client = Cosmos::Llm.new(:anthropic, model: 'claude-sonnet-4-5')

history = [
  Cosmos::Llm::Message.system('You are a careful assistant.'),
  Cosmos::Llm::Message.user([B::Text.new(text: 'What is in this chart?'),
                             B::Image.base64('image/png', File.binread('chart.png'))])
]
reply = client.chat(messages: history).to_message
reply.text        # => the assistant's text
reply.tool_calls  # => [Cosmos::Llm::Block::ToolUse, ...]

history << reply
reply.tool_calls.each do |call|
  history << Cosmos::Llm::Message.tool_result(call.id, run_tool(call.name, call.input))
end
```

- `to_h` / `Message.from_h` use the same JSON shape as the Rust client, so
  messages can be stored and shared between the two.
- `to_message` is available on Anthropic, Google and every chat-completions
  response. Tool calls get our own ids (`call.id`); the provider's id is kept
  as `call.provider_id`.
- Thinking blocks record the model that wrote them and are replayed only to
  that model.

### Attachments

`Chat#ask(text, with:)` sends images, PDFs, audio and text files with a
message. Each attachment can be a path, a `Pathname`, an IO, an http(s) URL,
a `data:` URL, raw bytes (a binary String), a hash (`path:`, `url:`, `data:`
or `file_id:`, plus `mime_type:` and `filename:`) or a block.

```ruby
chat.ask('What is in this screenshot?', with: 'shot.png')
chat.ask('Compare the two specs', with: ['v1.pdf', 'https://example.com/v2.pdf'])
chat.ask('Transcribe this', with: { data: recording, mime_type: 'audio/mpeg' })

# Without a chat
Cosmos::Llm::Message.user([Cosmos::Llm::Attachment.from('chart.png'), 'Describe it'])
```

- The MIME type comes from the bytes, then the file name (`mime_type:`
  overrides both). Images become `Block::Image`, audio `Block::Audio`, and
  everything else `Block::Document`.
- URLs stay URLs where the API fetches them itself (Anthropic images and
  PDFs, OpenAI images, Gemini). Where it does not (a PDF or audio URL on
  chat completions), the client fetches it under its egress policy (route
  `:attachment`; in allowlist mode the URL must lie under an allowed base
  URL) and sends the bytes.
- Text files (Markdown, CSV, JSON, source code, ...) are sent as text in a
  `<file name="..." mime_type="...">` tag.
- An attachment the provider or the model cannot take (audio on Anthropic,
  an image for a model the registry lists as text-only) goes through
  `config.attachment_converters[mime_type]`; a converter returns text, or nil
  to pass to the next. With no text from any of them the request raises
  `Cosmos::Llm::UnsupportedAttachmentError` before anything is sent. Nothing
  is dropped. `assume_model_exists: true` skips the registry check.

```ruby
Cosmos::Llm.configure do |config|
  config.attachment_converters['image/*'] = [->(att) { MyOcr.read(att.data) }]
end
```

### Structured Output

`with_schema` asks for a reply that matches a JSON Schema. It takes a schema
hash, a `Cosmos::Llm::Signature` (its output fields), or anything with
`to_json_schema`; `with_schema(nil)` removes it. On a `Chat` it sticks for
every turn; on a `Client` it applies to the next request, like the other
`with_*` setters. Read the reply with `Message#parsed`, which raises
`Cosmos::Llm::ParseError` (with the text in `raw`) when the reply is not JSON.

```ruby
schema = { type: 'object', properties: { city: { type: 'string' } }, required: ['city'],
           additionalProperties: false }
chat = Cosmos::Llm.chat(provider: :anthropic, model: 'claude-sonnet-4-6').with_schema(schema, name: 'place')
chat.ask('Where is the Louvre?').parsed # => { "city" => "Paris" }
```

The request carries the schema as an OpenAI-shaped `response_format`
(`CompletionRequest#schema` reads it back), the same JSON the Rust client
uses. Each protocol lowers it:

| Protocol | Sent as |
|---|---|
| Chat completions (OpenAI and compatible) | `response_format: { type: 'json_schema', json_schema: { name, strict, schema } }` |
| Anthropic Messages | `output_config: { format: { type: 'json_schema', schema } }` |
| Gemini | `generationConfig: { responseMimeType: 'application/json', responseSchema }` |
| Cohere, Hugging Face | raises `UnsupportedParameterError` |

`client.structured_output?` tells whether the provider's format has
structured output. It does not know whether a particular model supports it.

### Streaming Responses

```ruby
client = Cosmos::Llm.new(:openai, model: 'gpt-4')

client.stream(messages: [{ role: 'user', content: 'Count to 10' }]) do |chunk|
  content = chunk.dig('choices', 0, 'delta', 'content')
  print content if content
end
puts # New line after streaming
```

### Embeddings

```ruby
client = Cosmos::Llm.new(:openai)

embedding = client.embedding(['Ruby is dynamic', 'Rust is not'],
                             model: 'text-embedding-3-small', dimensions: 256)
embedding.vectors.size # => 2, in input order
embedding.dimensions   # => 256
embedding.tokens       # => input tokens, when the provider reports them

# Or in one line
Cosmos::Llm.embed('Ruby', provider: :google, model: 'gemini-embedding-001').vector
```

`embedding` returns a `Cosmos::Llm::Embedding` (`vectors`, `model`, `provider`,
`usage`; `to_h`/`from_h`). `embed(model:, input:)` still returns the provider's
response object, which answers `embedding` (the first vector), `embeddings`,
`usage` and `to_embedding`. An Array input sends one batch request (Google's
`batchEmbedContents` included). `dimensions:` raises `UnsupportedParameterError`
where the API has no field for it, and `embed` on a provider without embeddings
(Anthropic), or with a model the model registry lists as a chat model, raises
`UnsupportedOperationError` before anything is sent.

## Features

- **Unified Interface**: Consistent API across 15+ LLM providers
- **Multiple Providers**: OpenAI, Anthropic, Google, Cohere, Mistral, and more
- **Streaming Support**: Real-time streaming responses
- **Embeddings**: Generate text embeddings for semantic search
- **Configuration Management**: Flexible configuration via environment variables or code
- **Error Handling**: Comprehensive error types for precise handling
- **CLI Tool**: Command-line interface for quick testing and exploration

## Supported Providers

Cosmos-LLM supports the following LLM providers:

- **OpenAI** - GPT-3.5, GPT-4, GPT-4 Turbo, and embeddings
- **Anthropic** - Claude 3 (Opus, Sonnet, Haiku)
- **Google** - Gemini models
- **Cohere** - Command and embedding models
- **Mistral AI** - Mistral models
- **Groq** - Fast inference with various models
- **Fireworks AI** - High-performance model serving
- **Together AI** - Open-source model hosting
- **DeepSeek** - DeepSeek models
- **Isoquant** - GLM and DeepSeek models via an OpenAI-compatible API
- **OpenRouter** - Access to multiple models via single API
- **Perplexity** - Perplexity models
- **xAI** - Grok models
- **Azure OpenAI** - Microsoft Azure-hosted OpenAI models
- **HuggingFace** - Open-source models via Hugging Face
- **OpenCode** - Code-specialized models
- **OpenAI-compatible** (`:openai_compatible`) - any chat-completions server at a
  base URL you give: vLLM, llama.cpp, LM Studio, LiteLLM, a company gateway
- **Ollama** (`:ollama`) - a local Ollama server, `http://localhost:11434/v1` by default
- **Cloudflare Workers AI** (`:cloudflare`) - `@cf/...` chat and embedding models, and
  the Clairic extraction model (see below). Needs `CLOUDFLARE_ACCOUNT_ID` and
  `CLOUDFLARE_API_TOKEN`

### Typed extraction (Cloudflare Clairic)

Clairic is not a chat model. It reads a text `state` (or images, or PDFs) and
returns one typed value per field you ask for, or `nil` when the input does not
say. `extract` returns a `Cosmos::Llm::Extraction`:

```ruby
cf = Cosmos::Llm.new(:cloudflare)
x = cf.extract(
  state: 'Acme invoice #42. Total due: $1,234.50 by March 3.',
  reference_date: '2026-01-01',
  fields: {
    vendor: { type: 'text' },
    total: { type: 'number', decimals: 2 },
    due: { type: 'date' }
  }
)
x[:total]                  # => 1234.5
x.answer(:due).confidence
x.values                   # => { "vendor" => "Acme", "total" => 1234.5, "due" => "2026-03-03" }
x.usage.prompt_tokens      # billed input tokens, across every pass
```

Field specs go to Cloudflare as given (`text`, `number`, `date`, `time`,
`datetime`, `duration`, `boolean`, `enum`, `object`, `list`, `compute`,
`estimate`, `forecast`, with each type's options). Everything else the model
returns for an answer (`p_null`, `span_method`, estimate quantiles ...) is in
`answer.raw`. Egress policies see it as the `:extraction` route.

### Custom endpoints and local models

Every provider takes `base_url:`, or reads it from `CLLM__<PROVIDER>__BASE_URL`
(`CLLM__OPENAI__BASE_URL`, `CLLM__AZURE_OPENAI__BASE_URL`, ...). An explicit
argument wins, then the configuration, then a provider's own variable
(`ANTHROPIC_BASE_URL`, `ISOQUANT_BASE_URL`), then the default. Request paths are
joined to it, so a gateway prefix such as `https://gw.example/anthropic` is kept.

```ruby
local = Cosmos::Llm.new(:openai_compatible, base_url: 'http://localhost:8000/v1',
                                            model: 'Qwen/Qwen3-8B',
                                            headers: { 'X-Team' => 'search' }) # api_key: optional
Cosmos::Llm.chat(provider: :ollama, model: 'llama3.2').ask('Why is the sky blue?')
Cosmos::Llm.embed('hello', provider: :ollama, model: 'nomic-embed-text')
```

The model registry is used for capability checks: a model it lists as having no
structured output, or a chat model asked to embed, is refused before sending.
Pass `assume_model_exists: true` (to `Cosmos::Llm.new` or `Cosmos::Llm.chat`) for
private, local or renamed models the registry would misjudge. Models the registry
does not know are always given the benefit of the doubt.

### Providers and protocols

A provider (`Cosmos::Llm::Provider`) knows *where* a request goes: base URL,
API key, headers. A protocol (`Cosmos::Llm::Protocol`) knows *how*: it
renders a `Cosmos::Llm::CompletionRequest` to the wire body, names the
endpoint, and parses the response. The gem ships `ChatCompletions` (OpenAI
and the twelve providers compatible with it), `AnthropicMessages`, `Gemini`,
`CohereChat` and `HuggingfaceInference` under `Cosmos::Llm::Protocols`.

An OpenAI-compatible provider is a few declarations:

```ruby
class Acme < Cosmos::Llm::Provider
  BASE_URL = 'https://api.acme.test/v1'

  api_key_env 'ACME_API_KEY'
  protocol :chat_completions, Cosmos::Llm::Protocols::ChatCompletions
end

Cosmos::Llm::Providers.register(:acme, Acme)
Cosmos::Llm.new(:acme, model: 'acme-1').complete('Hello')
```

An option the protocol cannot carry raises
`Cosmos::Llm::UnsupportedParameterError` (with `parameter`) before the
request is sent, instead of being dropped or sent to an API that rejects
it. Each protocol lists them (`Protocol#rejected_options`, or the full list
it lowers in `#accepted_options`):

| Protocol | Raises for |
|---|---|
| Chat completions | a top-level `system` (use a system message, or `with_system`) |
| Anthropic Messages | `frequency_penalty`, `presence_penalty`, `logit_bias`, `logprobs`, `top_logprobs`, `n`, `seed`, `user`, `parallel_tool_calls`, `stream_options`, `reasoning_effort` |
| Gemini | anything but `model`, `messages`, `temperature`, `max_tokens`, `top_p`, `top_k`, `stop`, `tools`, `response_format` and a readable `tool_choice` (so `system`, a provider-shaped `tool_choice`, ...) |
| Cohere chat | a top-level `system`; a `tool_choice` forcing one named tool |
| Hugging Face Inference | `tools`, `tool_choice`, `system` |

`stop` is lowered where the API has a field for it: `stop_sequences` on
Anthropic and Cohere, `generationConfig.stopSequences` on Gemini. Cohere also
gets `top_p` and `top_k` as `p` and `k`. A `Cosmos::Llm::ToolChoice` (or a
`tool_choice` such as `'auto'`, `'required'` or OpenAI's and Anthropic's
hashes, which it reads) is lowered to each protocol's own field.

## Errors

Provider failures raise a `Cosmos::Llm::Error`; problems found without
asking a provider raise a `Cosmos::Llm::LocalError`, which `rescue
Cosmos::Llm::Error` does not catch. Both include `Cosmos::Llm::AnyError`.

| Class | When |
|---|---|
| `AuthenticationError` | 401, 403 |
| `InsufficientQuotaError` | 402, or a code such as OpenAI's `insufficient_quota` (even on a 429) |
| `RateLimitError` | 429 |
| `InvalidRequestError` | another 4xx |
| `ContextLengthExceededError` < `InvalidRequestError` | the prompt is longer than the context window |
| `ContentFilterError` < `InvalidRequestError` | a safety filter blocked the request |
| `ResourceNotFoundError` < `InvalidRequestError` | 404 |
| `ModelNotFoundError` < `ResourceNotFoundError` | the model does not exist |
| `UnsupportedParameterError`, `UnsupportedOperationError` < `InvalidRequestError` | raised before sending (see above) |
| `ServerError` (`ServiceUnavailableError` 503, `OverloadedError` 529) | 5xx |
| `TimeoutError`, `NetworkError` (`ConnectionError`) | the transport gave up |
| `StreamingError` | a stream error event of unknown kind |
| `InvalidResponseError` (`ParseError`, `ToolCallParseError`) | the reply could not be read |
| `LocalError`: `ConfigurationError`, `UnsupportedProviderError`, `HistoryError`, `Egress::DeniedError`, `InputRequiredError` | local problems |

The class comes from the provider's error code or type when it sends one,
else the status; a generic one is then refined by the shared provider error
pattern table, as `Cosmos::Llm::Failure.classify_error` refines it, so
`error.failure_category` and the classifier agree. Each error answers
`status`, `provider`, `code`, `param`, `provider_message`, `retry_after`
(seconds, from `Retry-After`), `retryable?` and `to_h`. None keeps the
request or a response object, and credentials the request carried are
scrubbed from the text. Providers sometimes echo the prompt in error text;
`config.redact_error_messages = true` keeps only the status, provider and
code (`"400 Error: openai context_length_exceeded"`).

## Configuration

### Environment Variables

Set API keys using environment variables with the `CLLM__` prefix:

```bash
export CLLM__OPENAI__API_KEY=your-openai-key
export CLLM__ANTHROPIC__API_KEY=your-anthropic-key
export CLLM__GOOGLE__API_KEY=your-google-key
```

### Programmatic Configuration

Configure API keys and settings in your code:

```ruby
# Environment variables (recommended)
# export CLLM__OPENAI__API_KEY=your-openai-key
# export CLLM__ANTHROPIC__API_KEY=your-anthropic-key

# Or configure programmatically
Cosmos::Llm.configure do |config|
  config.openai.api_key = 'sk-...'
  config.anthropic.api_key = 'sk-ant-...'
  config.google.api_key = 'your-google-key'
  config.cohere.api_key = 'your-cohere-key'
end

# Create clients with automatic configuration
client = Cosmos::Llm.new(:openai)  # Uses configured API key
client = Cosmos::Llm.new(:anthropic, model: 'claude-3-sonnet-20240229')
```

### Per-Client Configuration

Pass configuration directly when creating a client:

```ruby
client = Cosmos::Llm.new(
  :openai,
  api_key: 'your-api-key',
  model: 'gpt-4',
  timeout: 120
)
```

### Provider Sections

Each provider has a section (`config.openai`, `config.anthropic`) holding the
options its class declares, and nothing else. Every provider takes `api_key`,
`base_url`, `model` (the default chat model, also `default_model`) and
`embedding_model` (also `default_embedding_model`). OpenAI adds
`organization`; Azure OpenAI adds `resource_name` and `api_version`. A typo
raises `Cosmos::Llm::ConfigurationError` instead of passing silently:

```ruby
Cosmos::Llm.configure do |config|
  config.openai.api_key = 'sk-...'
  config.openai.model = 'gpt-4o'        # used when a client names no model
  config.opneai.api_key = 'sk-...'      # ConfigurationError: unknown provider "opneai"
  config.openai.api_kye = 'sk-...'      # ConfigurationError: unknown openai option "api_kye"
end

Cosmos::Llm.chat(provider: :openai).model # => "gpt-4o"
```

A provider class declares an option of its own with `config_option :name`
(`secret: true` masks it in `inspect`). Environment variables are read more
leniently: `CLLM__OPENAI__API_KYE` is skipped with a warning.

### Config Files and Precedence

Settings come from four places, each overriding the one before:

1. the defaults;
2. a config file: `CLLM_CONFIG_FILE`, else the first of
   `~/.config/cosmos-llm/config.json`, `config.yml` or `config.yaml` (under
   `$XDG_CONFIG_HOME` when set). Set `CLLM_CONFIG_FILE=` (empty) to read none;
3. `CLLM__<PROVIDER>__<OPTION>` environment variables;
4. code.

The file is the `Cosmos::Llm::Config` IR, mirroring the Rust client's `Config`.
Every key is optional, and an unknown one raises `ConfigurationError`:

```json
{
  "v": 1,
  "default_provider": "anthropic",
  "providers": { "anthropic": { "api_key": "sk-ant-...", "model": "claude-sonnet-4-6" } },
  "transport": { "timeout": 120, "max_retries": 2 },
  "egress_policy": { "mode": "allowlist", "base_urls": ["https://api.anthropic.com"] },
  "log_level": "info",
  "redact_error_messages": true,
  "assume_model_exists": false,
  "models_file": "~/my-models.json"
}
```

`Configuration#to_config` gives the same IR back (`to_h` / `Config.from_h` round
trip, and `inspect` masks keys), and `config.load_file(path)` reads another
file over the current settings. TrongoScript has no Ruby binding yet, so the
Ruby side reads JSON and YAML only.

### Contexts: Isolated Configuration per Tenant

`Cosmos::Llm.context` copies the default configuration into an isolated
`Cosmos::Llm::ConfigContext`. Its keys, base URLs, default models, transport,
egress policy, logger, `redact_error_messages`, attachment limits and
converters, `assume_model_exists` and model registry belong to it alone:

```ruby
acme = Cosmos::Llm.context(name: 'acme', openai: { api_key: acme_key }, redact_error_messages: true) do |c|
  c.egress_policy = Cosmos::Llm::Egress::Policy.allowlist
                                               .allow_base_url('https://api.openai.com/v1')
  c.logger = Logger.new('log/acme-llm.log')
end

acme.chat(provider: :openai, model: 'gpt-4o').ask('Hello')
acme.client(:openai, model: 'gpt-4o').complete('Hi')
acme.embed('text', provider: :openai, model: 'text-embedding-3-small')
acme.context(openai: { model: 'gpt-4o-mini' })   # a child context
```

A client or chat keeps the context it was built in (`client.context`,
`chat.context`), and `chat.with_context(other)` moves it. A client built with
`Cosmos::Llm.new` takes the *current* context: the one whose `use` block is
running, else the default (`Cosmos::Llm.configuration`, which still works as
before).

```ruby
acme.use do
  Cosmos::Llm.new(:openai, model: 'gpt-4o')  # built in acme
end
```

While a client sends a request, and while a chat runs a verb (tools included),
its context is the current one. A subagent, a fallback model, or a client a
tool builds is therefore made for the same tenant. The current context lives
in fiber storage, so threads and fibers started inside inherit it, and
`ToolPool` hands it to its worker threads. Threads started elsewhere keep
their own, so one tenant's requests never pick up another's settings.

Notes:

- A context is a copy taken when it is made. Later changes to
  `Cosmos::Llm.configuration` don't reach it, and changes to the context don't
  reach the default.
- The egress policy of the context and the client's own are both checked: a
  client can narrow what its context allows, never widen it.
- A context shares the default model registry unless it sets
  `model_registry` or `models_file` (an override file read on top of the usual
  ones). Registering a model in a shared registry changes it for everyone.
- Options passed to a client (`api_key:`, `base_url:`) still win over the
  context's.

### Egress Policy

An `Egress::Policy` limits where a client may send requests. The client checks
it before every completion, chat, stream, embedding and model listing; a
denied request raises `Cosmos::Llm::Egress::DeniedError` (with `provider` and
a typed `reason`) and nothing is sent.

```ruby
policy = Cosmos::Llm::Egress::Policy.allowlist
                                     .allow_base_url('https://api.openai.com/v1')
                                     .allow_model('gpt-4o')
                                     .deny_route(:models)

client = Cosmos::Llm.new(:openai, model: 'gpt-4o', egress_policy: policy)
# or: client.with_egress_policy(policy)
```

The mode is `enabled` (the default: everything allowed), `disabled` (nothing
allowed) or `allowlist`. In allowlist mode a request must use a listed route,
a listed base URL and, when it names one, a listed model; empty lists allow
nothing. Base URLs are compared after stripping the fragment, query and
trailing slashes, so `https://api.example.com/v1/?x=1#a` matches
`https://api.example.com/v1`. The URL checked is the one the provider
actually uses, so an overridden `base_url` is what has to be allowlisted; a
provider whose URL cannot be told (Azure OpenAI) is denied in allowlist mode.

The policy is plain data with the Rust client's JSON shape, so one file
configures both:

```ruby
Cosmos::Llm::Egress::Policy.from_h(
  'mode' => 'allowlist', 'base_urls' => ['https://api.openai.com/v1'],
  'models' => ['gpt-4o'], 'deny_routes' => ['models']
)
```

The routes are `completion`, `stream`, `models` and `embedding`. `embedding`
is Ruby-only for now, since the Rust client has no embeddings call. Media
jobs (below) use `media`, checked against the media provider's API root and
the model, and `media_download`, checked against a finished asset's origin
(`Egress.url_origin`), since assets are often served from a CDN.

### Instrumentation and Logging

The client sends an event for every request, failed HTTP attempt, tool call
and chat turn. Subscribe to them by name, by a `Regexp`, or to all of them:

```ruby
Cosmos::Llm.subscribe('usage') { |event| meter.add(event.payload.usage.total_tokens) }
handle = Cosmos::Llm.subscribe { |event| puts event.to_json }
Cosmos::Llm.unsubscribe(handle)
```

| Event | Sent | Payload fields |
|---|---|---|
| `request` | after each `completion`, `chat`, `stream`, `reply` or `embed` (retries included) | `operation`, `provider`, `model`, `stream`, `messages` and `tools` (counts), `status` (`:ok`/`:error`), `error` (class name), `finish_reason`, `duration_ms` |
| `usage` | after a `request` whose reply reports usage | `provider`, `model`, `usage` (a `Usage`) |
| `retry_decided` | after each failed HTTP attempt | `host`, `attempt`, `error` (status or class name), `decision` (`:retry`/`:stop`), `delay_ms`, `honored_retry_after`, `stopped_because` |
| `tool_call` | after a `Chat` runs a tool | `call_id`, `name`, `status`, `error`, `input_bytes`, `output_bytes`, `duration_ms` |
| `chat` | after `Chat#ask` / `#complete` | `chat_id`, `provider`, `model`, `steps`, `stop` (`:done`/`:tool_calls`), `status`, `error`, `duration_ms` |

Each subscriber gets an `Instrumentation::Event` with `name`, `timestamp_ms`,
`context` and `payload`, a data-only IR. Events sent inside a `Chat` carry
`chat_id` and `turn` in `context`. `event.to_h` / `Event.from_h` give a
versioned JSON shape.

**Events carry no content.** They hold no messages, tool inputs or results,
error messages, headers, or URLs beyond the host. Tool names are sent as you
registered them; before exporting events outside the process, map them
through `Cosmos::Llm::Observe::PayloadPolicy#safe_tool_name`
(`cosmos-llm-observe`).

When `ActiveSupport::Notifications` is loaded, the default instrumenter sends
through it as `request.cosmos_llm`, `usage.cosmos_llm`, and so on, with the
payload fields as a symbol-keyed hash. You can also set
`Cosmos::Llm.instrumenter = ...` to any object with `publish(event)`,
`subscribe(pattern, &block)` and `unsubscribe(handle)`. Subscribers run
synchronously. A subscriber that raises is reported (by class only) and
neither stops the request nor the other subscribers.

To log the same events, one line each:

```ruby
Cosmos::Llm.configure do |config|
  config.logger = Logger.new($stderr)
  config.log_level = :debug   # :info by default: requests and chats; :debug adds usage and tool calls
  config.log_bodies = true    # off by default
end
# I, ... cosmos-llm request operation=completion provider=openai model=gpt-4o stream=false messages=1 status=ok duration_ms=412
```

`log_bodies` also logs request and response bodies at `debug`. Those hold
the conversation, so it is off by default. Credentials are scrubbed first.
Every credential value from the request's headers (`Authorization`,
`x-api-key`, ...) and its query string is replaced wherever it appears,
including in an error message that echoes the key. The value of any JSON
key such as `api_key` or `password` is replaced too. Headers are never
logged. When `cosmos-llm-observe` is loaded, the bodies also pass through
its `Redactor`, which catches secret shapes, emails and card numbers.
Streamed responses log only their status.

## API Reference

### Client Methods

#### `new(provider, options = {})`

Creates a new LLM client for the specified provider.

**Parameters:**
- `provider` (Symbol) - Provider name (`:openai`, `:anthropic`, etc.)
- `options` (Hash) - Configuration options
  - `:model` - Default model to use
  - `:api_key` - API key for authentication
  - Other provider-specific options

**Returns:** `Cosmos::Llm::Client` instance

#### `complete(text, opts = {})`

Performs a simple text completion with minimal configuration.

**Parameters:**
- `text` (String) - Input text to complete
- `opts` (Hash) - Additional options (reserved for future use)

**Returns:** String with the completion text

**Note:** The older method name `quick_complete` is still supported as an alias for backward compatibility.

**Example:**
```ruby
client = Cosmos::Llm.new(:openai, model: 'gpt-4')
response = client.complete('Explain quantum computing in one sentence')
puts response
```

#### `completion(params = {})`

Performs a completion request with full control over parameters.

**Parameters:**
- `params` (Hash) - Completion parameters
  - `:model` - Model to use (overrides default)
  - `:messages` - Array of message hashes with `:role` and `:content`
  - `:temperature` - Sampling temperature (0.0-2.0)
  - `:max_tokens` - Maximum tokens to generate
  - Other provider-specific parameters

**Returns:** Response object with completion data

**Example:**
```ruby
response = client.completion(
  messages: [
    { role: 'system', content: 'You are a helpful coding assistant.' },
    { role: 'user', content: 'Write a Ruby method to reverse a string' }
  ],
  temperature: 0.7,
  max_tokens: 500
)
```

#### `chat(params = {})`

Alias for `completion` - performs a chat completion request.

#### `stream(params = {}, &block)`

Performs a streaming completion request, yielding chunks as they arrive.

**Parameters:**
- `params` (Hash) - Same as `completion`
- `block` - Block to process each chunk

**Example:**
```ruby
client.stream(messages: [{ role: 'user', content: 'Write a story' }]) do |chunk|
  content = chunk.dig('choices', 0, 'delta', 'content')
  print content if content
end
```

#### `embed(params = {})`

Generates embeddings for the given text.

**Parameters:**
- `params` (Hash) - Embedding parameters
  - `:model` - Embedding model to use
  - `:input` - Text or array of texts to embed

**Returns:** Response object with embedding vectors

**Example:**
```ruby
response = client.embed(
  model: 'text-embedding-ada-002',
  input: ['First text', 'Second text']
)

embeddings = response.data.map(&:embedding)
```


## CLI Tool

Cosmos-LLM includes a command-line tool (`cllm`) for quick interactions:

```bash
# One-shot completion
$ cllm prompt "What is Ruby?" -m gpt-3.5-turbo

# Interactive chat
$ cllm chat -m gpt-4

# List available models
$ cllm models

# Manage conversations
$ cllm conversations
```

## Advanced Usage

### Fluent API with Method Chaining

```ruby
client = Cosmos::Llm.new(:openai, model: 'gpt-3.5-turbo')

# Chain configuration methods for cleaner code
result = client
  .with_model('gpt-4')
  .with_temperature(0.7)
  .with_max_tokens(500)
  .complete('Write a haiku about Ruby')

puts result
```

### Response Helpers

Extract information from responses easily:

```ruby
require 'cosmos-llm'

response = client.chat(messages: [{ role: 'user', content: 'Hello!' }])

# Extract content directly
content = Cosmos::Llm::ResponseHelpers.extract_content(response)

# Get token usage
tokens = Cosmos::Llm::ResponseHelpers.token_usage(response)
puts "Used #{tokens[:total_tokens]} tokens"

# Check why the response finished
reason = Cosmos::Llm::ResponseHelpers.finish_reason(response)
puts "Finished: #{reason}"

# Normalized usage: the same fields for every provider
usage = response.usage            # => Cosmos::Llm::Usage
usage.prompt_tokens               # includes cached input, Anthropic too
usage.cache_read_tokens           # nil when the provider did not say
usage.cost                        # what the provider says it charged, or nil

# Estimate a cost from your own prices (USD per million tokens).
# nil when the price or the counts are unknown, never 0.
cost = usage.estimate_cost(input: 3.0, output: 15.0, cache_read: 0.3)
puts "Estimated cost: $#{cost.total}" if cost

# Or from the model registry's list prices
cost = Cosmos::Llm::Cost.for_model(usage, 'claude-sonnet-4-5')
chat.cost                         # each reply priced at the model that wrote it
```

### Model Registry

Context windows, output caps, capabilities and prices for about a thousand
models, from a snapshot built from [models.dev](https://models.dev). The
snapshot lives in the Rust crate (`lib/rust/cosmos-llm-rust/data/models.json`)
so both clients read the same file; `rake models:refresh` rebuilds it.

The packaged gem carries a copy of the snapshot and of the provider error
pattern table (`data/provider_error_patterns.json`, used by
`Cosmos::Llm::Failure`) in its own `data/`. `rake build` (and so `rake
release`) first runs `rake data:sync`, which copies both files in from the
crate; the copies are git-ignored, and a plain `gem build` without them fails.
At runtime the crate's files win when they exist (a checkout of the
repository) and the gem's copies are read otherwise (`Cosmos::Llm::DataFiles`).

```ruby
registry = Cosmos::Llm.model_registry
info = registry.find('claude-sonnet-4-5')          # also dated ids and aliases
info.context_window                                 # => 200000
info.supports?(:tools)                              # => true
registry.find('claude-sonnet-4-5', provider: :openrouter).id # => "anthropic/claude-sonnet-4.5"
client.model_info                                   # the client's model on its provider

registry.price('my-model', provider: :openai, input: 1.0, output: 2.0)
registry.register(id: 'llama3', context_window: 8192) # a local model, any provider
registry.refresh!(providers: [:openai])             # merge the live model list
```

Entries in `~/.config/cosmos-llm/models.json` (or the file named by
`CLLM_MODELS_FILE`) are laid over the snapshot: `{"models": [{"id": "gpt-4o",
"provider": "openai", "context_window": 64000}]}`. Only the fields given change.

### Media Generation

`Cosmos::Llm::Media` holds the data for async image and video generation,
shared with the Rust client: what a model accepts (`MediaCapability`, also
`ModelInfo#media`), jobs, failures that say what to do next, and prompt
templates.

```ruby
cap = Cosmos::Llm::Media::MediaCapability.new(kind: :video, supported_durations: [5, 10],
                                              supported_resolutions: %w[480p 720p 1080p])
snapped = Cosmos::Llm::Media::MediaRequest.new(model: 'wan-2.5', kind: :video, prompt: 'A heron',
                                               duration_s: 7, size: '1280x720').snap(cap)
snapped.request.duration_s               # => 5
snapped.request.resolution               # => "720p"
snapped.adjustments.map(&:to_s).first    # => "duration_s: 7 -> 5 (nearest_allowed)"
```

`snap` is pure and reports every change, so a caller can tell the user they
got 5 seconds, not 7. A `MediaError` has a stable `code`, a `subject`, and
`retryable` and `next_step` (`revise_request`, `switch_model`,
`open_settings`, `add_credit`, `confirm_paid_resubmission`, `retry_later`,
`contact_support`) that are nil unless something proves them.

`require 'cosmos/llm/media/client'` adds `MediaClient`, which drives any
object with the `JobBackend` methods (`submit`, `poll`, `cancel`,
`download`): it submits once and never retries a submit (it may have been
billed), reports progress before the first poll, follows `Retry-After`,
stops at a ceiling with an error naming the elapsed time, last status and
the setting to raise, and sends credentials only to the provider's own
origin. `FakeJobBackend` (`cosmos/llm/media/fake_job_backend`) scripts one
for tests. There is no real provider backend in Ruby yet.

```ruby
client = Cosmos::Llm::Media::MediaClient.new(backend)
sub = client.submit(request, capability: info.media)
options = Cosmos::Llm::Media::WaitOptions.new(ceiling_ms: 30 * 60 * 1000, setting: 'media.poll_ceiling_ms')
job = client.wait(sub.job, options) { |progress| warn progress.line }
files = client.download_all(job)
```

`PromptTemplate` reads curated prompts with inline slots
(`{argument name="subject" default="red fox"}`) and license attribution;
`Media.load_templates(root)` loads `<root>/{image,video}/*.json` and reports
each rejected file with its reason.

### Provider Utilities

Discover and compare providers:

```ruby
# Find which provider supports a model
provider = Cosmos::Llm::ProviderUtilities.provider_for_model('gpt-4')
# => :openai

# List all available providers
providers = Cosmos::Llm::ProviderUtilities.available_providers
# => [:openai, :anthropic, :google, ...]

# Check provider capabilities
Cosmos::Llm::ProviderUtilities.supports_capability?(:openai, :streaming)
# => true

# Get all provider info
info = Cosmos::Llm::ProviderUtilities.all_provider_info
```

### Fallback Chains for Resilience

Create robust systems with automatic fallback:

```ruby
# Execute with fallback providers
result = Cosmos::Llm::ProviderUtilities.complete_with_fallback(
  'What is Ruby?',
  providers: [:openai, :anthropic, :google],
  model_map: {
    openai: 'gpt-4',
    anthropic: 'claude-3-opus-20240229',
    google: 'gemini-pro'
  }
)

puts result
```

### Global Convenience Functions

Quick access without module qualification:

```ruby
require 'cosmos-llm'

# Quick client creation
client = CLLM(:openai, model: 'gpt-4')

# One-liner completions
result = LlmComplete('Hello!', model: 'gpt-4')

# Configure globally
LlmConfigure do |config|
  config.openai.api_key = 'sk-...'
end

# List models
models = LlmModels(:openai)
```

### Custom Timeout

```ruby
client = Cosmos::Llm.new(
  :openai,
  model: 'gpt-4',
  timeout: 120  # 2 minutes
)
```

### Provider-Specific Options

Some providers support additional options:

```ruby
# Azure OpenAI with custom endpoint
client = Cosmos::Llm.new(
  :azureopenai,
  api_key: 'your-key',
  endpoint: 'https://your-resource.openai.azure.com',
  api_version: '2024-02-15-preview'
)
```

### Model Discovery

```ruby
# Get list of available models for a provider
models = Cosmos::Llm.models(:openai)
puts models.inspect

# Or using provider utilities
models = Cosmos::Llm::ProviderUtilities.models_for_provider(:anthropic)
```

### Cloning Clients with Different Settings

```ruby
base_client = Cosmos::Llm.new(:openai, model: 'gpt-3.5-turbo')

# Create variant clients for different use cases
fast_client = base_client.clone_with(model: 'gpt-3.5-turbo')
powerful_client = base_client.clone_with(model: 'gpt-4')

# Use them for different tasks
summary = fast_client.complete('Summarize: ...')
analysis = powerful_client.complete('Analyze in depth: ...')
```

## Practical Examples

### Building a Simple Chatbot

```ruby
require 'cosmos-llm'

client = Cosmos::Llm.new(:openai, model: 'gpt-4')
conversation = [{ role: 'system', content: 'You are a helpful assistant.' }]

loop do
  print "You: "
  user_input = gets.chomp
  break if user_input.downcase == 'exit'

  conversation << { role: 'user', content: user_input }

  response = client.chat(messages: conversation)
  assistant_message = Cosmos::Llm::ResponseHelpers.extract_content(response)

  conversation << { role: 'assistant', content: assistant_message }
  puts "Assistant: #{assistant_message}"
end
```

### Multi-Provider Text Analysis

```ruby
require 'cosmos-llm'

text = "Ruby is a dynamic, open source programming language with a focus on simplicity and productivity."

providers = {
  openai: 'gpt-4',
  anthropic: 'claude-3-opus-20240229',
  google: 'gemini-pro'
}

results = providers.map do |provider, model|
  client = Cosmos::Llm.new(provider, model: model)
  response = client.complete("Summarize this in 5 words: #{text}")

  { provider: provider, model: model, summary: response }
end

results.each do |result|
  puts "#{result[:provider]} (#{result[:model]}): #{result[:summary]}"
end
```

### Batch Processing with Progress Tracking

```ruby
require 'cosmos-llm'

client = Cosmos::Llm.new(:openai, model: 'gpt-3.5-turbo')

texts = [
  "Ruby is elegant",
  "Python is versatile",
  "JavaScript is ubiquitous"
]

results = texts.map.with_index do |text, i|
  puts "Processing #{i + 1}/#{texts.length}..."

  response = client.chat(
    messages: [{ role: 'user', content: "Expand on: #{text}" }]
  )

  content = Cosmos::Llm::ResponseHelpers.extract_content(response)
  tokens = Cosmos::Llm::ResponseHelpers.token_usage(response)

  {
    input: text,
    output: content,
    tokens: tokens[:total_tokens]
  }
end

total_tokens = results.sum { |r| r[:tokens] }
puts "\nProcessed #{results.length} texts using #{total_tokens} tokens"
```

### Sentiment Analysis with Error Handling

```ruby
require 'cosmos-llm'

def analyze_sentiment(text)
  client = Cosmos::Llm.new(:openai, model: 'gpt-4')

  prompt = <<~PROMPT
    Analyze the sentiment of this text and respond with only one word:
    positive, negative, or neutral.

    Text: #{text}
  PROMPT

  response = client.complete(prompt)
  response.strip.downcase
rescue Cosmos::Llm::RateLimitError => e
  puts "Rate limited, waiting..."
  sleep 5
  retry
rescue Cosmos::Llm::APIError => e
  puts "API error: #{e.message}"
  'unknown'
end

texts = [
  "I love this product!",
  "This is terrible.",
  "It's okay, I guess."
]

texts.each do |text|
  sentiment = analyze_sentiment(text)
  puts "\"#{text}\" -> #{sentiment}"
end
```

### Code Generation Assistant

```ruby
require 'cosmos-llm'

client = Cosmos::Llm.new(:openai, model: 'gpt-4')

def generate_code(description)
  prompt = <<~PROMPT
    Generate Ruby code for: #{description}

    Provide only the code, no explanations.
  PROMPT

  client
    .with_temperature(0.3)  # Lower temperature for more deterministic code
    .with_max_tokens(500)
    .complete(prompt)
end

# Example usage
code = generate_code("a method that reverses a string")
puts code
```

### Streaming Real-Time Translation

```ruby
require 'cosmos-llm'

client = Cosmos::Llm.new(:openai, model: 'gpt-4')

def translate_streaming(text, target_language)
  messages = [{
    role: 'user',
    content: "Translate to #{target_language}: #{text}"
  }]

  print "Translation: "
  client.stream(messages: messages) do |chunk|
    content = chunk.dig('choices', 0, 'delta', 'content')
    print content if content
  end
  puts
end

translate_streaming("Hello, how are you?", "Spanish")
translate_streaming("The weather is nice today.", "French")
```

## Testing Code That Uses It

`cosmos/llm/test_helper` scripts what the model replies, so your tests run the
real client, tool loop and streaming with no API key, HTTP fixture or network.
The `:scripted` provider answers each request with the next reply in the
script.

```ruby
require 'cosmos/llm/test_helper'

class WeatherAgentTest < Minitest::Test
  include Cosmos::Llm::TestHelper

  def test_answers_from_the_tool
    script = stub_replies tool_call(:weather, city: 'Berlin'), 'It is sunny.'

    result = Cosmos::Llm::Tool::Loop.run(client: Cosmos::Llm.new(:openai, model: 'gpt-4o'),
                                         tools: [weather_tool], user: 'Weather in Berlin?')

    assert_equal 'It is sunny.', result[:text]
    assert_equal 2, script.requests.size # each request, as a CompletionRequest
  end
end
```

While replies are stubbed, every provider slug builds the scripted provider, so
code that makes its own client is covered too (`intercept: false` leaves the
other providers alone, and only `Cosmos::Llm.new(:scripted)` answers). Without
a block the stub lasts until the test ends or `clear_replies`. With a block it
lasts for the block, and replies left unused raise an error.

A reply can be:

- a String, or `reply(*parts, finish_reason:, usage:)` whose parts are text,
  `tool_call(:name, **args)`, `thinking('...', signature:)` and a
  `usage(prompt_tokens:, completion_tokens:, cost:, ...)`. Tool calls get the
  ids `call_1`, `call_2`, ... A reply without a usage reports an estimate
  (four characters a token); `stub_replies(..., cost: 0.01)` sets the
  charged cost of each.
- `error(Cosmos::Llm::RateLimitError)`, any error class or exception, or a
  failure category: `error(:context_length)` raises the error that
  `Cosmos::Llm::Failure.classify_error` reads back as that category.
  `error(:server, after: 'Partial answer')` fails mid-stream, after that text.
  A rate limit, server or connection error before anything streamed is retried
  under the client's retry policy, each retry taking the next reply, as the
  HTTP transport would retry it (`max_retries: 0` turns this off).
- `chunks(*stream_chunks)`: `StreamChunk`s streamed exactly as given.

Streamed replies are cut into chunks word by word (`chunking: :whole`,
`:per_character` or a character count to change that; tool-call arguments are
cut the same way), and add up to the same message a non-streamed request
returns. `interval: 0.1` waits before each chunk, so a test can cancel a reply
halfway. A request after the last reply raises
`Cosmos::Llm::Scripted::ExhaustedError`; the last reply is never repeated.

Outside a test, build the script yourself:

```ruby
script = Cosmos::Llm::Scripted::Script.new('Hello', chunking: :per_character)
client = Cosmos::Llm.new(:scripted, script: script)
```

`script.to_h` and `Script.from_h` read and write a script as JSON, if you
would rather keep one in a file.

## Acknowledgements

Thank you to the lite-llm and llm.datasette.io projects for their hard work, which was invaluable to this project. The cllm command line tool is patterned after the llm tool, though not as full-featured (yet).

The streaming jsonl code is from the ruby-openai repo; many thanks for their hard work.

## Contributing

Bug reports and pull requests are welcome on GitHub at https://github.com/cosmos-llm/cosmos-llm-ruby.

## License

The gem is available as open source under the terms of the [MIT License](https://opensource.org/licenses/MIT).
