# Cosmos LLM — Rust Libraries

Small crates with a layered architecture. The client side builds on `cosmos-llm-virtual-filesystem`; the signature-driven side (signatures, adapters, predictors, evaluation) builds on `cosmos-llm-registry`. Every crate is a library first, and the ones with a natural command line ship it behind a `cli` feature.

## Crates

### `cosmos-llm` — [cosmos-llm-rust](cosmos-llm-rust/)

Async client for OpenAI and Anthropic.

- Chat completions and streaming via `reqwest`
- Model discovery
- `tokio` runtime, `rustls` TLS, no OpenSSL dependency
- `EgressPolicy` (enabled, disabled, or an allowlist of base URLs and models), checked before every request
- Media generation: `MediaCapability` on `ModelInfo`, a pure `MediaRequest::snap` that reports every adjustment, `MediaError` with an optional `next_step`, and prompt templates with slots and attribution. The `media` feature adds `MediaClient` over a `JobBackend` trait (submit once, poll with `Retry-After` up to a ceiling, download with credentials only on the provider's origin) and a network-free `FakeJobBackend`; `media-openrouter` adds a real OpenRouter video backend

```rust
use cosmos_llm::Client;

let client = Client::anthropic(api_key);
let response = client.complete(messages).await?;
```

### `cosmos-llm-context` — [cosmos-llm-rust-context](cosmos-llm-rust-context/)

DSL for composing structured agentic contexts. Integrates with the virtual filesystem for sandboxed file content. The system prompt is a `PromptPlan` of typed sections; `PromptPlan::prepare(&RunProfile)` drops the sections a run does not get (no tool guidance without tools) and sorts the rest into cache order (head, static, session, conversation, turn, tail) before rendering. `PromptPlan::digest` hashes the prompt and each section, `PlanDigest::diff` says why a cached prefix stopped matching and which sections changed, and `PlanDigest::attribute` splits token counts across sections by size for diagnosis. `IntentSignal`s scan only the user's own words, and a `SignalLatch` keeps a fired signal on for the conversation, so a large gated section costs one cache miss when it appears and none after. A `Catalog` lowers to an index of ids and labels for a run with tools (paired with `cosmos-llm-tool`'s `catalog_fetch`), or to its full bodies, cut to a byte cap, for a run without. Rule packs are reusable rule fragments: `RuleSet::resolve` takes `(requires ∪ applies ∪ invariants) − exemptions`, reports missing packs at runtime or fails on them in strict mode, and lowers what resolved into one `rule_pack` section.

### `cosmos-llm-tool` — [cosmos-llm-rust-tool](cosmos-llm-rust-tool/)

Function-calling layer for LLM agents. Optional `webfetch` feature adds web content retrieval. The `agent` feature adds `AgentLoop`: it streams the model, reports owned `AgentEvent`s over a bounded channel, keeps a `Thread` across runs (queued input is delivered between tool results and the next model call), asks an `Approver` before each tool call, and stops cleanly on a `CancellationToken` with a history every provider accepts. `ToolSpec` is the data-only half of a `ToolDefinition`. The `catalog` feature (on by default) adds `preset::catalog_fetch_tool`, which reads a catalog entry by id and checks every id against the catalog's own entry list. Every tool that returns external text puts it in an `UntrustedContent` envelope, which `Executor::limit_result` renders as a block keyed by a fresh nonce under a one-line warning. The `web-search` feature adds `preset::web_search_tool` over a `SearchProvider` trait (with a network-free `FakeSearchProvider`); the `tavily` feature adds `TavilyProvider`. Both web tools check the client crate's `EgressPolicy` (routes `search` and `fetch`) before any request.

```toml
cosmos-llm-tool = { version = "0.1", features = ["webfetch"] }
```

### `cosmos-llm-virtual-filesystem` — [cosmos-llm-rust-virtual-filesystem](cosmos-llm-rust-virtual-filesystem/)

Minimal in-memory virtual filesystem with `serde` serialization. No async, no heavy deps — just `serde` and `thiserror`.

### `cosmos-llm-observe` — [cosmos-llm-observe](cosmos-llm-observe/)

Redaction for logs and traces. `Redactor` replaces secrets and PII with `[REDACTED:<kind>]` using ordered rules from a shared data file (with fixtures), and is idempotent. `PayloadPolicy` passes, masks or drops each tool's payloads, dropping by default. Exporters (JSONL file, in-memory, and a network-free Langfuse mapping behind a host transport) take only redacted batches, give each event a stable hashed id, and report a typed drop reason instead of failing; `Shadow` compares two mappings without double-writing, and `Feedback` turns a rating into a score. The `agent` feature adds `EventRedactor` for `AgentEvent`s, `TraceBuilder`, and a JSONL transcript.

### `cosmos-llm-backend` — [cosmos-llm-backend](cosmos-llm-backend/)

Drives the coding-agent CLI a user already has (Claude Code, Codex, OpenCode, Gemini CLI). Each CLI is a `BackendSpec` of plain data, loaded from built-ins or `.trongo`/JSON config into a `Registry`. `Detector` probes version, auth, optional flags and models in parallel with a timeout per probe, and `plan` builds the command line, sending a prompt too big for the arguments by stdin. The "don't ask" flags are off unless the caller passes `Posture::Unattended`. `run` spawns the turn and normalizes each CLI's stream (Claude Code stream-json, Codex, OpenCode, Gemini CLI, plain text) into `AgentEvent`s, with tool names mapped by a data-driven `ToolNameMap`. The `acp` feature adds a client for any Agent Client Protocol agent over stdio, whose permission requests go to a `cosmos-llm-tool` `Approver`. `run_resumable` continues a backend's stored session only while `ResumeGuard` says it still matches the conversation, and otherwise (or when the backend rejects the resume) starts a new one seeded with the full transcript, once. A `SteerHandle` pushes more user messages into a running turn on backends that keep an input channel open (Claude Code's stream-json stdin, or an ACP request), and says why when it cannot.

### `cosmos-llm-memory` — [cosmos-llm-memory](cosmos-llm-memory/)

Facts that persist across conversations, as markdown files a user can edit. A `MemoryEntry` is one typed fact (`profile`, `user`, `feedback`, `project`, `reference`, `rule`) in `<id>.md`, and `MEMORY.md` is the index: only linked entries are used, so deleting a line turns a fact off and keeps its file. `MemoryStore` has a directory backend and a VFS backend in the same layout Claude Code memory folders use, and `render` gives a `memory` `PromptSection` (profile first, rules last). `MemoryConfig` reads by default and keeps extractors from writing unless `write` is on; `merge_profile` updates profile fields by label. The `extract` feature adds `Extractor`, a `cosmos-llm-predict` signature that proposes or writes entries from a chat turn, with a cap, de-duplication, and a turn key recorded only after success, so a truncated, refused or failed call can be retried.

### `cosmos-llm-retry-policy` — [retry-policy](retry-policy/)

Retry schedules with exponential backoff, jitter, and attempt records. Used by the client's opt-in `Client::with_retry`.

## Signature-driven crates

Ports of the Ruby `signature`, `predict`, and `evaluate` gems, split along their seams. Each owns one trait, and every implementation reachable by name is registered with [`inventory`](https://docs.rs/inventory). Registering under a built-in's name replaces it, so any piece can be swapped without forking the crate that owns it. These are standalone pieces; an orchestrator that wires them together is future work.

| Crate | Owns | Built-ins | CLI |
|---|---|---|---|
| [`cosmos-llm-registry`](cosmos-llm-rust-registry/) | `Plugin`, name resolution, overrides | — | — |
| [`cosmos-llm-signature`](cosmos-llm-rust-signature/) | `Signature`, `FieldCodec` | 6 JSON types | `show`, `schema`, `coerce` |
| [`cosmos-llm-example`](cosmos-llm-rust-example/) | `Example`, `DevsetFormat` | `jsonl`, `json` | `inspect`, `inputs`, `labels`, `split`, `convert` |
| [`cosmos-llm-adapter`](cosmos-llm-rust-adapter/) | `Adapter` | `chat`, `json`, `json_schema` | `format`, `parse` |
| [`cosmos-llm-cache`](cosmos-llm-rust-cache/) | `CacheStore` | `memory`, `disk`, `tiered` | `key`, `get`, `put`, `remove`, `clear`, `stats` |
| [`cosmos-llm-predict`](cosmos-llm-rust-predict/) | `LanguageModel`, `Module` | `cosmos` backend; `predict`, `chain_of_thought` | `run` |
| [`cosmos-llm-evaluate`](cosmos-llm-rust-evaluate/) | `Metric`, `Program` | `exact_match`, `f1`, `contains`, `set_overlap`, `grounded` | `score`, `evidence` |

Every CLI also has `plugins`, which lists registrations, including shadowed ones. The CLIs compose over JSON Lines:

```sh
cosmos-llm-example inputs dev.jsonl -i question \
  | cosmos-llm-predict run 'question -> answer' --jsonl --provider openai --model gpt-5 --cache-dir .cache \
  > preds.jsonl
cosmos-llm-evaluate score dev.jsonl preds.jsonl --metric exact_match --fail-under 0.9
```

To get your own plugins into a CLI, link your plugin crate into a three-line binary that calls the library's `cli::main()`. See the [registry README](cosmos-llm-rust-registry/README.md).

## Dependency graph

```
cosmos-llm-virtual-filesystem
        ↑
cosmos-llm-context
        ↑              ↑
cosmos-llm-tool    cosmos-llm (client) ── retry-policy

cosmos-llm-memory  → context, virtual-filesystem; with `extract`: tool, predict, signature, adapter
```

```
cosmos-llm-registry                    (every crate below depends on it)
cosmos-llm-signature
cosmos-llm-example
cosmos-llm-cache
cosmos-llm-adapter    → signature
cosmos-llm-evaluate   → example
cosmos-llm-predict    → signature, example, adapter, cache, cosmos-llm (optional)
```

## Development

Requires Rust 1.75+.

```sh
cd cosmos-llm-rust
cargo test
cargo test --features webfetch  # for the tool crate

cd ../cosmos-llm-rust-predict
cargo test --all-features       # the signature-driven crates each test this way
```

Release builds use LTO, single codegen unit, and stripped binaries.

## License

MIT. Enterprise support from [Durable Programming](https://durableprogramming.com).
