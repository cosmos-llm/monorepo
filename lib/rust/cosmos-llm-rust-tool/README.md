# cosmos-llm-tool

Function-calling layer and preset tools for LLM agents.

It mirrors the Ruby `cosmos-llm-ruby-tool` and `cosmos-llm-ruby-tool-preset`
gems. Define tools with typed parameters, register them in a `Registry`, and run
them through the `Executor`.

```toml
cosmos-llm-tool = { version = "0.1", features = ["webfetch"] }
```

## Quick start

```rust
use cosmos_llm_tool::{ToolDefinition, ParameterType, Executor};
use serde_json::json;

let tool = ToolDefinition::new("greet")
    .description("Greets a user by name")
    .param("name", ParameterType::String, true, "The user's name")
    .handler(|params| {
        let name = params["name"].as_str().unwrap_or("world");
        Ok(json!(format!("Hello, {name}!")))
    });

let result = Executor::execute(&tool, &json!({ "name": "Alice" })).unwrap();
assert_eq!(result, json!("Hello, Alice!"));
```

Most real tools are I/O-bound. Give those an `async_handler` and an optional
`timeout`, and run them with `Executor::execute_async`, or run a whole batch
concurrently with `Executor::execute_all`.

`ToolSpec` is the data-only half of a `ToolDefinition`: the name, description
and parameter schema, without a handler.

## Untrusted content

Every tool that returns external text puts it in an `UntrustedContent`
envelope. `Executor::limit_result` renders it as a block keyed by a fresh nonce,
under a one-line warning, so a model can tell tool output from instructions.

## The agent loop

The `agent` feature adds `AgentLoop`. It streams the model, reports owned
`AgentEvent`s over a bounded channel, and keeps a `Thread` across runs; input
queued during a run is delivered between tool results and the next model call.
It asks an `Approver` before each tool call and stops cleanly on a
`CancellationToken`, leaving a history every provider accepts.

## Features

| Feature | Default | Adds |
|---|---|---|
| `async` | yes | Async handlers, per-tool timeouts, `execute_async`, `execute_all` |
| `catalog` | yes | `preset::catalog_fetch_tool`, over `cosmos-llm-context`'s `Catalog` |
| `trongo` | yes | `from_trongo`/`to_trongo` for the serde IRs |
| `webfetch` | no | The web fetch preset (pulls in an HTTP client) |
| `web-search` | no | `preset::web_search_tool`, the `SearchProvider` trait, and a network-free `FakeSearchProvider` |
| `tavily` | no | `TavilyProvider`, a real search backend |
| `agent` | no | `AgentLoop` (pulls in the `cosmos-llm` client) |

Both web tools check the client crate's `EgressPolicy` (routes `fetch` and
`search`) before any request.

## Requirements

Rust 1.75 or later.

## License

MIT. Enterprise support from [Durable Programming](https://durableprogramming.com).
