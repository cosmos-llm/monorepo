# Changelog

## Unreleased

### Deadlines

- `DeadlineClock::remaining` gives the time left before the sooner of the
  total and per-step limits and which one it is, and `DeadlineKind::field`
  names its `Deadlines` field, so a wait the run does not stream through
  (polling a media job) can be bounded by the run and blame the right
  setting.

### Untrusted external content and web search

- `untrusted`: `UntrustedContent { source, body }` (serde-tagged
  `untrusted_content`) and `Citation { url, title, quote? }`, with JSON and
  trongo goldens. `Executor::limit_result` renders any result holding
  envelopes through `render_tool_value`: a one-line warning, the result's
  JSON with each envelope replaced by a reference, then one block per
  envelope delimited by `<untrusted-content key="…">` /
  `</untrusted-content key="…">`. The key is minted per result, so page text
  cannot close a block; a leaked key in a body is removed, the `source`
  attribute is made one safe line, and body lines that would trip
  `cosmos_llm::integrity::RoleSpoofGuard` are escaped with a backslash. A
  truncated result closes a cut block before the truncation note and
  reopens it after. `Citation::quote_found_in` checks a quote against
  fetched bodies.
- Feature `web-search` (off by default; adds `cosmos-llm` for its egress
  policy): `preset::web_search_tool(provider, WebSearchConfig)`, read-only,
  arguments `query` and `max_sources`. The `SearchProvider` trait and the
  `SearchRequest`, `SearchResults`, `SearchSource`, `Summary`,
  `SearchError` and `WebSearchConfig` IRs, with goldens. Each search is
  checked against the egress policy with `EgressRoute::Search` and the
  provider's base URL before the provider is called. A missing summary is
  built from the top snippets. Failures come back typed in the result
  (`missing_key`, `no_sources`, `provider_failed`, `egress_denied`,
  `invalid_request`). `FakeSearchProvider` answers from canned results and
  never touches the network.
- Feature `tavily`: `TavilyProvider`. A missing `TAVILY_API_KEY` is a
  `MissingKey` error before any request; redirects are not followed, and
  error messages never copy the response body.
- `webfetch` is read-only, returns the body in an `UntrustedContent`
  envelope (and the final URL after redirects), and now depends on
  `cosmos-llm`. `webfetch_tool_with_egress(policy)` checks every request and
  every redirect against the policy with `EgressRoute::Fetch` and the URL's
  origin; `webfetch_tool()` uses a policy that allows everything.
  Breaking: `content` in a successful result is an envelope object rather
  than a string.

### Replayable tool calls

- `replay`: stored read-only calls that refresh their data with no model.
  `ReplayableCall { v, id, tool, args, effect, mapping }` is data;
  `OutputMapping { paths: [DataPath { from, to }], transform }` copies JSON
  Pointer paths and applies a fixed `Transform` (`identity`,
  `compact_table`, `metric_summary`). `ReplayableCall::record` (feature
  `agent`) builds one from a real `ToolOutcome` and refuses a call that was
  not read-only or that failed. `refresh(calls, registry, opts)` (feature
  `async`) re-checks each tool as registered now (read-only, and not
  billable unless `allow_billable`), runs the rest with a per-call (30 s)
  and total (120 s) limit, and returns one `ReplayResult` per call:
  `refreshed`, `refused`, `timed_out` (which limit) or `failed`. Golden files
  `replayable_call`, `replay_result`.

### Served tool calls

- `ToolOrigin::Served { id }` (and `ToolOrigin::served`): a call a foreign
  agent asked us to run through our MCP tool server. We run it after our own
  approval; the backend's own stream shows the same call under its MCP name.

### Human input requests

- `human_input`: typed questions for a person. `HumanInputRequest` (`id`,
  optional cache `key`, `kind` form/choice/confirmation/oauth_prompt/approval,
  `prompt`, JSON `schema`, `scope` run/conversation/project, `timeout_ms`,
  `on_timeout` abort/default/skip, `default`, frontend-only `detail`) and
  `HumanInputResponse` (`values`, `responded_by` user/cache/default/timeout).
  `UserAnswer` is what a frontend sends back; `InputError` is why a request
  got no usable answer. All are serde IRs with JSON and trongo goldens.
  `HumanInputRequest::from_approval` asks an approval as a typed choice.
- `AnswerCache` (trait) and `MemoryAnswerCache`, keyed by `CacheKey`
  `(scope, scope_id, key, schema_digest)`. `schema_digest` is a sha256 of the
  schema with sorted keys, so a changed schema misses the cache. Only user
  answers that pass `validate_answer` (a small JSON Schema subset) are stored.
- `Questionnaire`: `remaining(known)` is pure; `draft(known, now_ms)` opens a
  `Draft` with a random id and 24-byte nonce for `DRAFT_TTL` (15 minutes);
  `Confirmations::confirm` rejects incomplete, unknown or invalid answers,
  and is idempotent by answer digest (different answers for a confirmed
  draft are `ConfirmError::Conflict`). Not feature-gated.
- Feature `agent`: `HumanInputGate` (cache, then `Asker`, then the timeout
  policy, with a gate-wide default timeout), `NoAsker` and `FnAsker`, and the
  read-only `ask_user` tool (`ask_user_tool`). New `AgentEvent` variants
  `InputRequested`, `InputResolved` and `InputFailed`; a cache hit sends only
  `InputResolved`. Tools run by the loop now see the run's event channel
  through their `ToolContext` (crate-private for now).
- New dependencies: `sha2`, `getrandom`.

### Catalog fetch

- `preset::catalog_fetch_tool(catalogs, bodies)` behind a new `catalog`
  feature (on by default; it adds `cosmos-llm-context` without its default
  features). Arguments are `catalog` (optional with one catalog) and `id`.
  Both are checked against the catalogs given, and only the entry's own body
  ref is read, so no path from the model reaches a filesystem. An unknown
  catalog or id is an execution error that lists the valid names. The tool is
  read-only and idempotent.

### Idempotency keys

- `IdempotencyKeys`: a bounded LRU set of keys for work that must not run
  twice, with `commit_after_success`, which records a key only when the
  `Result` is `Ok`, so a failure stays retryable. Not feature-gated.

### Deadlines and best so far

- `deadline::Deadlines { total_ms, per_step_ms, idle_ms }`, data.
  `AgentLoop::with_deadlines` races every model read, approval wait and
  tool call against them: `per_step` is re-armed at each model turn, and
  `idle` is reset by every streamed chunk, so it bounds silence, not
  runtime. A deadline stops the run like an interrupt (streamed text kept,
  tool tokens cancelled with the grace period, calls left open get
  `TIMED_OUT_TEXT`, a note for the model) and returns `Ok` with
  `StopReason::TimedOut`, `TurnStop::TimedOut`, `AgentEvent::DeadlineReached`
  and `RunOutcome::deadline`. The completion verdict is
  `no_signal { stop: timed_out }`, and `classify_run` reads it as
  `limit_reached` (code `stop.timed_out`), so the retry driver leaves it.
- `run_rounds` races round-by-round candidate producers (best-of-n, refine,
  critique) against the same deadlines and a cancellation token, and
  returns `RoundsOutcome { status, best, rounds, deadline }` with
  `completed`, `timed_out` or `interrupted` instead of raising.
  `BestSoFar` keeps the highest-scoring `Candidate`, the earlier on a tie.

### Completion verdicts and output contracts

- `completion::Completion` (`done`, `done_authenticated`, `truncated`,
  `asked_user`, `unfinished`, `no_signal`), assessed by the pure
  `Completion::assess` from `CompletionEvidence` (stop reason, finish
  reason, the final turn's text and markers, open todos, the expected done
  marker). A length stop is `truncated` however complete the text looks; a
  done marker counts only when authenticated, outside a code fence and
  followed by text; a closing question is `asked_user`.
- `contract::OutputContract { path, media_type, must_be_written_this_run }`
  and `OutputContract::check`, returning a `DeliverableCheck` with
  `valid`, `not_succeeded`, `no_artifact`, `entry_missing`,
  `entry_not_touched`, `entry_unreadable`, `type_mismatch` or
  `invalid_path` (absolute or `..`). `RunWrites` is what a run wrote, built
  by hand, from events (`RunWrites::from_events`) or by a file tracker. The
  contract half does not need the `agent` feature.
- `AgentLoop::with_done_marker(MarkerProtocol)` adds the marker's prompt
  section to the system prompt, strips markers from the text and sends
  `AgentEvent::Marker`. `AgentLoop::with_output_contract` checks a contract
  against the run's successful writes.
- `RunOutcome` gained `finish_reason` and `verdict: RunVerdict`, also sent
  as `AgentEvent::RunVerdict` before `Timeline`. `classify_run` reads a
  failed contract as `output_contract` (`client_product`, not retryable),
  with code `contract.<status>`. `CallTraits::writes` is public.

### Output integrity

- The loop runs every response's text through `cosmos_llm::RoleSpoofGuard`.
  A fabricated `## user` / `## assistant` / `## system` line and the text
  after it never reach the user or the history; `AgentEvent::StreamWarning`
  reports it. `AgentLoop::with_role_guard` picks `abort` (the default: the
  run ends with `StopReason::OutputRejected` and `TurnStop::OutputRejected`,
  and that response's tool calls are not run), `warn` (carry on) or `off`.
  `classify_run` reads the stop as `output_rejected`, not retryable.

### Foreign agent backends

- `AgentEvent::SessionReseeded { backend, reasons }`: a foreign agent's
  stored session was not continued and the turn starts a new one with the
  transcript (`-1130`). Timeline and failure classification ignore it.

- `ToolOrigin` (`native`, or `backend` with the backend's id and its own tool
  name), on `ToolCallStarted`, `ToolCallReady` and `ApprovalRequest`, so a
  policy can tell a call our loop runs from one a foreign agent runs. It is
  omitted on the wire when native, so existing JSON is unchanged. Code that
  builds these variants with struct literals needs an `origin` field.
- `AgentEvent::ToolCallTarget` (a write's path, known mid-stream),
  `ToolInFlight` (a backend's call already running before its arguments are
  known), `ThinkingTokens` (cumulative reasoning tokens in the current
  block) and `Raw` (a backend frame, for debugging). `SideEffects` counts
  `ToolInFlight` as a started call, and failure classification treats the
  new model-output variants as output.
- `PartialArgsFieldExtractor`: a resumable scanner that reports top-level
  string fields of streaming tool arguments once their closing quote
  arrives, never a partial value. `for_write_tool` gives the target-path
  scanner for write tools.

### Lifecycle marks and phases

Added:

- `timeline::RunTimeline`: a data-only record of a run's `Mark`s
  (`run_start`, `model_call_start`, `first_model_event`, `first_token`,
  `first_visible_output`, `first_tool_call`, `first_tool_start`,
  `first_tool_result`, `finalize_start`, `run_end`) and its tool and
  approval intervals, in microseconds since the run started. Filled from
  the run's own `AgentEvent`s. Empty reasoning frames count as a model
  event but not as a token or visible output.
- `phases()` (`startup`, `first_event_wait`, `stream_output`,
  `approval_wait`, `tool_execution`, `finalize`), `bottleneck()`,
  `last_phase()` (where a stalled run stopped), `time_to_first_token()`,
  and `tool_occupancy()`, an interval union clipped to the active window
  that carries its `method`. Boundaries are versioned by
  `RUN_PHASE_SCHEMA_VERSION` (1), stored on each timeline.
- `observe_produced` takes a producer's own start time, which wins over
  arrival for a tool reported only once it ended.
- `RunOutcome::timeline`, and `AgentEvent::Timeline`, sent once as a run
  ends (also after `Error`). Golden files `run_timeline.{json,trongo}`.

### Run-level retry and resume

Added:

- `run_retry::SideEffects`: what a run already did that a replay would
  repeat (visible output, executed tool calls, calls to tools not marked
  idempotent, successful writes, billable submits), counted from its
  `AgentEvent`s and the tool specs.
- `RunRetry::decide(failure, attempt, side_effects, policy, random)`: a pure
  decision returning `RetryDecision` (`retry` | `resume` | `stop`, `type`
  tagged). A stop names one `RetrySuppression`, checked in order:
  `not_failed`, `cancel_requested`, `missing_failure_signal`, `hard_quota`,
  `non_retryable_category`, `not_retryable`, `billable_network_rejection`,
  `billable_status_not_retryable`, `retry_after_too_long`,
  `unsafe_failure_stage`, `attempt_limit_reached`, `user_visible_output_seen`,
  `tool_call_seen`, `artifact_write_seen`. Rate limits need a real 429;
  timeouts and empty output retry only at `first_token_wait` (or resume at
  `post_tool_resume`). One recovery by default.
- Resume: when tools already ran and the failure came before the model
  answered their results, the transcript is kept, dangling calls get a
  synthetic error result (`close_dangling_tool_calls`), and
  `CONTINUATION_MESSAGE` ("... do not repeat those tool calls") is appended.
- Paid-request rule, on with `RunRetryPolicy::billable` or once a billable
  tool ran: never after a network failure or timeout, only on 429/503, at
  most once. `Retry-After` is obeyed up to 60 s, and a longer one stops.
- Backoff: equal jitter over a doubling curve from `retry-policy`, base 1 s
  for rate limits and 0.5 s otherwise, capped at 8 s.
- `RunRetry::run` / `AgentLoop::run_with_retry`: the driver. Emits
  `AgentEvent::RetryDecided` after each failed attempt, sleeps on the tokio
  clock, and stops with the original error when cancelled during the wait.
- `RunRetryPolicy` (serde, loads from JSON or `.trongo`), with goldens for it,
  `RetryDecision` and `SideEffects`.
- `ToolSpec::idempotent` and `ToolSpec::billable` (both default `false`,
  omitted from the wire when false), with `ToolDefinition::idempotent` /
  `billable`. With `replay_idempotent_tools`, a run whose executed calls were
  all idempotent and wrote nothing may be retried from scratch.
- `FailureEvidence::retry_after_ms`, from the error's `Retry-After`.

### Tool-loop guard

Added:

- `loop_guard::LoopGuard`: a pure detector of tool calls that keep failing
  without progress. Warns after 5 failures in a row or 4 failures of the same
  call, halts at 10 / 8 (`LoopPolicy`, modes `off` | `warn` | `halt`, default
  `warn`). Signatures use the full shell command, path plus `old_string`, or
  canonical JSON; a mutating success clears every count, a read-only success
  clears none.
- `ToolEffect` (`read_only` | `mutating` | `unknown`), `ToolSpec::effect`,
  `ToolDefinition::effect` / `effect_fn` / `call_effect`. Separate from
  `ToolHints::read_only`, which approvers treat as permission.
- `ToolOutcome::failed`: an error, or a `display` with a non-zero `exit_code`.
- `AgentLoop::with_loop_guard`. On by default in warn mode: a warning adds a
  `<system-reminder>` user message after the tool results and emits
  `AgentEvent::LoopWarned`; a halt emits `AgentEvent::LoopHalted` and ends the
  run with `StopReason::LoopDetected` / `TurnStop::LoopDetected`.
- `tests/fixtures/loop_guard.json`: signature and scenario cases shared with
  the Ruby `cosmos-llm-tool` gem, run by `tests/loop_guard_fixtures.rs`.

### Agent loop: events, threads, approvals, interrupts

Added:

- `AgentEvent` (`type`-tagged, `snake_case`, serde, `#[non_exhaustive]`),
  `ToolOutcome` (content blocks, `is_error`, UI-only `display`, `truncated`,
  `spill_path`) and `TurnStop`. `event_channel`, `RunHandles` and
  `AgentLoop::with_events` / `run_on` / `run_with` send events on a bounded
  `tokio::sync::mpsc` channel; a full channel makes the loop wait.
- `Completer::stream` (default replays `completion` as chunks, so existing
  completers keep working); `impl Completer for Client` streams when the
  provider can. `response_to_stream` is the shared helper.
- `ToolSpec` / `ToolHints`: the data-only half of a tool. `ToolDefinition::spec`
  and `from_spec`; `ToolDefinition::read_only` / `destructive` / `hints` /
  `preview` for approval metadata. The loop renders provider schemas from
  `ToolSpec`.
- `ToolContext` / `ProgressSink` and `ToolDefinition::context_handler`: a
  handler gets its call id, a cancellation token, a progress sink and a
  `set_display` hook. `Executor::execute_with` runs a tool with a context and
  puts sync handlers on `spawn_blocking`.
- `Thread`, `InputQueue`, `UserInput`, `ThreadStatus`, `validate_history` and
  `HistoryError`: a conversation that outlives a run, with input queued during
  a run delivered at the next safe point.
- `Approver`, `ApprovalRequest`, `Decision` (`allow`, `allow_always`, `deny`,
  `abort`), `ApprovalScope`, `AllowAll`, `FnApprover`, and
  `AgentLoop::with_approver`.
- Interrupts: cancelling the run token ends it with `StopReason::Interrupted`
  and a valid history. `with_interrupt_note`, `with_cancel_grace`.
- `TokenUsage` gains cache read/write and reasoning token counts, `add`, and
  serde. The loop calls `apply_default_cache_breakpoints` on every request.
- JSON and `.trongo` goldens for `ToolSpec`, `ToolOutcome`, `AgentEvent`,
  `ApprovalRequest`, `Decision`, `UserInput` and `ThreadStatus`.

Changed (behaviour):

- Tool results now go through `Executor::limit_result` with the loop's default
  `OutputLimit` (30,000 bytes, 2,000 lines) instead of being stringified
  whole; set `with_output_limit` to change it. A failing tool's result block
  now sets `is_error`.
- The model's final answer is appended to `RunOutcome::messages` (it was left
  out before), so the history is complete for a `Thread`.
- `AgentLoop::run_with` adds the system prompt to each request rather than
  storing it in the history, unless the history already starts with one;
  `run` still seeds it into the history as before.
- `StopReason` is `#[non_exhaustive]` and gains `Interrupted` and `Aborted`;
  downstream exhaustive matches need a wildcard arm.
- `Handler` gains a `Context` variant. `ParameterDef` derives `PartialEq`.
- `tokio` features `sync` and `macros`, and `tokio-util`, are now part of
  `async`.

Fixed:

- Removed an empty `if` in the `glob` preset's brace expansion (clippy).

### Added

- `failure` module (feature `agent`): `classify_run(events, error)` returns a
  `RunFailure` verdict (category, code, detail, stage, mechanism, domain,
  evidence level and evidence, repair owner, retryable, user action,
  classifier version). Pure over the `AgentEvent` stream; reads only the
  final attempt; always produces a code.
  `tests/fixtures/run_failure.json` holds cases (events, error, verdict
  without `detail`) shared with the Ruby `cosmos-llm-tool` gem, run by
  `tests/run_failure_fixtures.rs`; `UPDATE_FIXTURES=1` regenerates the verdicts.

- `output_limit` module: `OutputLimit` / `Truncate` (head, or head and tail)
  cap what a tool result adds to the model's context, cutting on line and
  UTF-8 boundaries with a note saying what was omitted. `limit_output`
  applies it; `SpillStore` keeps the full text in a per-session directory.
  Terminal trimmers: `strip_ansi`, `collapse_carriage_returns`, `dedupe_lines`,
  `truncate_long_lines`, `clean_terminal_output`.
- `ToolDefinition::output_limit` for a per-tool override, and
  `Executor::limit_result` to stringify and limit one result. The agent loop
  still needs to call it.
- `trongo` feature (default on): `trongo::from_trongo` / `to_trongo`, with
  JSON and `.trongo` golden files for `OutputLimit` under `tests/golden/`.
