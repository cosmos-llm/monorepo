# cosmos-llm-context

A DSL for building structured agentic LLM contexts.

It mirrors the Ruby `cosmos-llm-ruby-context` gem. Assemble ordered blocks and an
optional [`cosmos-llm-virtual-filesystem`](https://docs.rs/cosmos-llm-virtual-filesystem)
of sandboxed files, then render them for different providers.

## Quick start

```rust
use cosmos_llm_context::{ContextBuilder, RenderFormat};

let ctx = ContextBuilder::new()
    .block("system", "You are a helpful assistant", Default::default())
    .block("user", "What is Rust?", Default::default())
    .render(RenderFormat::Default);

assert!(ctx.contains("You are a helpful assistant"));
```

## Prompt plans

The system prompt is a `PromptPlan` of typed sections.
`PromptPlan::prepare(&RunProfile)` drops the sections a run does not get (no
tool guidance without tools) and sorts the rest into cache order: head, static,
session, conversation, turn, tail.

- `PromptPlan::digest` hashes the prompt and each section. `PlanDigest::diff`
  says why a cached prefix stopped matching and which sections changed, and
  `PlanDigest::attribute` splits token counts across sections by size.
- `IntentSignal`s scan only the user's own words. A `SignalLatch` keeps a fired
  signal on for the rest of the conversation, so a large gated section costs one
  cache miss when it appears and none after.
- A `Catalog` lowers to an index of ids and labels for a run with tools (paired
  with `cosmos-llm-tool`'s `catalog_fetch`), or to its full bodies, cut to a
  byte cap, for a run without.
- Rule packs are reusable rule fragments. `RuleSet::resolve` takes
  `(requires ∪ applies ∪ invariants) − exemptions`, reports missing packs (or
  fails on them in strict mode), and lowers what resolved into one `rule_pack`
  section.

## Features

- `trongo` (default): `from_trongo`/`to_trongo` for the serde IRs such as
  `PromptPlan`. The IR types themselves never depend on it.

## Requirements

Rust 1.75 or later.

## License

MIT. Enterprise support from [Durable Programming](https://durableprogramming.com).
