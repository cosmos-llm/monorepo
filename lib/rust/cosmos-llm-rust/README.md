# cosmos-llm

A unified Rust client for multiple LLM providers. Part of the [Cosmos-LLM](https://github.com/cosmos-llm) monorepo.

## Supported providers

| Name | Completion | Tools | Streaming | Models |
|---|---|---|---|---|
| `openai` | ✓ | ✓ | ✓ | ✓ |
| `anthropic` | ✓ | ✓ | ✓ | ✓ (static list) |
| `openrouter` | ✓ | ✓ | ✓ | ✓ |
| `isoquant` | ✓ | ✓ | ✓ | ✓ |
| `cloudflare` | ✓ | ✓ | ✓ | — |

`Client::can_stream()` reports whether the active provider implements
streaming.

`cloudflare` (alias `workers_ai`) speaks Workers AI's OpenAI-compatible
endpoint for `@cf/...` chat models. It needs `CLOUDFLARE_ACCOUNT_ID` and
`CLOUDFLARE_API_TOKEN`.

## Typed extraction (Cloudflare Clairic)

Clairic is not a chat model. It reads a text `state` (or images, or PDFs)
and returns one typed value per field, or `null` when the input does not say:

```rust
use cosmos_llm::{Client, ExtractionRequest, FieldSpec, FieldType};
use serde_json::json;

#[tokio::main]
async fn main() -> Result<(), cosmos_llm::CosmosError> {
    let client = Client::new("cloudflare", std::env::var("CLOUDFLARE_API_TOKEN").unwrap())?;
    let req = ExtractionRequest::new("Acme invoice. Total due: $1,234.50 by March 3.")
        .field("total", FieldSpec::new(FieldType::Number).with("decimals", json!(2)))
        .field("due", FieldSpec::new(FieldType::Date))
        .with_reference_date("2026-01-01");

    let x = client.extract(req).await?;
    println!("{:?}", x.get("total"));           // Some(Number(1234.5))
    println!("{:?}", x.answer("due").unwrap().guess);
    Ok(())
}
```

Field options go to Cloudflare as given. Everything else the model returns
for an answer (`p_null`, estimate quantiles, ...) is in `answer.rest`.
Egress policies see the request as `EgressRoute::Extraction`. Other
providers return `CosmosError::InvalidRequest` from `extract`.

## Installation

```toml
[dependencies]
cosmos-llm = "0.1"
```

## Usage

```rust
use cosmos_llm::{Client, Message, CompletionRequest};

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    // API key from env: OPENAI_API_KEY or CLLM__OPENAI__API_KEY
    let client = Client::new("openai", std::env::var("OPENAI_API_KEY")?)?
        .with_model("gpt-4o");

    // One-shot completion
    let text = client.complete("What is the capital of France?").await?;
    println!("{text}");

    // Full chat with system message
    let req = CompletionRequest::new(
        "gpt-4o",
        vec![
            Message::system("You are a concise assistant."),
            Message::user("Name three planets."),
        ],
    )
    .with_temperature(0.5)
    .with_max_tokens(256);

    let resp = client.chat(req).await?;
    println!("{}", resp.text());

    Ok(())
}
```

## Streaming

`Client::stream` returns a `Stream` of `StreamChunk`s as the model generates
them:

```rust
use cosmos_llm::Client;
use futures_util::StreamExt;
use std::io::Write;

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let client = Client::new("openai", std::env::var("OPENAI_API_KEY")?)?
        .with_model("gpt-4o");

    let mut stream = client.stream("Write a haiku about Rust").await?;
    while let Some(chunk) = stream.next().await {
        print!("{}", chunk?.delta);
        std::io::stdout().flush()?;
    }

    Ok(())
}
```

Use `Client::stream_completion` for full control over the request, and
`StreamAccumulator` to fold the chunks back into a `CompletionResponse` — the
same shape a non-streaming call returns, complete with assembled tool calls and
token usage:

```rust
use cosmos_llm::{Client, CompletionRequest, Message, StreamAccumulator};
use futures_util::StreamExt;

async fn run(client: Client) -> Result<(), Box<dyn std::error::Error>> {
    let req = CompletionRequest::new("gpt-4o", vec![Message::user("Hi")]);
    let mut stream = client.stream_completion(req).await?;
    let mut acc = StreamAccumulator::new();

    while let Some(chunk) = stream.next().await {
        let chunk = chunk?;
        print!("{}", chunk.delta);
        acc.push(&chunk);
    }

    let response = acc.into_response();
    println!("{:?}", response.usage);
    Ok(())
}
```

`Client::stream_to_completion` wraps that loop: it hands each chunk to a
callback for live output and returns the assembled response.

Streamed tool calls arrive as `ToolCallDelta` fragments, since providers send
tool arguments as partial JSON text. The accumulator reassembles them, so a
tool-calling loop written against `CompletionResponse` works unchanged with
either mode.

See `examples/streaming.rs` for a runnable version:

```
OPENAI_API_KEY=sk-... cargo run --example streaming
```

## Messages and content blocks

A `Message` is a `Role` plus a list of `ContentBlock`s. `Message::user("hi")`
makes one text block; `msg.text()` joins the text back. Images, thinking, tool
calls and tool results are other blocks, and a response keeps all of them in
order, so `response.to_assistant_message()` replays a turn exactly as the model
produced it.

```rust
use cosmos_llm::{ContentBlock, Message};

let msg = Message::user_blocks(vec![
    ContentBlock::text("What is in this screenshot?"),
    ContentBlock::image_base64("image/png", std::fs::read("shot.png")?),
]);
```

| Block | Anthropic | OpenAI | OpenRouter |
|---|---|---|---|
| `Text` | `text` | string / `text` part | same as OpenAI |
| `Image` | `image` (base64 or url) | `image_url` part | same as OpenAI |
| `Thinking` | `thinking` + `signature` (unsigned dropped) | dropped | `reasoning_details` |
| `RedactedThinking` | `redacted_thinking` | dropped | `reasoning_details` |
| `ToolUse` | `tool_use` | `tool_calls[]` | same as OpenAI |
| `ToolResult` | `tool_result` in a user turn | `role: tool`, text only; images follow as a user message | same as OpenAI |

## Reasoning

```rust
use cosmos_llm::{CompletionRequest, Message, Reasoning, ReasoningEffort};

let req = CompletionRequest::new("claude-sonnet-4-6", vec![Message::user("Plan it")])
    .with_reasoning(Reasoning::effort(ReasoningEffort::High));
```

On Anthropic this sets `thinking.budget_tokens` (minimal 1k, low 2k, medium
8k, high 24k), raises `max_tokens` above it and drops `temperature`/`top_p`.
Streamed reasoning arrives as `StreamChunk::thinking`; the accumulator turns it
into signed `Thinking` blocks that are replayed with the tool results.
`Usage::reasoning_tokens` is a subset of `completion_tokens`.

## Prompt caching

`apply_default_cache_breakpoints(&mut req)` marks the tool list, the system
prompt and the two newest messages (Anthropic allows four). Call it each turn so
the last two move forward. `Usage::cache_read_tokens` / `cache_write_tokens`
report the result; `prompt_tokens` includes both. OpenAI caches prefixes by
itself and never receives the markers.

## Cancellation

```rust
use cosmos_llm::{CancellationToken, CompletionRequest, Message};

let token = CancellationToken::new();
let req = CompletionRequest::new("gpt-4o", vec![Message::user("hi")])
    .with_cancel(token.clone());
// Elsewhere: token.cancel();  the call returns CosmosError::Cancelled.
```

The token is honoured by `Client`, not by a bare `Provider`. A cancel drops the
HTTP request, never starts another retry attempt, and ends a stream with one
`Err(Cancelled)`.

## Model metadata

`client.model_info("claude-sonnet-4-6").await` returns a `ModelInfo`: context
window, output cap, capability flags and prices. `Client::known_model_info` is
the same lookup without the network. Register local or proxied models with
`Client::with_model_info`. The built-in table (`models.trongo`) is a starting
point and drifts; unknown models come back with `None` limits.
`modalities` says what a model takes and makes, and `media` holds a media
model's `MediaCapability`.

## Media generation

The `media` module holds the IRs for image and video generation, and the
`media` feature adds the runtime. `MediaRequest::snap` clamps a request to
what a model accepts (a 7-second request against `[5, 10]` becomes 5) and
reports each change. `MediaClient` over a `JobBackend` submits once, polls
until done (following `Retry-After`, up to a ceiling whose timeout error
names the setting to raise), and downloads, sending credentials only to the
provider's own origin. Failures are `MediaError`s with a `next_step`
(`revise_request`, `switch_model`, `open_settings`, `add_credit`,
`confirm_paid_resubmission`, `retry_later`, `contact_support`), absent when
nothing proves one. `FakeJobBackend` is a scripted backend for tests;
`OpenRouterVideoBackend` (feature `media-openrouter`) is a real one.

## Model health

`ModelHealth` is the dynamic half: an in-memory map of models marked
degraded, each `HealthMark` carrying a reason, a source (`conformance`,
`failure`, `manual`) and an expiry, 24 hours by default. An expired mark is
gone on the next read. Fallback routing asks `first_healthy(&candidates)`
before picking a model.

```rust
use cosmos_llm::{classify_error, health::DEFAULT_HEALTH_TTL, ModelHealth};

let health = ModelHealth::new();             // or .with_clock(|| ms) in tests
if let Err(e) = &result {
    // Only failures about the model or its provider mark it: server, rate
    // limit, timeout, network, model not found, empty or unreadable output.
    health.mark_failure(model, classify_error(e).category, DEFAULT_HEALTH_TTL);
}
let model = health.first_healthy(&["primary", "fallback"]);
```

Marks are plain serde data, so `health.marks()` can be saved and
`health.load(saved)` restores the live ones. Conformance runs in
`cosmos-llm-predict` write marks with `record_health`.

## TrongoScript

With the default `trongo` feature, `from_trongo` and `to_trongo` read and write
the IR types (`Message`, `ModelInfo`, ...) as TrongoScript data. Golden files in
both forms live in `tests/golden/`.

## Configuration

### Programmatic

```rust
use cosmos_llm::{Client, Config};

let mut config = Config::new();
config.set_api_key("anthropic", "sk-ant-...");
config.set_model("anthropic", "claude-3-5-sonnet-20241022");
config.set_default_provider("anthropic");

let client = Client::from_config(config, "anthropic")?;
```

### Environment variables

```bash
export CLLM__OPENAI__API_KEY=sk-...
export CLLM__ANTHROPIC__API_KEY=sk-ant-...
export CLLM__OPENROUTER__API_KEY=sk-or-...
export CLLM__ISOQUANT__API_KEY=...
export CLLM__OPENAI__MODEL=gpt-4o
```

Each provider also accepts its conventional variable — `OPENAI_API_KEY`,
`ANTHROPIC_API_KEY`, `OPENROUTER_API_KEY`, `ISOQUANT_API_KEY`.

### Custom endpoints

Every provider's API root can be overridden, either per-client or by
environment variable. The provider name still selects the wire format, so any
OpenAI-compatible server works through the `openai` provider:

```rust
use cosmos_llm::Client;

// A local vLLM or llama.cpp server speaking the OpenAI protocol.
let client = Client::new_with_base_url(
    "openai",
    "not-checked-locally",
    "http://localhost:8000/v1",
)?
.with_model("meta-llama/Llama-3-8b");
```

```bash
export OPENAI_BASE_URL=http://localhost:8000/v1
# or: export CLLM__OPENAI__BASE_URL=http://localhost:8000/v1
```

An explicit `with_base_url` call takes precedence over the environment. At the
provider level, `OpenAiProvider::with_base_url` (and the equivalent on the
other two) does the same thing, and `Client::with_provider_at` switches an
existing client to a provider at a custom root.

### Reusing opencode credentials

If you already authenticated providers with `opencode auth login`, those keys
can be loaded from `~/.local/share/opencode/auth.json` instead of being
re-exported:

```rust
use cosmos_llm::{Client, Config};

let mut config = Config::new();
let loaded = config.load_opencode_auth()?;   // -> ["openrouter"]

let client = Client::from_config(config, "openrouter")?
    .with_model("anthropic/claude-3.5-sonnet");
```

This is opt-in; `Config::new()` never reads the file. Keys already set — from
the environment or `set_api_key` — take precedence and are not overwritten.
Only `api`-type entries are used; opencode's OAuth credentials are skipped
because it refreshes those itself. A missing file is not an error. Use
`load_opencode_auth_from(path)` to read a specific file.

### Egress policy

An `EgressPolicy` limits where a client may send requests. The client checks it
before every completion, stream and model listing; a denied request fails with
`CosmosError::EgressDenied { provider, reason }` and nothing is sent.

```rust
use cosmos_llm::{Client, EgressPolicy, EgressRoute};

let client = Client::new("openai", api_key)?
    .with_egress_policy(
        EgressPolicy::allowlist()
            .allow_base_url("https://api.openai.com/v1")
            .allow_model("gpt-4o")
            .deny_route(EgressRoute::Models),
    );
```

The mode is `enabled` (the default: everything allowed), `disabled` (nothing
allowed) or `allowlist`. In allowlist mode a request must use a listed route,
a listed base URL and, when it names one, a listed model; empty lists allow
nothing. Base URLs are compared after stripping the fragment, query and
trailing slashes, so `https://api.example.com/v1/?x=1#a` matches
`https://api.example.com/v1`. The policy is plain serde data
(`{"mode": "allowlist", "base_urls": [...], "models": [...], "deny_routes":
["models"]}`), so it loads from JSON or TrongoScript, and `Config` carries one
for `Client::from_config`.

## OpenRouter

OpenRouter namespaces models by vendor and exposes an OpenAI-compatible API:

```rust
use cosmos_llm::Client;

let client = Client::new("openrouter", std::env::var("OPENROUTER_API_KEY")?)?
    .with_model("anthropic/claude-3.5-sonnet");

let text = client.complete("What is the capital of France?").await?;
```

To appear on OpenRouter's public leaderboards, set the optional attribution
headers via the provider builder or the `OPENROUTER_REFERER` / `OPENROUTER_TITLE`
environment variables:

```rust
use cosmos_llm::providers::openrouter::OpenRouterProvider;

let provider = OpenRouterProvider::new(None)
    .with_referer("https://example.com")
    .with_title("my-app");
```

## Development Setup

This project uses [devenv](https://devenv.sh/) for reproducible environments.

### Prerequisites

- [Nix](https://nixos.org/download.html)
- [devenv](https://devenv.sh/getting-started/)

### Getting started

```bash
git clone <repo>
cd cosmos-llm-rust
devenv shell

cargo test
cargo doc --no-deps --open
```

### Building a static release binary

```bash
cargo br   # alias for: cargo zigbuild --release --target x86_64-unknown-linux-musl
```

## License

MIT
