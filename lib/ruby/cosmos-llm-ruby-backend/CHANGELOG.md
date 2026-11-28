# Changelog

## Unreleased

### Backend event normalization (1127)

- `JsonLines` frames a backend's stdout. It reassembles a frame
  pretty-printed across lines (up to 256 lines or 128 kB) and replays the
  absorbed lines one by one when that fails. `JsonPrefix` tells an
  unfinished frame from a broken one, which Ruby's parser does not report.
- One normalizer per stream format: Claude Code stream-json, Codex
  `exec --json`, OpenCode `run --format json`, Gemini CLI stream-json, and
  plain text. A shared emitter keeps the loop's event order. Events are
  Hashes in the Rust `AgentEvent` serde shape, with `origin` naming the
  backend and its own tool name. The new event kinds are `tool_in_flight`,
  `tool_call_target`, `thinking_tokens` and `raw`.
- Claude Code sub-agent frames never end the parent turn, and its
  `stop_reason` is used once, whichever frame carries it.
- `ToolNameMap` maps backend tool names onto ours, as data, from the crate's
  `data/tool_names.json`.
- `PartialArgsFieldExtractor`, a port of the Rust scanner, reports a
  write's path once its closing quote arrives.
- `Runner.run` (`Backend.run`) spawns a turn and streams its events to a
  block or a sink. It supports cancellation through a `CancelToken`. A crash
  or a missing result becomes an `error` event with the stderr tail.
- Tests replay every Rust fixture (`tests/fixtures/<backend>/*.jsonl`)
  against its expected `*.events.json`, whole and byte by byte. They also
  port the crate's framer, scanner and fake-CLI run tests.

### Backend registry and probing (1126)

- New gem, the Ruby half of the Rust crate `cosmos-llm-backend`.
- `BackendSpec` and its parts (`ArgRule`, `Condition`, `AuthProbe`,
  `ModelSource`, `CapabilityProbe`, `PromptDelivery`, `ResumeSpec`,
  `Steering`) in the Rust serde shape. The built-in specs are the crate's
  `data/backends.json`, read through `DataFiles`. `validate` reports the same
  problems, in the same words, as Rust.
- `Registry` refuses duplicate ids, validates specs, and loads user specs
  from JSON. It skips and reports entries it cannot read.
- `Detector` probes every spec in parallel. Each version, auth, help,
  reject-check and model-list probe has its own timeout and runs in its own
  process group. Results are cached by spec, path, size and mtime.
- `Planner.plan` is pure and returns an `Invocation`. The prompt goes by the
  first allowed method that fits the platform's command-line limits.
  `:supervised` is the default posture and keeps the "don't ask" flags off.
- `BackendProcess.spawn` writes the prompt file, spawns the process and
  feeds stdin from a thread. `wait` returns the exit code and the stderr
  tail.
- `Approvals` builds `Cosmos::Llm::ApprovalRequest`s and reads an approver's
  answer as a `Cosmos::Llm::Decision`, for the protocol drivers that will
  route approvals.
- Tests round-trip `data/backends.json` and the crate's `turn`, `detected`
  and `invocation` goldens, plan the golden turn to the golden invocation,
  and port the crate's fake-CLI tests.
