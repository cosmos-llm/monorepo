# cosmos-llm-backend

Drive the coding-agent CLI a user already has (Claude Code, Codex, OpenCode,
Gemini CLI) instead of running our own loop.

Each CLI is a `BackendSpec`: plain data, with no `run()` method. One engine
reads every spec the same way, so supporting another CLI means adding data,
not code.

```rust
use cosmos_llm_backend::{plan, DetectOptions, Detector, PlanOptions, Posture, Registry, Turn};

let reg = Registry::builtin();
let detector = Detector::new(DetectOptions::default());
let found = detector.detect(reg.specs()).await;

let claude = reg.get("claude").unwrap();
let detected = found.iter().find(|d| d.id == "claude").unwrap();
let turn = Turn::new("make the tests pass", "/src/app").posture(Posture::Unattended);
let invocation = plan(claude, detected, &turn, &PlanOptions::default())?;
println!("{} {:?}", invocation.program.display(), invocation.args);
```

## Specs

The built-in specs are `data/backends.json` (with a TrongoScript twin,
`data/backends.trongo`). Load more from config with `Registry::load_json` or
`Registry::load_trongo`. Ids must be unique; `Registry::replace` overrides a
built-in on purpose. An entry that fails to parse or validate (say, a stream
format from a newer release) is skipped and reported, and the rest still load.

A spec lists:

- `bins`: the executable, then drop-in forks, searched on `PATH`.
- `version_args`, `auth_probe`, `models` (`static`, or a `command` with a
  fallback list).
- `capabilities_probe`: optional flags to detect, by `help` (the flag appears
  in `help_args` output) or `reject_check` (for hidden flags: pass the flag a
  value nothing accepts, and count it as supported only when the error names
  the flag and is not an "unknown option" complaint).
- `args`: the argument template, as rules with conditions and placeholders.
- `prompt_delivery`: `stdin`, `arg` or `file`, in preference order.
- `stream_format`, `approvals`, `mcp_injection`, `resume`, `env`.

### Argument templates

Rules render in order. A rule is emitted when all of its `when` conditions
hold and every placeholder it names has a value:

```json
{"args": ["--model", "{model}"]}
{"args": ["--add-dir", "{dir}"], "when": [{"type": "capability", "name": "add_dir"}]}
{"args": ["--permission-mode", "bypassPermissions"], "when": [{"type": "unattended"}]}
{"args": ["{prompt}"]}
```

| Placeholder | Value |
|---|---|
| `{model}` | the turn's model, unless absent or `default` |
| `{prompt}` | the prompt, only when delivered as an argument |
| `{prompt_file}` | the prompt file, only when delivered by file |
| `{resume_id}`, `{session_id}` | the session to continue; a new session id |
| `{cwd}` | the working directory |
| `{dir}`, `{image}` | each extra directory or image; the rule repeats |

Conditions are `capability`, `not_capability`, `unattended`, `supervised`,
`resuming` and `fresh`. Substitution is a single pass, so a prompt containing
`{model}` is passed through as is.

## Detection

`Detector::detect` probes every spec in parallel, with a timeout per probe.
A CLI that hangs or crashes comes back unavailable with a diagnostic, and the
others are unaffected. Detection probes the exact executable a run will spawn.
Results are cached by spec, path, size and modification time, so reinstalling
a CLI invalidates its entry. Timeouts are not cached.

## Prompt delivery

The first allowed method that fits is used. An argument must fit the
platform's limits: 128 KiB per argument on Linux, and 32 767 characters for
the whole Windows command line (8 191 through a `.cmd` shim), measured after
quoting. A larger prompt falls through to stdin or a file. Stdin is written in
the background, so a large prompt cannot deadlock against a full stdout pipe.

## Posture

There is no TTY, so an interactive approval prompt would hang. Specs mark
each CLI's "don't ask" flags with the `unattended` condition, and they are
**off by default**. A `Turn` is `Posture::Supervised` unless the caller passes
`Posture::Unattended`.

| `approvals` | Supervised, tools | Supervised, no tools | Unattended |
|---|---|---|---|
| `routed` (ACP) | allowed | allowed | allowed |
| `denies` (Claude Code, Codex, Gemini CLI) | refused | allowed | allowed |
| `none` (OpenCode) | refused | refused | allowed |

`denies` means the CLI's non-interactive mode refuses calls that need
approval on its own; `none` means it may act without asking, or wait on a
prompt. `routed` is for ACP agents (the `acp` feature): their permission
requests come back to our approver.

## Running a turn and normalizing events

`run` plans, spawns and reads a turn, and sends `cosmos_llm_tool::AgentEvent`s
on a channel as they happen, so a frontend that renders our own loop renders
a foreign agent the same way:

```rust
let (tx, mut rx) = tokio::sync::mpsc::channel(64);
let outcome = run(spec, detected, &turn, RunOptions::default(), tx).await?;
// outcome.session_id continues the backend's own session next turn.
```

- `framer::JsonLines` splits stdout into frames. A frame pretty-printed
  across lines is reassembled (up to 256 lines or 128 kB); if that fails,
  each absorbed line is replayed on its own, so a valid frame is never lost.
- One `Normalizer` per stream format: Claude Code stream-json, Codex
  `exec --json`, OpenCode `run --format json`, Gemini CLI stream-json, and
  plain text. ACP (`acp_json_rpc`) is driven by the ACP client below.
- A turn is one model call where the stream shows it (Claude Code messages,
  OpenCode steps), otherwise the backend's whole turn. Tool calls go
  `ToolCallStarted` → `ToolCallArgsDelta`s → `ToolCallReady` → `ToolStarted`
  → `ToolFinished`, carry `ToolOrigin::Backend` with the backend's own tool
  name, and `Usage` comes before the last `TurnFinished`.
- Claude Code frames with a `parent_tool_use_id` belong to a sub-agent and
  are dropped, so its turn ending never ends the parent's. The
  `stop_reason`, which arrives on one of three frames depending on the CLI
  version, is used once.
- Write tools get a `ToolCallTarget` with the file path as soon as its
  closing quote streams in (`cosmos_llm_tool::PartialArgsFieldExtractor`).
- `ToolNameMap` (`data/tool_names.json`) maps backend tool names onto ours
  (`Bash`, `command_execution`, `run_shell_command` → `bash`), as data.
- A process that exits non-zero, or ends without its result frame, gets an
  `Error` event with the tail of its stderr. Cancelling kills the process
  and ends the turn with `TurnStop::Interrupted`.
- `RunOptions::emit_raw` sends frames nothing else carries as
  `AgentEvent::Raw`. They can hold anything the agent printed.

`tests/fixtures/<backend>/*.jsonl` are streams with the events they must
produce next to them. `scripts/record-fixtures.sh` records new streams from
the installed CLIs (it spends tokens); `UPDATE_FIXTURES=1 cargo test --test
fixtures` rewrites the expected events for review.

## ACP agents

With the `acp` feature, any Agent Client Protocol agent is one spec away:

```json
{"id": "my-acp-agent", "bins": ["my-agent"],
 "args": [{"args": ["--acp"]}],
 "prompt_delivery": {"methods": ["protocol"]},
 "stream_format": "acp_json_rpc", "approvals": "routed"}
```

`run` speaks JSON-RPC on the agent's stdin and stdout: `initialize`,
`session/load` (when the turn resumes and the agent can load sessions;
`RunOutcome::resumed` says whether it did) or `session/new`, the model by
`session/set_config_option` with a `session/set_model` fallback, then
`session/prompt` with the text and a `resource_link` per image. Cancelling
sends `session/cancel` and kills the agent if it has not stopped within
`AcpSettings::cancel_grace_ms`.

Permission requests are real approvals:

```rust
let approver = Arc::new(FnApprover::new(|req| {
    if req.hints.destructive { Decision::deny("read-only today") } else { Decision::Allow }
}));
let outcome = run(spec, detected, &turn, RunOptions::default().approver(approver), tx).await?;
for record in &outcome.approvals { println!("{record:?}"); }
```

- Each `session/request_permission` becomes an `ApprovalRequest` with
  `ToolOrigin::Backend`, between the call's `ToolCallReady` and
  `ToolStarted`, with `ApprovalRequested`/`ApprovalResolved` events.
- `acp::choose_option` sends the decision back as one of the agent's
  options: `Allow` as `allow_once`; `AllowAlways` as `approve_for_session`,
  `allow_always` or `allow_once`; `Deny` as `reject_once` or
  `reject_always`; `Abort` cancels the turn. When nothing fits, the run
  fails instead of guessing or hanging.
- `AllowAlways` grants are remembered for the run, so calls they cover are
  answered without asking again.
- With no approver, `Posture::Unattended` allows (`acp::UnattendedApprover`)
  and `Posture::Supervised` denies.
- Every answer is a `PermissionRecord` on `RunOutcome::approvals`.

Every tool row that was shown gets a `ToolFinished`; one the agent never
closes is closed at turn end with `display.host_synthesized`. A silence
watchdog (`AcpSettings::silence_limit_ms`, 10 minutes, reset by every line,
not counting time the approver takes, 0 to disable) and request timeouts
fail the run as retryable, and an agent error is retryable when the
provider-error pattern table calls it transient. The client offers no file
system or terminal methods, and passes no MCP servers yet.

`tests/acp_fake.rs` runs the client against a scripted fake agent: the test
binary itself, started with `FAKE_ACP_SCENARIO` set.

## Features

| Feature | Default | Adds |
|---|---|---|
| `trongo` | yes | `trongo::from_trongo` / `to_trongo`, `Registry::load_trongo` |
| `acp` | no | the ACP client (`acp` module), `RunOptions::approver` and `RunOptions::acp`, `RunOutcome::approvals` |

## License

MIT
