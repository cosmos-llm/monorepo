# A backend turn as a `LanguageModel`: use an installed CLI for predict calls

**Status:** Done in Rust and Ruby (`harness.rs`, feature `predict`). · **Ruby:** `cosmos-llm-backend` + `cosmos-llm-predict` · **Rust:** `cosmos-llm-backend` (feature `predict`) · **Priority:** P1 · **Size:** M

## What is wrong

`cosmos-llm-predict` reaches models only through `cosmos_llm::Client`
(HTTP providers). `cosmos-llm-backend` can drive Claude Code, Codex,
OpenCode and Gemini CLI, but nothing connects the two. So an app built on
predict signatures can't use the subscription the user already has.

content-pipeline needs this now: its stages are `llm-stage` calls on
predict, OpenRouter ran out of credits mid-run, and the user has four CLIs
installed. Without a shared bridge, every app writes its own.

## Proposal

`HarnessModel { spec, detected, policy: Option<ToolPolicy>, timeout }`
implementing `LanguageModel`, behind a `predict` feature on
`cosmos-llm-backend`. Predict should not depend on the backend crate.

1. **Messages to a turn.** The system message goes through the CLI's own
   system-prompt flag where there is one (`--system-prompt` for Claude
   Code), else at the top of the prompt. Later messages (predict's
   correction turn) are rendered as a transcript. Prompts go by stdin.
2. **Model** comes from `CallOptions::model` (`opus`, `gpt-5.5`, …).
   `extra` keys a CLI can't take are ignored and listed in a debug event,
   not sent. A `reasoning.effort` maps where the spec says how.
3. **Reply** is the final assistant text of the turn. `Usage` comes from
   the turn's usage event; cost is `None` unless the CLI reports one.
4. **Identity** is `backend:<id>`, so cached replies never cross backends.
5. **Errors** map to `PredictError::Model` with a classification predict
   callers can read (`-1035`): not installed, not logged in, usage limit
   or quota → not retryable; crash, timeout, missing result frame →
   retryable.
6. Turns are `isolated` (`-1032`) by default and use `ToolPolicy`
   (`-1031`) when the caller grants tools; no policy means no tools.
7. Concurrency: a semaphore per backend, because some CLIs serialize on
   their own lock files.

## Tests

- Fake CLI (`tests/fake_cli.rs` style): a scripted stream-json reply
  becomes a `Completion` with usage; a non-zero exit becomes a retryable
  error; an auth failure doesn't.
- The correction turn renders both messages in order.
- `identity()` differs per backend; the predict cache keys differ.
- Live (opt-in): one `JsonSchema`-style call through Claude Code returns
  parseable JSON.

## Outcome

- `harness::HarnessModel` generalizes content-pipeline's
  `llm-stage/src/harness.rs`: the system prompt, isolation and tool removal
  are now spec data, not Claude-only flags, so the bridge works for any
  backend whose spec can switch its tools off. Codex cannot, so a no-tools
  call on Codex is refused.
- `Turn::system_prompt` / `Turn::effort` and `{system_prompt}` /
  `{effort}` placeholders; a spec without a rule gets the system prompt at
  the top of the prompt and drops effort (reported via `on_debug`).
- A given policy runs its canary on first use (`trust_policy(true)` skips).
- content-pipeline can drop its own `HarnessModel` for this one. Until it
  does, its turns get `--tools ""` twice (its own rule and the implicit
  empty policy), which Claude Code accepts.
- With no policy the call runs under the empty policy, and that gets a
  canary on first use too: a renamed `--tools` would otherwise hand a
  "tool-less" call every tool.
- Effort is sent only when an `{effort}` rule's capability conditions hold
  for the installed CLI; otherwise it is dropped and reported.
- Ruby: `HarnessModel` is a duck-typed predict client
  (`completion(messages:, model:, reasoning:, ...)`) raising `HarnessError`,
  which answers `retryable?` itself, so the backend gem needs no predict
  dependency. Ruby predict's cache key now includes a client's `identity`.
