# Changelog

## Unreleased

### Tool policies, isolation and predict models (1030-1034)

- `ToolPolicy`, `ToolGrant` and a spec `tool_policy` block (`ToolPolicySpec`),
  lowered by `Policy.lower` for Claude Code, Codex, OpenCode and Gemini CLI as
  the Rust `policy` module does; the output matches its
  `policy_lowerings.json` golden and `ToolPolicy#digest` matches Rust's.
  `Turn#tool_policy`, the `{policy_arg}` placeholder, `PolicyRefused`.
- OpenCode's `approvals` is now `denies` (shared data). A supervised turn
  without tools gets an empty policy where the CLI can say so.
- The canary (`Verify`, `Detector#verify_policy`, `PolicyCheck`,
  `Fingerprint`): `plan` refuses an unverified policy (`PolicyUnverified`)
  unless `allow_unverified_policy: true`. `Detected#verified_policies`,
  `#with_verified_policy`, `#with_check`.
- `Turn#isolated` with the `isolated` and `no_tool_bundle` conditions; an
  isolated turn with an empty `cwd` runs in a fresh directory removed
  afterwards (`Invocation#temp_cwd`). `Turn#system_prompt` and `Turn#effort`
  (`{system_prompt}`, `{effort}`). `InvalidTurn` for an isolated resume or an
  effort that is not a plain word.
- `Invocation#scratch_files` (written create-exclusive, removed after the
  run) and `Invocation#policy`.
- `HarnessModel`: an installed CLI as a cosmos-llm-predict client, with
  `HarnessError` answering `retryable?`. The gem does not depend on predict.

### Host protocols: ACP and the JSONL profile (1133)

- `Acp::Server` holds the pure agent side of ACP, as the Rust
  `acp::server`: `UpdateEncoder` (AgentEvents to `session/update`s, with the
  prompt's usage), `tool_kind`, `stop_reason`, `usage_wire`,
  `approval_params` / `approval_decision`, and `input_question` for
  confirmations and choices. `PermissionOption#to_wire` and
  `PermissionOutcome.from_wire` are added for it.
- `Host::AcpHost` serves ACP on a pair of IOs, driving a `Host` agent (a
  factory taking a `HostRequest`): sessions, `session/load` with history
  replay, prompts on their own thread answered with `stopReason` and usage,
  cancel, and model changes. Approvals and questions become
  `session/request_permission`s answered by the editor.
- `Host::ProfileHost` serves open-design's JSONL profile (`ready`,
  `probe`, `execute`, `cancel`, and the `session` … `result` frames), with
  early cancels, `DSH_PROFILE_BUSY`, resume rejection and
  non-interactive approvals.
- `Host::LoopAgent` (`cosmos/llm/backend/host/loop_agent`) is an agent over
  `Tool::Loop`: the host's approver and cancel token go to the loop, a
  tool's `HumanInput.ask` goes to the host and the tool runs again with the
  answer, and sessions are kept in memory for `session/load`.
- `Host.serve` and `exe/cosmos-llm-host --protocol acp|dsh-profile --agent
  FILE` (`--probe` prints the probe frame) wire either server to stdio.
- `HostRequest`, `ProfileCommand` and `ProfileFrame` round-trip
  agent-core's `host_requests`, `profile_commands` and `profile_frames`
  goldens. Tests port agent-core's host tests with a scripted model and
  scripted editor and host peers.

### Tool bundles and MCP injection (1132)

- `Mcp::ToolBundle` (MCP servers as `McpServerSpec`s with a stdio or http
  `McpTransport`, plus the host server's `local_tools` specs) rides on
  `Turn#tools`. `ToolBundle#checked` sanitizes names, merges identical
  duplicates and checks the host rules (`McpError`).
- `Mcp.lower(bundle, injection)` is pure, one case per `mcp_injection`:
  `.mcp.json` for Claude Code, `mcpServers` on ACP `session/new` and
  `session/load`, `OPENCODE_CONFIG_CONTENT` for OpenCode, and
  `-c mcp_servers.…` through the spec's `{mcp_arg}` rule for Codex (stdio
  only). `Planner.plan` applies it (`Invocation#files`, `#env`, `#args`,
  `ProtocolTurn#mcp_servers`) and refuses a bundle for a backend with no
  injection (`McpRefused`).
- Claude Code defaults to `claude_mcp: :strict_config`: the `.mcp.json`
  contents go to a private temporary file (mode 0600,
  `Invocation#mcp_config`) passed as `--mcp-config <file>
  --strict-mcp-config` and removed after the run, so `-p` mode reads it
  without project approval, concurrent runs do not share a file, and a crash
  leaves nothing in the project. `claude_mcp: :mcp_json` keeps the Rust
  behavior: `Mcp.write_files` merges into the directory's `.mcp.json` and
  `BackendProcess` puts it back byte for byte.
- `Mcp::ToolServer` (`require 'cosmos/llm/backend/tool_server'`, needs
  `cosmos-llm-tool`) serves `Tool::Definition`s over MCP (`initialize`,
  `ping`, `tools/list` with schema and annotations, `tools/call`). Every call
  asks the approver with an `ApprovalRequest` whose origin is
  `{"type": "served", "id": backend}`, one question at a time, with
  `allow_always` grants and `abort` refusing later calls, and sends the
  loop's events. `ToolServer#listen` binds a loopback socket with a per-run
  bearer token; `exe/cosmos-llm-mcp-relay` (`Mcp.relay_stdio`) is the stdio
  server the agent spawns. `ServerHandle#bundle` builds the bundle entry and
  `ServerHandle#redactor` adds the token to an observe `Redactor`.
- Tests round-trip the `tool_bundle` and `mcp_lowering_claude` goldens, port
  the Rust lowering, merge-and-restore and server tests, call the served
  tools with the `cosmos-llm-mcp` client, and run fake ACP and Claude Code
  agents (`test/fake_mcp_agent.rb`) that call our tools through the relay.

### Codex app-server and pi RPC drivers (1129)

- `codex_app_server` specs run through `CodexApp::Session`: `initialize` /
  `initialized`, `thread/resume` or `thread/start` (an archived thread is
  unarchived once within `unarchive_timeout_ms`, then given up and reseeded
  with the fallback prompt), `turn/start` with `localImage` inputs, and
  `turn/interrupt` on cancel. Patch previews are requested from server
  0.123.0 on (`CodexApp.server_version`). Supervised threads route command
  and file-change approvals to `approver:` (`CodexApp.decision_wire`); every
  other server request gets `-32601`.
- `pi_rpc` specs run through `PiRpc::Session`: `switch_session` when
  resuming, `prompt` with base64 images, `get_state` for the session file,
  `clear_queue` + `abort` on cancel, and `steer` for rpc steering. The run
  ends at `agent_end` / `agent_settled`, never at the prompt's
  `success: true`. Extension dialogs become `HumanInputRequest`s
  (`PiRpc.ui_request`) answered by the new `input:` option, with
  `input_requested` / `input_resolved` / `input_failed` events, and fall
  back to their defaults.
- `CodexAppStream` and `PiStream` normalize live runs and recorded stdout
  (`Normalize.for_format` now covers every stream format).
- `DriverSettings` (`driver:`) holds both drivers' watchdog, timeouts and
  grace periods. `BackendProcess#shutdown` ends a protocol process by
  closing stdin, waiting, `SIGTERM`, waiting, then killing it, and
  `ExitInfo#signal` says which step ended it.
- The JSON-RPC helpers move to `JsonRpc` (`Acp::Rpc` remains an alias).
- Protocol resumes in `Resume.run` treat every protocol driver like the ACP
  client: the driver reseeds the new session itself.
- Tests port the Rust fake-server scenarios (`test/fake_codex_server.rb`,
  `test/fake_pi.rb`) and the normalizer unit tests.

### Mid-turn steering (1131)

- `SteerHandle` injects a message into a running turn (`inject`, returning
  `:ok` or a refusal from `STEER_REFUSALS`: `runtime_unsupported`,
  `run_terminal`, `stdin_closed`, `not_started`; `inject!` raises
  `SteerRefused`). Pass it as `steer:` to `Runner.run`, `Resume.run` or
  `Acp::Session.run`. Each delivered message is followed by
  `input_delivered`.
- `stdin_jsonl` steering (Claude Code, with `--input-format stream-json` under
  the `steering` condition) plans the prompt as a stream-json line on a stdin
  that stays open (`Turn#steer`, `Invocation#steering`,
  `BackendProcess#write_line`). The run closes stdin once the CLI reports the
  end of its turn, never on a `tool_use` stop, so a message sent during a
  tool pause reaches it and the turn continues.
- `rpc` steering sends an ACP request with the session id and a text block
  while `session/prompt` runs.
- Tests round-trip the `steering` and `steer_refused` goldens and port the
  Rust fake-CLI and fake-ACP steering tests.

### Resume guard and reseed (1130)

- `ResumeRecord` stores a backend session per conversation (id, model, cwd,
  message cursor, stable prompt digest, last input tokens). `ResumeGuard`
  compares it with the conversation now (`ResumeState`) and resumes only
  when nothing changed; otherwise the verdict is fresh, with reasons
  `model_changed`, `cwd_changed`, `missing_cursor`, `conversation_advanced`
  or `backend_changed`.
- `Resume.reseed_prompt` sends a resumed turn only the new message (plus the
  stable prefix when its digest changed) and a fresh one the full transcript,
  rendered as `<message role>` blocks rather than `## user` lines, with a bare
  continuation directive expanded into the last real request.
- `ResumeFailure.detect` recognizes a backend refusing the resume, only for a
  turn that tried to resume and produced nothing: Claude Code's error result
  with no turns and no API time (`RunOutcome#resume_rejected`, from the
  Claude normalizer), or an ACP agent that cannot load the session, first,
  and the spec's `rejected_patterns` as a fallback.
- `Resume.run` (`Backend.run_resumable`) holds a CLI's resumed attempt back
  until it shows output, drops a rejected one, sends `session_reseeded`, and
  runs the turn fresh once. The ACP client sends `ProtocolTurn#fallback_prompt`
  to the new session itself, also when `session/load` returns an error. The
  `ResumeReport` carries only a digest of the session handle.
- Tests round-trip the `resume_record`, `resume_report` and `resume_verdicts`
  goldens and port the Rust fake-CLI and fake-ACP resume tests.

### ACP client (1128)

- `Runner.run` drives an `acp_json_rpc` spec over the agent's stdio
  (`Acp::Session`): `initialize`, `session/load` when resuming and the agent
  can (its replayed history is not re-sent as events) or `session/new`,
  model selection by `session/set_config_option` with a `session/set_model`
  fallback, and `session/prompt` with `resource_link` images. Cancelling
  sends `session/cancel` and kills after a grace period.
- `session/request_permission` goes to the new `approver:` option as a
  `Cosmos::Llm::ApprovalRequest` whose `origin` is the backend, with
  `approval_requested` / `approval_resolved` between the call's
  `tool_call_ready` and `tool_started`. `Acp.choose_option` maps the
  `Decision` onto the agent's options, `allow_always` grants are remembered
  for the run, and a request that no option fits cancels the turn and fails
  the run instead of hanging. Without an approver, `:unattended` uses
  `Acp::UNATTENDED_APPROVER` and supervised runs deny. Each answer is an
  `Acp::PermissionRecord` in the new `RunOutcome#approvals`.
- Tool rows the agent never closes are closed at turn end with
  `display.host_synthesized`. A silence watchdog (`Acp::AcpSettings`, 10
  minutes, reset by every line, paused while the approver decides) and
  request timeouts fail the run as retryable; agent errors are classified
  by the client gem's provider-error pattern table. Client file-system and
  terminal methods are refused.
- `AcpStream` normalizes a recorded ACP stream, so `Normalize.for_format`
  accepts `acp_json_rpc`. The emitter gains `tool_ready_waiting`,
  `tool_running`, `call_state` and a retryable `error`.
- `BackendProcess` keeps stdin open for a `:protocol` invocation (`write`,
  `close_stdin`), and `wait(grace:)` kills a process that outlives the
  grace period. `RunOutcome` gains `resumed`.
- Tests run against a scripted fake agent (`test/fake_acp_agent.rb`), a port
  of the Rust `tests/acp_fake.rs` scenarios, and round-trip the
  `acp_settings`, `permission_record` and `invocation_acp` goldens.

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
