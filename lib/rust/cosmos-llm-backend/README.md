# cosmos-llm-backend

Drive the coding-agent CLI a user already has (Claude Code, Codex, OpenCode,
Gemini CLI, pi) instead of running our own loop.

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
| `{mcp_arg}`, `{policy_arg}` | each argument of the MCP or tool-policy lowering; the rule repeats |
| `{system_prompt}` | the turn's system prompt, when it fits on the command line |
| `{effort}` | the turn's reasoning effort |

Conditions are `capability`, `not_capability`, `unattended`, `supervised`,
`resuming`, `fresh`, `steering`, `isolated` and `no_tool_bundle`. Substitution is a single pass, so a prompt containing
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
| `routed` (ACP, Codex app-server) | allowed | allowed | allowed |
| `denies` (Claude Code, Codex, Gemini CLI, OpenCode) | refused, unless the turn has a tool policy | allowed | allowed |
| `none` (pi) | refused | refused | allowed |

`denies` means the CLI's non-interactive mode refuses calls that need
approval on its own; `none` means it may act without asking, or wait on a
prompt. `routed` is for ACP agents (the `acp` feature): their permission
requests come back to our approver.

## Tool policies

Between "no tools" and "every tool" is an allowlist: `Turn::tool_policy`
with a `ToolPolicy` of portable grants (`web_search`, `web_fetch`, `read`,
`edit`, `shell` with an optional glob such as `djb-exa *`), everything else
denied. Each spec's `tool_policy` block says how its CLI expresses one:

| Backend | Lowering |
|---|---|
| Claude Code | `--tools` (built-ins offered), `--allowedTools` with `Bash(pattern)`, `--permission-mode dontAsk` |
| Codex | `--search`, `--sandbox read-only`, `approval_policy="never"`; it always reads (read-only shell), so `read` must be granted, and it cannot limit shell to patterns |
| OpenCode | `tools` and `permission` in `OPENCODE_CONFIG_CONTENT`, every built-in tool named, never `ask`; 1.2 has no web search |
| Gemini CLI | a policy-engine TOML file (`deny *`, then allows, `commandPrefix` for shell) passed with `--policy` |

A grant a CLI cannot express exactly is refused at plan time
(`LaunchError::Policy`); nothing is rounded up. A supervised turn with a
policy is accepted by a `denies` backend, and an unattended one is refused,
since the don't-ask flags would override the policy. A supervised turn
without tools gets an empty policy where the CLI can express it, so its
built-in tools are switched off.

These are flags and config keys the CLI is trusted to honor, and a renamed
key fails open. So `plan` refuses a policy (`LaunchError::PolicyUnverified`)
until a canary has passed for it on the installed executable:
`Detector::verify_policy` runs one live, isolated turn that asks the agent
to do what the policy forbids and to use what it grants, then checks the
files left behind and the event stream. Passed checks are cached by spec,
executable path, size and mtime and show up in `Detected::verified_policies`;
a `PolicyCheck` carries the executable's fingerprint, so it can be kept and
applied later with `Detected::with_check`. The canary spends tokens and runs
on demand: `cosmos-llm-backend verify claude --web-search --shell-pattern
'djb-exa *'`, or `scripts/verify-policies.sh` for every installed CLI.
`PlanOptions::allow_unverified_policy` skips the check.

## Isolated turns

`Turn::isolated(true)` runs a turn as a model call rather than in the
user's agent setup:

| Backend | Flags |
|---|---|
| Claude Code | `--setting-sources project`, `--no-session-persistence`, and `--strict-mcp-config` unless the turn hands over MCP servers |
| Codex | `--ignore-user-config` (auth still comes from `CODEX_HOME`), `--ephemeral` |
| Gemini CLI | none: no flag drops user settings or `GEMINI.md`, and sessions are saved |
| OpenCode | none: no flag skips the user's config, which `OPENCODE_CONFIG_CONTENT` is merged over |

With an empty `cwd`, an isolated turn runs in a fresh empty directory that
is removed afterwards. An isolated turn cannot resume a session.
`Turn::system_prompt` goes through `--system-prompt` where the spec has a
rule for it, and at the top of the prompt otherwise; `Turn::effort` goes
through `--effort` (Claude Code) or `model_reasoning_effort` (Codex).

## A backend as a predict model

With the `predict` feature, `harness::HarnessModel` implements
`cosmos_llm_predict::LanguageModel`, so predict signatures run on the CLI
the user already has. Calls are isolated and have no tools unless a policy
is given (checked by its canary on first use); a CLI that cannot switch off
its tools is refused. Errors are wrapped in `ClassifiedError`, so
`PredictError::is_retryable` is false for a missing install, a missing
login, a usage limit or a refused launch, and true for a crash, a timeout
or a missing result. Request settings a CLI cannot take are dropped and
reported through `on_debug`. `identity()` is `backend:<id>`.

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

## Resuming a session, and reseeding

A backend that keeps sessions can continue one, so the prompt only needs the
new message. `run_resumable` decides whether that is safe and recovers when
it is not:

```rust
let conv = loaded.conversation(); // agent-core `LoadedSession`, or build a `Conversation`
let stored = loaded.backend_resume.get("claude");
let ran = run_resumable(spec, &detected, &turn, &conv, stored, RunOptions::default(), tx).await?;
// Store `ran.record` (with its cursor set) for next turn; `ran.report` says what happened.
```

- `ResumeRecord` is stored per (conversation, backend): session id, model,
  cwd, the last message id the session saw, the stable prompt's digest and
  the last input-token count. agent-core keeps it in the session log as
  `Record::BackendResume`.
- `ResumeGuard::evaluate(record, state)` gives `Resume` or
  `Fresh { reasons }`: `model_changed`, `cwd_changed`, `missing_cursor`,
  `conversation_advanced` (another backend ran, or a message was edited),
  `backend_changed`, or `no_record`.
- A resumed turn sends only the new message, plus the stable prefix if its
  digest changed. A fresh one sends the stable prefix and the full
  transcript (`reseed_prompt`), and a bare "continue" is replaced by the
  last real request, so it does not land in a session that never saw it.
- `ResumeFailure::detect` catches a backend that rejects the resume anyway,
  and only for a turn that tried to resume and produced nothing: Claude
  Code's error `result` with `num_turns == 0` and `duration_api_ms == 0`,
  or an ACP agent that cannot load the session, first; the spec's
  `resume.rejected_patterns` (`no rollout found for thread id`, `Session
  not found`, ...) only as a fallback. A CLI's resumed attempt is held back
  until it shows output, so a rejected one is dropped unseen and the turn
  runs once more, fresh. An ACP agent gets the full prompt in the same
  process (`ProtocolTurn::fallback_prompt`), also when `session/load`
  returns an error. There is never a second reseed.
- `AgentEvent::SessionReseeded { backend, reasons }` comes first whenever a
  stored session is abandoned. `ResumeReport` has the verdict, how a
  rejection was recognized, and `auto_reseeded`; session ids appear in it
  only as `handle_digest` (`sha256:` and 16 hex digits).

## Steering a running turn

A backend whose spec has `steering` takes more user messages while its turn
runs, the way our own loop takes queued input:

```rust
let handle = SteerHandle::new();
let opts = RunOptions::default().steer(handle.clone());
// From another task, while `run` is going:
match handle.inject("also update the changelog") {
    Ok(()) => {}                                   // an `InputDelivered` event follows
    Err(SteerRefused::RuntimeUnsupported) => {}    // no channel: queue it for the next turn
    Err(SteerRefused::StdinClosed | SteerRefused::RunTerminal | SteerRefused::NotStarted) => {}
    Err(_) => {}
}
```

- `steering: {"type": "stdin_jsonl"}` (built in for Claude Code): the turn
  adds the rules under the `steering` condition (`--input-format
  stream-json`), sends the prompt as the first stream-json user line, and
  keeps stdin open. Each injected message is one more line. Stdin is
  closed when the CLI reports the end of its turn (its `result` frame),
  never on a `tool_use` stop, when the model is paused and still reading.
- `steering: {"type": "rpc", "method": "..."}` (ACP specs): each message is
  that request, with `{"sessionId", "prompt": [text block]}`, while
  `session/prompt` runs. Its answer is not waited for.
- `SteerHandle::check` is the one decision point; `inject` refuses with
  `runtime_unsupported`, `run_terminal`, `stdin_closed` or `not_started`.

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
system or terminal methods; MCP servers from the turn's bundle go on
`session/new` and `session/load` (see below).

`tests/acp_fake.rs` runs the client against a scripted fake agent: the test
binary itself, started with `FAKE_ACP_SCENARIO` set.

## Codex app-server and pi RPC

Two backends have richer protocols than their plain `exec` modes, and get
drivers of their own (no feature needed). Both are built-in specs,
`codex-app-server` and `pi`, with `prompt_delivery: [protocol]`.

**`codex app-server`** (`stream_format: codex_app_server`, `codex_app`):
`initialize`/`initialized`, `thread/start` or `thread/resume`, then
`turn/start` with the text and a `localImage` per image; the run ends at
`turn/completed`. A supervised thread runs with `approvalPolicy: untrusted`
and `workspace-write`, and its `item/commandExecution/requestApproval` and
`item/fileChange/requestApproval` requests go to `RunOptions::approver`
(`Allow` → `accept`, `AllowAlways` → `acceptForSession`, `Deny` →
`decline`, `Abort` → `cancel`); unattended threads run with `never` and
`danger-full-access`. Any other server request gets `-32601`. A thread the
server calls archived is unarchived once (within
`DriverSettings::unarchive_timeout_ms`, 1.5 s) and resumed again; if that
fails, a new thread is started and reseeded like a refused ACP session.
Servers from 0.123.0 on (read from `userAgent`) stream patch previews,
which announce file-change rows before they run. Cancelling sends
`turn/interrupt` with the thread and turn ids.

**`pi --mode rpc`** (`stream_format: pi_rpc`, `pi_rpc`): `switch_session`
to resume, `prompt` (images inline as base64), then `get_state` for the
session file. `success: true` only means the prompt was accepted: the run
ends at `agent_end` (unless `willRetry`) or `agent_settled`. Extension
dialogs (`extension_ui_request` `confirm`, `select`, `input`, `editor`)
become `HumanInputRequest`s through `RunOptions::input`; without a gate
each gets its default (yes, the first option) or `cancelled`. Steering
sends `steer` commands. Cancelling sends `clear_queue` and `abort`.

Both servers outlive their turn, so the drivers always end them the same
way: close stdin, wait `DriverSettings::exit_grace_ms`, `SIGTERM`, wait
`term_grace_ms`, kill. `ExitInfo::signal` says which step it took.
`tests/codex_app_fake.rs` and `tests/pi_rpc_fake.rs` run the drivers against
scripted fakes (the test binaries themselves).

## Giving the agent tools over MCP

`Turn::tools` takes a `mcp::ToolBundle`. `plan` lowers it with
`mcp::lower`, one case per `mcp_injection`:

| Injection | What the backend gets |
|---|---|
| `claude_mcp_json` | `.mcp.json` in the working directory, merged into an existing one and put back after the run |
| `acp_merge` | `mcpServers` on `session/new` / `session/load` |
| `opencode_env_content` | `OPENCODE_CONFIG_CONTENT` |
| `codex_config_args` | `-c mcp_servers.<name>.…` through the `{mcp_arg}` rule (stdio only) |

A bundle for a backend with no injection is refused.

With the `mcp` feature, our own tools are served to the agent, and every
call it makes goes through our approver:

```rust
let server = ToolServer::new(registry, approver).backend("claude").events(tx.clone());
let handle = server.listen().await?;            // loopback port + per-run token
let relay = "/usr/local/bin/cosmos-llm-mcp-relay";
let turn = Turn::new("tidy the docs", cwd).tools(handle.bundle(relay, Vec::<String>::new()));
let redactor = Redactor::builtin().with_secret("mcp_token", handle.token());
let outcome = run(spec, &detected, &turn, RunOptions::default(), tx).await?;
```

The agent starts the relay like any stdio MCP server; it connects back to
the host, presents the token, and relays. The token is in the agent's
config, so register it with the redactor before exporting anything.
`tests/mcp_fake.rs` runs this against a fake ACP agent and a fake
`claude -p`.

## Features

| Feature | Default | Adds |
|---|---|---|
| `trongo` | yes | `trongo::from_trongo` / `to_trongo`, `Registry::load_trongo` |
| `acp` | no | the ACP client (`acp` module), `RunOptions::acp`, `RunOutcome::approvals` |
| `mcp` | no | `mcp::ToolServer`, the relay (`mcp::relay_stdio`, `relay_from_env`) and the `cosmos-llm-mcp-relay` binary |
| `predict` | no | `harness::HarnessModel`, a backend as a `cosmos_llm_predict::LanguageModel` |

## License

MIT
