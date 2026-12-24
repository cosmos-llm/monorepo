# Changelog

## Unreleased

- `harness::classify_message` reads "Failed to authenticate", which Claude
  Code reports for an expired login, as `NotLoggedIn` instead of a crash, so
  it is no longer retried.

### Tool policies, isolation and predict models

- `policy`: `ToolPolicy` (portable grants, the rest denied) and a spec
  `tool_policy` block, lowered for Claude Code (`--tools`, `--allowedTools`,
  `--permission-mode dontAsk`), Codex (`--search`, `--sandbox read-only`),
  OpenCode (`tools` and `permission` in `OPENCODE_CONFIG_CONTENT`, merged
  with the MCP lowering) and Gemini CLI (a policy-engine file via
  `--policy`). A grant a CLI cannot express exactly is
  `LaunchError::Policy`. `Turn::tool_policy`; `{policy_arg}` placeholder.
- OpenCode's `approvals` is now `denies`: with a policy every tool is
  allowed or denied explicitly, so nothing waits on a prompt. The config
  shape was read from the 1.2.16 binary's own schema.
- A supervised turn without tools gets an empty policy where the spec can
  express it, so the CLI's built-in tools are switched off.
- `verify`: a live canary (`Detector::verify_policy`) that a policy holds;
  `plan` refuses an unverified policy (`LaunchError::PolicyUnverified`,
  `PlanOptions::allow_unverified_policy`). `Detected::verified_policies`,
  `with_verified_policy`, `with_check`. The `cosmos-llm-backend verify`
  binary and `scripts/verify-policies.sh` run it.
- `Turn::isolated`, the `isolated` and `no_tool_bundle` conditions, and
  isolation flags for Claude Code and Codex. An isolated turn with an empty
  `cwd` runs in a fresh directory removed afterwards (`Invocation::temp_cwd`).
- `Turn::system_prompt` (`{system_prompt}`, else prepended) and
  `Turn::effort` (`{effort}`).
- `Invocation::scratch_files`, written create-exclusive and removed after
  the run; `Invocation::policy`.
- `harness::HarnessModel` (feature `predict`): a backend turn as a predict
  `LanguageModel`, with classified, retry-readable errors.
- `trongo::to_trongo` sorts object keys, so its output no longer depends on
  whether serde_json's `preserve_order` is on in the build.

### MCP

- `examples/mcp_stdio_server.rs` (feature `mcp`): a `ToolServer` on stdio
  over a two-tool registry, allowing every call. The Ruby `cosmos-llm-mcp`
  gem's integration test runs it as a real peer.

### Serving ACP

- `acp::server` (feature `acp`): the agent side of ACP, pure.
  `UpdateEncoder` lowers `AgentEvent`s to `session/update` payloads (text
  and thought chunks, tool rows from `pending` to `completed`/`failed`) and
  sums `usage`; `stop_reason`, `tool_kind`, `approval_params`/
  `approval_decision` and `input_question` (an `ask_user` choice or
  confirmation as a permission request). A round-trip test reads the
  updates back through the ACP normalizer.
- `PermissionOption::to_wire`/`from_wire` and `PermissionOutcome::from_wire`
  /`to_wire` are public.

### Codex app-server and pi RPC drivers

- `StreamFormat::CodexAppServer` and `StreamFormat::PiRpc`, with
  `StreamFormat::is_protocol` and built-in `codex-app-server` and `pi`
  specs. `run` dispatches them to `codex_app` and `pi_rpc`; `for_format`
  replays recorded streams of both.
- Codex: `thread/start`/`thread/resume` (an archived thread is unarchived
  once, then given up and reseeded), `turn/start`, `turn/interrupt`.
  Supervised threads route command and file-change approvals to
  `RunOptions::approver`; other server requests get `-32601`. Patch
  previews from server 0.123.0 (`codex_app::server_version`).
- pi: `switch_session`, `prompt` with base64 images, `get_state`, `steer`,
  `clear_queue` + `abort`. The run ends at `agent_end`/`agent_settled`,
  not the prompt's `success`. Dialogs go through the new
  `RunOptions::input` (`HumanInputGate`), defaulting when there is none.
- `driver::DriverSettings` (`RunOptions::driver`) and
  `BackendProcess::shutdown`: close stdin, grace, `SIGTERM`, kill. New
  `ExitInfo::signal`.
- `jsonrpc` (was `acp::rpc`) is public, for hosts serving ACP.
- `RunOptions::approver` no longer needs the `acp` feature.

### Tool bundles and MCP injection

- `mcp::ToolBundle { mcp_servers, local_tools }` with `McpServerSpec`
  (`name`, `transport`: `stdio { command, args, env }` or
  `http { url, headers }`, `host`) on `Turn::tools`. `ToolBundle::checked`
  sanitizes names, merges identical duplicates and refuses conflicting
  ones, and refuses local tools with no host server. JSON and trongo
  goldens.
- `mcp::lower(bundle, injection) -> McpLowering { files, env, args,
  protocol_fields }`, pure, one case per `McpInjection`: Claude Code gets
  `.mcp.json`, ACP gets `mcpServers` on `session/new`/`session/load` (no
  longer always empty), OpenCode gets `OPENCODE_CONFIG_CONTENT`, and Codex
  gets `-c mcp_servers.<name>.…` overrides through the new repeating
  `{mcp_arg}` placeholder (new `McpInjection::CodexConfigArgs`, now on the
  built-in Codex spec). `plan` folds the lowering into the `Invocation`
  (new `Invocation::files`, `ProtocolTurn::mcp_servers`) and refuses a
  bundle for a backend without injection (`LaunchError::Mcp`).
- `spawn` writes `Invocation::files` (merging into a `.mcp.json` already
  there, refusing to touch one that is not a JSON object) and puts them
  back byte for byte when the process is dropped (`mcp::write_files`,
  `WrittenFiles`, `SpawnError::Injected`).
- Feature `mcp`: `mcp::ToolServer` serves a `cosmos_llm_tool::Registry`
  over MCP (`initialize`, `tools/list` with read-only, destructive,
  idempotent and billable annotations, `tools/call`, `ping`). Each call goes
  through our `Approver`, with `ToolCallReady`/`ApprovalRequested`/
  `ApprovalResolved`/`ToolStarted`/`ToolFinished` events under
  `ToolOrigin::Served`; `AllowAlways` grants are remembered, `Abort` refuses
  the rest and fires `cancel_on_abort`. `ToolServer::listen` binds a
  loopback port guarded by a per-run bearer token; the agent starts the
  `cosmos-llm-mcp-relay` binary (or `mcp::relay_from_env` in the host's own
  executable), which presents the token and relays stdio.
  `ServerHandle::bundle` builds the bundle entry; `ServerHandle::token` is
  for `cosmos_llm_observe::Redactor::with_secret`.
- `Turn` is no longer `Eq` (its bundle holds `ToolSpec`s, which are not).

### Mid-turn steering

- `Steering` (`none`, `stdin_jsonl`, `rpc { method }`) on
  `BackendSpec::steering`, checked by `validate`; the built-in Claude Code
  spec has `stdin_jsonl` and adds `--input-format stream-json` under the
  new `Condition::Steering`.
- `SteerHandle` in `RunOptions::steer`: `inject(message)` delivers into the
  running turn or returns `SteerRefused` (`runtime_unsupported`,
  `run_terminal`, `stdin_closed`, `not_started`); `check` says which without
  sending. Each delivered message is followed by `AgentEvent::InputDelivered`.
- A steered `stdin_jsonl` turn sends its prompt as a stream-json line and
  keeps stdin open (`Turn::steer`, `Invocation::steering`,
  `BackendProcess::write_line`/`close_stdin`/`stdin_open`). The run closes
  stdin after the turn-ending `result` frame, never on a `tool_use` stop.
- ACP: with `rpc`, each message is sent as that request while
  `session/prompt` runs.
- Golden files for `Steering` and `SteerRefused`.

### Resume guard and reseed

- `resume` module. `ResumeRecord` (session id, model, cwd, message cursor,
  stable prompt digest, last input tokens) and `ResumeState`, compared by
  `ResumeGuard::evaluate` into `ResumeVerdict::Resume` or `Fresh { reasons }`
  (`Invalidation`: `no_record`, `unsupported`, `backend_changed`,
  `model_changed`, `cwd_changed`, `missing_cursor`, `conversation_advanced`,
  `resume_rejected`). `ResumeGuard::include_stable` re-sends the stable
  prefix to a resumed session only when its digest changed.
- `ResumeFailure::detect`: a structured signal first (Claude Code's error
  `result` with no turns and no API time, now `RunOutcome::resume_rejected`
  through `Normalizer::resume_rejected`; an ACP agent that could not load
  the session), then `ResumeSpec::rejected_patterns` against `Error` events.
  Never for a turn that did not resume or that produced output. Built-in
  patterns for Claude Code, Codex and OpenCode.
- `Conversation`, `reseed_prompt` and `render_transcript`: the full
  transcript for a fresh session, with continuation directives
  (`CONTINUATION_DIRECTIVES`) expanded into the last real request.
- `run_resumable`: guard, prompt policy, rejection detection and one reseed.
  A CLI's resumed attempt is held back until it shows output and dropped if
  rejected. Returns `ResumeRun` with the next `ResumeRecord` and a
  `ResumeReport` (`auto_reseeded`, `handle_digest` only).
- ACP: `ProtocolTurn::fallback_prompt` is sent to the new session when the
  stored one cannot be loaded, with `AgentEvent::SessionReseeded`. A
  `session/load` that returns an error now falls back to `session/new`
  (`RunOutcome::resumed == Some(false)`) instead of failing the run.
- `Invocation::resuming`. Golden files for `ResumeRecord`, `ResumeReport`
  and `ResumeVerdict`.

### Added

- `BackendSpec`: a coding-agent CLI as a data-only serde IR, with
  executables and fallbacks, version and auth probes, a static or command
  model list, capability probes (`help` and `reject_check`), an argument
  template of conditional rules with placeholders, prompt delivery methods,
  stream format, approval routing, MCP injection and resume mode.
  `BackendSet` is the versioned file envelope.
- Built-in specs for Claude Code, Codex, OpenCode and Gemini CLI in
  `data/backends.json`, with a TrongoScript twin.
- `Registry`: specs by id. Refuses duplicate ids, validates each spec, and
  loads user specs from JSON or `.trongo`, skipping and reporting entries it
  cannot read.
- `Detector`: finds each executable and probes version, auth, capabilities
  and models in parallel, with a timeout per probe and each backend isolated.
  Results (`Detected`) are cached by spec, path, size and modification time.
- `plan`: turns a spec, a `Detected` and a `Turn` into an `Invocation`. The
  prompt goes by the first method that fits, so a prompt too large for the
  command line goes by stdin. `Posture::Supervised` is the default and keeps
  the "don't ask" flags off; supervised turns that use tools are refused for
  backends that cannot route approvals.
- `framer::JsonLines`: splits stdout into JSON frames, reassembling a
  pretty-printed frame (up to 256 lines or 128 kB) and replaying absorbed
  lines one by one when reassembly fails.
- `Normalizer` with implementations for Claude Code stream-json, Codex
  `exec --json`, OpenCode `run --format json`, Gemini CLI stream-json and
  plain text. Claude sub-agent frames never end the parent turn, and its
  three possible `stop_reason` sources are deduplicated. Write tools get a
  `ToolCallTarget` as soon as their path is complete.
- `ToolNameMap` (`data/tool_names.json`, with a trongo twin): backend tool
  names mapped onto ours as data.
- `run` / `run_invocation`: spawn a turn and send its `AgentEvent`s on a
  channel, with cancellation; a crash or a missing result becomes an
  `Error` with the stderr tail. `normalize_all` replays a recorded stream.
- Golden fixtures under `tests/fixtures/<backend>/` and
  `scripts/record-fixtures.sh` to record new ones from installed CLIs.
- `spawn`: starts an `Invocation`, writes stdin in the background and keeps
  the stderr tail.
- `acp` feature: an Agent Client Protocol client. `run` drives an
  `acp_json_rpc` spec through `initialize`, `session/load` (when resuming
  and the agent can) or `session/new`, model selection
  (`session/set_config_option`, then `session/set_model`), and
  `session/prompt` with `resource_link` images; cancellation sends
  `session/cancel` and kills after a grace period. Permission requests go to
  `RunOptions::approver` as `ApprovalRequest`s with `ToolOrigin::Backend`
  and the usual approval events; `choose_option` maps the `Decision` onto
  the agent's options, `AllowAlways` grants are remembered, and a request
  no option fits fails the run instead of hanging. With no approver,
  `Posture::Unattended` uses `UnattendedApprover` and supervised runs deny.
  Every answer is a `PermissionRecord` on `RunOutcome::approvals`. Tool
  calls the agent never closes are closed by the host
  (`display.host_synthesized`). A silence watchdog (`AcpSettings`, 10
  minutes, reset by every line, paused while the approver decides) and
  request timeouts fail the run as retryable; agent errors are classified
  by the provider-error pattern table. Fake-agent tests in
  `tests/acp_fake.rs`; golden files for `AcpSettings`, `PermissionRecord`
  and an ACP `Invocation`.
- `PromptMethod::Protocol` and `Invocation::protocol` (`ProtocolTurn`): the
  prompt travels over the backend's protocol and stdin stays open.
  `BackendProcess::take_stdin` and `wait_or_kill`.
- `RunOutcome::resumed`. `RunOutcome` is now `PartialEq` only.
- The ACP tool kind `fetch` maps to `web_fetch`.
