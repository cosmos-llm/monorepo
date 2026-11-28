# Changelog

## Unreleased

- Host protocols (1133): `host::acp::serve_acp` serves the core as an ACP
  agent (`initialize`, `session/new`, `session/load` with transcript replay,
  `session/prompt`, `session/cancel`, `session/set_mode`,
  `session/set_model`, `session/set_config_option`), lowering events with
  the backend's `acp::server::UpdateEncoder`; approvals and `ask_user`
  choices and confirmations become `session/request_permission`s answered
  with `Op::Approve` / `Op::RespondInput`. `host::profile::serve_profile`
  speaks open-design's JSONL profile (`ProfileCommand`, `ProfileFrame`,
  `ProfileLine`; goldens `profile_commands`, `profile_frames`). Both start
  cores through a `CoreFactory` from a `HostRequest` (golden
  `host_requests`). `exec --protocol acp|dsh-profile` and `--probe` wire
  them to stdio (the `cli` feature now enables `tokio/io-std`).
- AG-UI (1135): `ag_ui::AgUiEncoder` lowers `AgentEvent`s into AG-UI 1.0
  events (`AG_UI_PROTOCOL_VERSION`), each an `AgUiFrame` with a per-run
  `seq` that rises by one. Text, reasoning and tool calls are bracketed
  (`*_START` … `*_END`); approvals and `HumanInputRequest`s are
  `ACTIVITY_SNAPSHOT`s that are replaced when answered; events with no AG-UI
  counterpart are `CUSTOM` `cosmos.<type>` carrying the whole event, so none
  is dropped. `finish` sends `RUN_ERROR` for an unrecovered error, or
  `RUN_FINISHED` with an `interrupt` outcome for unanswered questions,
  `cancelled` after an interrupt, else `success`. `with_redactor` runs
  `cosmos-llm-observe`'s `EventRedactor` first. `frames_after` resumes after
  a `seq`; `AgUiFrame::to_sse` writes `id:`/`data:`. `exec --output ag-ui`
  streams a run this way. `AgUiKind` models every AG-UI 1.0 event type.
  Golden file `ag_ui_run`.
- Skills (1105): `SkillRegistry { roots, aliases }` (ordered `SkillRoot`s
  with a `SkillOrigin` of project, user or builtin) loads `<root>/<id>/SKILL.md`
  folders into a `SkillSet`. The first root with an id wins and later ones are
  listed in `shadowed`; a skill marked `hidden: true` is skipped before it
  claims its id, so hiding never deletes a later root's skill.
  `SkillSet::resolve` follows one alias hop (registry aliases, or a skill's
  own `aliases:`) and returns a `Deprecation`. `SkillSpec.side_files` is
  listed at load time; a skill with side files is lowered with a preamble
  naming its folder (workspace-relative, absolute fallback) and the files.
  `preflight` comes from frontmatter when set, else from the side files the
  body names, and renders as one "Pre-flight" line at the top.
  `SkillSet::lower` gives the prompt index (through `Catalog`), and
  `load_skill_tool` takes the same set, reading only listed side files.
  `CoreBuilder::skills`, and `CoreBuilder::extensions` loads the project and
  user `skills/` directories. Golden files `skill_registry`, `skill_set`.

- `exec` reports a run stopped by a deadline as `ExecStop::TimedOut`, exit
  code `2`, with the best text so far as its result.

- `exec` exits `3` (`ExecStop::Incomplete`) when the model finished but its
  reply was cut off for length or the output contract failed, and
  `ExecResult` carries the run's `verdict`. `--allow-incomplete`
  (`ExecOptions::allow_incomplete`) exits `0` instead.

- `exec` reports a run the role guard stopped (`StopReason::OutputRejected`)
  as an error with its own message.

- Human input (../TODO/-1134): `CoreBuilder::ask_user(true)` registers the
  `ask_user` tool over a `HumanInputGate`, with `input_timeout` for a
  default timeout policy. Questions reach the frontend as
  `AgentEvent::InputRequested` (in `Event::Agent` or `Event::Subagent`) and
  are answered with the new `Op::RespondInput { request_id, answer }`
  (`CoreHandle::respond_input`), through `InteractiveAsker`. Each run gets a
  fresh run scope id; the conversation id is the session id and the project
  id the workspace path. `SessionAnswerCache` logs conversation- and
  project-scoped answers as the new `Record::InputAnswered`, and a resumed
  session seeds its cache from them (`LoadedSession::answers`).
- Headless exec: an `ask_user` question with a default is answered with it;
  one without stops the run as `ExecStop::AwaitingInput` with exit code
  `EXIT_AWAITING_INPUT` (73) and the request in `ExecResult::pending_input`
  (also one `input needed: {json}` line on stderr in text mode). The `exec`
  command line gains `--ask-user`.

- Foreign backend sessions (`-1130`): `Record::BackendResume { backend,
  record }` stores a `cosmos-llm-backend` `ResumeRecord` per backend, and a
  record of `None` clears it. `LoadedSession::backend_resume` holds the last
  one per backend; a fork copies none of them. `LoadedSession::conversation`
  gives the thread, its last message id and prompt digest as the
  `Conversation` that `run_resumable` checks and reseeds from.

- Fix: `Event::ShutdownComplete` is now emitted only after the session log is
  flushed, `fsync`ed and its lock released. Shutdown used to only sync the log;
  the lock went with the writer thread once the core was dropped, so resuming
  right after shutdown could fail with `CoreError::SessionLocked`. Closing the
  writer also reports an earlier write failure instead of dropping it.

- Prompt cache drift: the core builds the system prompt as a `PromptPlan`
  and, when sessions are on, logs a `Record::PromptDigest { digest, drift }`
  at start. A resumed session compares against the last digest in its log
  (`LoadedSession::prompt_digest`), so the log says whether the cached prefix
  still matched and which sections changed.

- Policy (150): an opaque shell line (`bash -c '...'`, `eval`, `sudo`,
  substitution, a parse failure) can no longer slip past a deny rule. When a
  deny rule applies to the shell tool, such a line is never allowed by a grant,
  an allow rule or `full_auto`: it asks, or is denied in `read_only` mode and by
  non-interactive approvers that resolve ask to deny. `PolicyEngine::derive`
  builds a stricter copy of an engine.
- Custom commands (230): `CommandSpec`, `CommandSet` (user and project
  `commands/` directories, `.trongo` or markdown, plus `CommandSourceReg`
  sources through `cosmos-llm-registry`), `$ARGUMENTS`/`$1`..`$9`, `@path`,
  `` !`cmd` `` (policy-gated), `Op::RunCommand`, `CoreHandle::list_commands`.
- Hooks (230): `HookSpec`, `HookRunner`, `HookPayload`/`HookResponse`,
  `pre_tool_use`/`post_tool_use` wrapped around tool handlers,
  `user_prompt_submit`, `stop` (capped at 3 continuations), `session_start`;
  project hooks trusted by content hash (`HookTrust`, `LoadedHooks`).
- Subagents (240): `AgentSpec`, `AgentSet`, the `task` tool,
  `Event::Subagent`, `SubagentOptions`. Children share the parent's approver
  chain, tracker and usage roll-up, and log separate transcripts.
- Compaction (170): `SummarizingCompactor` (default in `CoreBuilder` when a
  completer is set; `compaction.enabled = false` turns it off), `DropCompactor`,
  `CompactorPlugin` registry, `CompactionConfig`.
- Headless exec (220): `run_exec`, `ExecResult` IR, `OutputFormat`, and
  `cli::exec_main()` behind the `cli` feature.
- `Core`: `Op`/`Event` protocol over channels (also serde, versioned by
  `Envelope`), one task owning the `Thread`, turns as child tasks, an
  interactive approver keyed by `call_id`, per-run `RunFinished`.
- Session log (200): `Record` IR, JSONL writer thread with `fsync` at turn
  boundaries and an exclusive lock, replay into the model and display views,
  `continue` / `resume` / `fork`, retention, image blobs, `0600`/`0700`.
- Approval policy (150): `PolicySpec`, modes, deny/allow rules, session grants,
  path scoping, shell classification over `ShellCommandIr`, "always, and
  remember" into `permissions.trongo`.
- Token accounting (160): `ContextBudget`, `Pressure`, `ContextTracker`,
  `ContextUsage` events, overflow check before the call, retry after a
  provider context-length error; `Compactor` seam.
- `CoreConfig` loaded from `.trongo` or TOML with a sandboxed evaluator and the
  `env`, `render`, `git`, `model-info`, `platform` host builtins.
