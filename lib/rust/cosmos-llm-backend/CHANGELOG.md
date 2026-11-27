# Changelog

## Unreleased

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
