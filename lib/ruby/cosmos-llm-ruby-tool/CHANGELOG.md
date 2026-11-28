## [Unreleased]

- Added: questions in `Loop.run` (`lib/TODO/-1134`, the Ruby half of the Rust `exec` mode's
  headless input). A question a tool asks (`Tool.ask`, `ask_user`, a subagent's) goes to
  `LoopQuestions`: it is answered from the answer cache (`human_input: { cache:, project:,
  conversation:, run: }`, a `MemoryAnswerCache` or any `get(CacheKey)`) when the same
  question was answered in its scope, else with its default (`responded_by: default`), else,
  when it has a timeout (its own, or `human_input: { timeout_ms:, on_timeout: }`), by its
  `on_timeout` at once, since nobody in a run can answer first. Otherwise the run stops with
  reason `:awaiting_input` and `result[:pending_input]` (the `HumanInputRequest`): the Rust
  exit code 73 as a result reason. The call answers `Loop::AWAITING_INPUT`, the turn's calls
  that had not started answer `Loop::NOT_RUN_AWAITING`, and the history stays valid. Its
  `turn_finished` stop and verdict read `interrupted`, as the Rust core's do when `exec`
  stops for input. The `events:` log gains `input_requested`, `input_resolved` and
  `input_failed` in the Rust `AgentEvent` shape (a cache hit is `input_resolved` alone), which
  the observe gem's `AgentEventRedactor` already redacts.
- Changed: a tool that asks in `Loop.run` (or a subagent that waits on a question or an
  approval) used to get an error result saying the run cannot wait, and the model went on.
  The run now stops with `:awaiting_input` unless the question can be settled as above.

- Added: run deadlines and the best result so far (`lib/TODO/-1121`, the Ruby half of the
  Rust `deadline` module). `Deadlines { total_ms, per_step_ms, idle_ms }` is data (it
  round-trips the Rust golden). `Loop.run(deadlines:)` runs every chat verb and tool call
  under a `CancelToken` that cancels itself when a limit passes (`DeadlineClock#token`):
  `per_step` is re-armed at each model turn and `idle` is reset by every streamed chunk, so
  a slow, steady stream never trips it while one that stalls does. A deadline stops the run
  as a cancel does: the streamed text is kept as the best result so far, calls left without a
  result answer `Loop::TIMED_OUT`, a `deadline_reached` event (`on_event`
  `:deadline_reached`, a `DeadlineHit`) and a `[Run stopped: …]` user note follow, and the
  run returns `:timed_out` with `result[:deadline]`. The verdict is
  `no_signal { stop: timed_out }`, `classify_run` reads it as `limit_reached` (code
  `stop.timed_out`), and `run_retry:` does not retry it (its waits and its cancel check use
  the deadline token too). On the real clock a `DeadlineWatch` thread wakes token waits on
  time; `clock:` injects a fake clock (no thread), so tests never sleep. A socket read that
  delivers nothing is not interrupted: the transport's read timeout bounds that.
- Added: `Rounds.run(max_rounds:, deadlines:, cancel:, clock:) { |n, best| RoundResult }`
  races a round-by-round candidate producer against the same limits and a cancel token, and
  returns `RoundsOutcome { status, best, rounds, deadline }` (`completed`, `timed_out` or
  `interrupted`) instead of raising; a round cut short does not count. `BestSoFar` keeps the
  highest-scoring `Candidate`, the earlier on a tie. Not yet wired into predict's `BestOfN`,
  `Refine` or `Critique` (as in Rust).
- Changed: after a cancel mid-stream, `result[:text]` is the text the stream showed (what the
  chat keeps), as in Rust, rather than the previous turn's.

- Added: completion verdicts and output contracts (`lib/TODO/-1120`, the Ruby half of the
  Rust `completion` and `contract` modules). `Completion.assess(CompletionEvidence)` is pure:
  `truncated` when the final reply stopped for length however complete the text looks,
  `no_signal` when the run stopped for another reason or an expected done marker is missing,
  `unfinished` with open todos, `done_authenticated` for an authenticated done marker outside
  a code fence and followed by text, `asked_user` when the last line of prose is a question,
  else `done`. `CompletionEvidence.from_events` reads the final turn. `OutputContract { path,
  media_type, must_be_written_this_run }#check(succeeded, fs, RunWrites)` returns a
  `DeliverableCheck` (`valid`, `not_succeeded`, `no_artifact`, `entry_missing`,
  `entry_not_touched`, `entry_unreadable`, `type_mismatch`, `invalid_path` for an absolute or
  `..` path) against a Hash, a directory or anything with `find` (`ContractFs`).
  `RunWrites.from_events` takes the writing calls' traits from a block. `Completion`,
  `CompletionEvidence`, `RunVerdict`, `OutputContract` and `DeliverableCheck` round-trip the
  Rust goldens.
- Added: `Loop.run(done_marker:)` puts a `MarkerProtocol`'s section in the system prompt and
  strips its markers from every reply into `marker` events (`on_event` `:marker`);
  `output_contract:` with `output_fs:` checks a contract against the paths the run's
  successful writing calls named. Every run ends with a `run_verdict` event (`on_event`
  `:run_verdict`, a `RunVerdict`) after its last `turn_finished` and before the closing `timeline` event (as in Rust), and its result has
  `finish_reason:` and `verdict:`. **Behaviour change:** `events:` sinks and `on_event`
  callbacks get that extra event at the end of every run. `Tool.classify_run` reads a failed
  contract as the new `output_contract` category (code `contract.<status>`,
  `client_product`, not retryable).

- Added: the role guard (`lib/TODO/-1119`). Every reply of a `Loop` run goes through
  `Cosmos::Llm::Integrity::RoleSpoofGuard`, streamed or not: a fabricated `## user` /
  `## assistant` / `## system` line and the text after it reach neither the history nor
  `on_event`, and a `stream_warning` event (and an `on_event` `:stream_warning` with the
  `StreamWarning`) reports it. `role_guard:` picks `:abort`, `:warn` or `:off`.
  **Behaviour change:** the default is `:abort`, as in Rust: the run ends with
  `:output_rejected` (`turn_finished` with stop `output_rejected`), the text before the line
  is kept as the last assistant message, and that reply's tool calls are not run.
  `Tool.classify_run` reads the stop as the new `output_rejected` category, not retryable.
  A streamed reply is still read to its end (Ruby cannot stop the stream without treating
  it as a cancel), but nothing after the line is shown.
- Changed: `Loop.run` and `Loop.start` take their run options as keywords checked against
  `Loop::START_OPTIONS`; an unknown one still raises `ArgumentError` (`unknown keyword:`).

- Added: untrusted external content (`lib/TODO/-1138`, the Ruby half of the Rust
  `untrusted` and `search` modules). `Tool::UntrustedContent` (`{type: "untrusted_content",
  source, body}`) marks text from outside the process, and `Outcome.from` renders a result
  that holds envelopes with `Tool::Untrusted.render_tool_value`: a warning line, the result
  as sorted compact JSON with each envelope replaced by `[untrusted-content ref=N]`, then one
  block per envelope delimited by a key minted per result, with leaked keys removed, the
  source kept to one safe line and role headings escaped, byte for byte as Rust renders it.
  `display` keeps the raw result. `Tool::Citation` with `quote_found_in?`. `Tool::Search`
  holds the web search IRs (`Request`, `Source`, `Summary`, `Results` with
  `with_fallback_summary` and `to_tool_output`, the typed `Error` raised as `Search::Failed`,
  `Config`) and a network-free `Search::FakeProvider`. Round-trips the Rust
  `untrusted_content`, `citation`, `search_request`, `search_results`, `search_error` and
  `web_search_config` goldens.
- Changed: a tool result (a Hash or an Array) that holds `UntrustedContent` envelopes reaches
  the model as keyed untrusted blocks rather than as plain JSON.

- Added: replayable tool calls (`lib/TODO/-1136`, the Ruby half of the Rust `replay` module).
  `Replay::ReplayableCall` stores a read-only call (tool, args, effect, `OutputMapping`) as
  inert data; `ReplayableCall.record` builds one from a real result and refuses a call that
  was not read-only or failed. `Replay.refresh(calls, tools, per_call_ms:, total_ms:,
  max_concurrent:, allow_billable:)` runs them again with no model (30 s per call, 120 s in
  all, four at once by default) and returns one `Replay::Result` per call: `refreshed` (the
  mapped data and the paths the result lacked), `refused` (unknown tool, no longer read-only,
  billable without `allow_billable`, a mapping that does not fit), `timed_out` (`per_call` or
  `total`) or `failed`. One call timing out leaves the others refreshed. Mappings copy JSON
  Pointers and apply one of the fixed transforms (`identity`, `compact_table`,
  `metric_summary`, as the Rust functions). Round-trips the Rust `replayable_call` and
  `replay_result` goldens.

- Added: `Tool.ask_user_tool` (`ASK_USER_TOOL`, `lib/TODO/-1134`), the Rust `ask_user` tool:
  the model asks one question (`prompt`, `kind`, `options`, `schema`, `key`, `scope`), the call
  pauses in a `Chat` until it is answered or settled from the answer cache, and the result is
  the `HumanInputResponse`; a decline or a timeout is an error result naming why. Read-only.
  `Tool::HumanInputResponse`, `InputError`, `HumanInputError`, `Questionnaire`, `Question`,
  `Confirmations` and `MemoryAnswerCache` name the client's classes.
- Changed: a subagent's question is put to the parent keyed by the subagent's own key (its
  call id for an approval), not by its kind, so the parent's answer cache never answers one
  subagent question with another's answer.

- Added: `Loop.run` and `Loop.start` record a `RunTimeline` (1124) from the run's own events
  (`timeline:` takes a `RunTimeline::Recorder`, to inject a clock). It is sealed when the run
  is done, or when `Loop.run` raises, and comes back as `result[:timeline]` and
  `Run#timeline`, as a closing `timeline` event in `events:` (after `error` on a failed run)
  and as the `timeline` instrumentation event. One timeline spans every `run_retry:`
  attempt. `Tool::RunTimeline` is the client's class.
- Changed: the `events:` log gains `tool_call_started` for each call of a reply as it
  arrives, logs each call's `tool_finished` as that call ends (calls that did not run still
  log theirs after the turn), and logs `approval_requested` / `approval_resolved` when the
  approver is asked, all in the Rust `AgentEvent` shape.

- Added: a per-request usage ledger (`lib/TODO/-1123`, the Ruby half of the Rust `ledger`
  module). `Loop.run` returns `result[:ledger]`, a `UsageLedger` with one `LedgerEntry` per
  reply (the provider's response id when the reply carries its body, else the turn number;
  the turn; the reported `Usage` with its provenance, or nil), closed against the chat's own
  usage as a `TokenUsage` (the Rust aggregate shape, with `steps`). `reconciles` is `true`,
  `false` on a mismatch, or nil when a request reported no usage. `first` is the cold first
  request, `total` the owner's own sum. Usage a subagent reports from a call is recorded as an
  inherited entry named `"<call id>/<source>"`, left out of `total` (`inherited_usage`,
  `total_with_inherited` give the rest), and still charged to the chat as before.
  `UsageLedger#inherit(prefix, child)` and `#append` fold in other ledgers. `UsageLedger`,
  `LedgerEntry` and `TokenUsage` round-trip the Rust `usage_ledger` golden; `TokenUsage` sums
  cost only when reported and merges cost statuses (a priced and an unpriced request make
  `unpriced(partial)`).

- Added: run-level retry that respects side effects (`lib/TODO/-1117`, the Ruby half of the
  Rust `run_retry` module). `Loop.run(run_retry: true | RunRetryPolicy | Hash | RunRetry)`
  recovers from a failed model call only when no side effect would repeat. `RunRetry.decide`
  (pure) turns a `RunFailure`, the attempt number, `SideEffects` (visible output, executed
  calls, non-idempotent calls, writes, billable submits, counted from the run's events) and a
  `RunRetryPolicy` into a `RetryDecision`: `retry` (undo the attempt and run again), `resume`
  (keep the transcript, close calls left without a result with `LOST_RESULT_TEXT`, append
  `CONTINUATION_MESSAGE`) or `stop` with one reason from `RETRY_SUPPRESSIONS`, checked in the
  Rust order. Rate limits need a real 429; timeouts and empty replies retry only before the
  first token (or right after tool results, when resuming); the paid-request rule (policy
  `billable`, or a `billable` tool that ran) never retries a network failure or a timeout and
  allows one recovery on a 429 or 503; `Retry-After` is honoured up to 60 s; the backoff is
  equal jitter from 1 s (rate limits) or 0.5 s, doubling to 8 s. One recovery by default. The
  sleeper and random source are injectable (`RunRetry.new(policy, sleeper:, random:)`), and a
  cancel during the wait ends the run with the original error. `SideEffects`, `RetryDecision`
  and `RunRetryPolicy` round-trip the Rust goldens; `CallTraits` reads `idempotent` and
  `billable` from the spec and the effect per call.
- Run-level retry does not multiply transport retries: a failure the client's transport
  already retried (`stopped_because: :attempts_exhausted`, or a 429, 5xx or connection
  failure before the first byte while its retries are on) counts as having used the run's
  recoveries and stops with `attempt_limit_reached`. What is left to the run is what the
  transport will not replay (a broken stream, a request that timed out after it was sent), or
  everything when the client has `max_retries: 0`. The `RunRetry` docs say how the layers
  stack.
- **Behaviour changes.** The `events:` log gains `tool_started` before each call that runs
  (the Rust `ToolStarted`), and `retry_decided` with `run_retry:`. A streamed turn now logs a
  `text_delta` (and `thinking_delta`) per chunk, as Rust does, instead of one for the whole
  reply, so a stream that fails part-way classifies as `mid_stream`; without streaming, a
  reply's thinking is logged as `thinking_delta`. With `run_retry:`, each attempt numbers its
  turns from 1 and has its own `max_steps`; `result[:steps_taken]` and `result[:usage]` count
  every attempt.

- `Loop.run` runs a turn's tool calls with its client's `ConfigContext` current
  (cosmos-llm 1055), on worker threads too, so a subagent or a client a tool builds
  uses the same tenant's keys and settings.

- Added: `Tool::IdempotencyKeys`, a bounded, thread-safe LRU set of keys. Its
  `commit_after_success(key) { ... }` records the key only when the block
  returns without raising, so a failed attempt can be retried and a
  successful one is not run again. It mirrors the Rust `IdempotencyKeys`.
  It has no dependencies and can be required on its own
  (`cosmos/llm/tool/idempotency_keys`). `cosmos-llm-memory`'s extractor
  uses it.

- `Loop.run(cancel:, tool_options: { concurrency: :threads })`: no call starts after the
  token is cancelled, so those calls answer `INTERRUPTED`. A tool that stops with
  `CancelToken.check!` interrupts the run, and finished calls keep their results. Subagent
  usage reported from worker threads reaches `result[:chat].inherited_usage`, and
  `SubagentTool` registers its depth key with `ToolPool.carry`, so nesting limits hold on
  worker threads.

- Added: `Loop.run(context_budget: { per_result:, per_request:, ... })` and the same on
  `Loop.start` (1065): each turn's request carries the tool results fitted to a
  `Cosmos::Llm::ContextBudget` (big results cut to head and tail, the oldest left out in
  steps), while `result[:messages]` keeps them whole.

- Added: `Loop.run(tool_options: { choice:, calls:, concurrency:, workers: })` and the same on
  `Loop.start` (1068). `concurrency: :threads` runs a turn's calls on a
  `Cosmos::Llm::ToolPool` (`workers:`, default 4) with results in call order; the approver is
  still asked one call at a time, before any call of the turn runs, and progress reaches
  `on_event` / `events:` one report at a time. `calls:` caps the calls per turn: the rest get
  an error result (and `on_event(:tool_calls_capped, ...)` plus the `tool_calls_capped`
  instrumentation event) and are left out of the loop guard. `choice:` is the portable
  `Cosmos::Llm::ToolChoice`, forced for the first turn only.
- Added: `exclusive` on `Definition` and as a `Base` class macro, and `Spec#exclusive`
  (written to `to_h` only when set; a Ruby-only field the Rust reader ignores): an exclusive
  tool never runs alongside another call in a `Chat` or a `Loop` with `concurrency:`.
- Changed: `Loop::Run#run_tools` asks the approver about every call of a turn before running
  any of them (it used to run each call right after asking about it). The results, events
  and abort handling are otherwise the same.
- Added: subagents. `Agent.to_tool(**bound_inputs)` is a tool named after the agent that
  takes `task` plus the inputs not bound; each call runs a fresh agent on the task and
  returns its last answer. An agent class also goes wherever a tool goes
  (`chat.with_tools(ResearchAgent)`, `tools ResearchAgent`, `Registry#register`,
  `Loop.run(tools:)`). The subagent's usage is added to the caller's `usage` and shown
  apart in `inherited_usage` under the agent's name; its events carry `parent_chat_id`,
  `root_chat_id`, `parent_call_id` and `subagent` in their context. A question or approval
  the subagent stops on is asked of the caller's person as a question of the tool call
  (an approval becomes a choice of `allow`/`allow_always`/`deny`/`abort`), with the
  subagent's chat kept in its `detail`, so a parent `Chat` waits, survives a reload and
  then picks the subagent up where it stopped. Where nothing can wait the question raises
  `InputRequiredError` (an error result in `Loop.run`); a subagent waiting on a task, or
  nested deeper than `max_depth:` (default 3), raises `Agent::SubagentError`.
- Changed: `Loop.run` charges usage that a tool reports (`InheritedUsage`) to its chat, so
  `result[:usage]` includes a subagent's.

- Added: `Cosmos::Llm::Agent`, a named agent configuration over a `Chat`. Class macros
  mirror the chat's setters (`model`/`provider`, `instructions`, `tools`, `schema`,
  `thinking`, `caching`, `params`, `temperature`, `max_tokens`, `top_p`, `stop`,
  `tool_choice`, `max_steps`, `approval_policy` (or `mode:`), `skills`, `before_request`),
  plus `inputs`, `before_tool_call` / `after_tool_call` / `around_tool_call` (with `if:` /
  `unless:`), `rescue_from` over the loop verbs, and `configure { |chat| }` for the rest.
  A setting is a literal or a block run on each new agent with its inputs in scope;
  subclasses get a copy of their parent's settings. An instance passes the chat API
  through (a method returning the chat returns the agent) and continues a saved chat with
  `new(state:)`.
- Added: `Cosmos::Llm::AgentSpec`, an agent as data in the Rust `AgentSpec` shape (it
  round-trips `cosmos-llm-agent-core`'s `agent_spec.json` golden), plus Ruby-only fields.
  `AgentSpec.load(path)` reads `.json` (a map, a list or `{"agents": [...]}`) and markdown
  with front matter (a port of the Rust reader); `.trongo` raises until there is a Ruby
  binding. `Agent.from_spec(spec, tools:)`, `Agent.load(path, tools:)`,
  `Agent.load_all(path, tools:)` and `Agent.to_spec` convert between the two forms.

- Added: `single_use_approval` (with a block, per call) on `Definition` and as a `Base`
  macro, and `approval_single_use?(input)`, which a `Chat` reads (1072). Such an approval
  is bound to the call's request, checked again before the run and never remembered.
  In `Loop.run` no `allow_always` grant covers such a call, the approver is asked every
  time, and an `allow_always` answer for it raises `ArgumentError`. As in a `Chat`, an
  `ApprovalPolicy` used as the approver can deny such a call but not allow it; only a
  callable approver can.

- Changed: the `messages:` of a `Loop.run` result start with the chat's
  `system_prompt` (instructions plus any `Chat#with_extra_instructions`), the system
  message the model was actually sent, instead of the instructions alone.

- Added: `Loop.run(cancel: token)` / `Loop.start(cancel:)` take a `Cosmos::Llm::CancelToken`
  (1063, Rust `090-loop-interrupts`). Cancelling it from any thread ends the run with the new reason
  `:interrupted` and a `turn_finished` stop `interrupted` (no `error` event): the text a cancelled
  stream showed is kept, the calls of the turn that did not run (or stopped with
  `CancelToken.check!`) answer `Loop::INTERRUPTED` (`"Interrupted by user"`) as an error result, and
  the history validates. The token is set on the chat only while each turn runs, so the result's
  `chat` can be continued. `Executor` lets `Cosmos::Llm::CancelledError` through `rescue_from` and
  the error wrapping, as it does `InputRequiredError`.

- Added: `Tool.halt(result)` (and `Base#halt`) returns a `Tool::Halt`; a tool that returns
  it ends the turn. In a `Chat` the chat stops without another request (`halted?`); in
  `Loop.run` the run ends with reason `:finished` (the Rust `StopReason` a
  `Session::finish` gives), and the result has a new `halted:` key with the halt's text.
  `Executor.outcome` / `Definition#call_outcome` pass a `Halt` through, with its result as an
  `Outcome`.
- Added: `Loop.start(...)` returns a `Loop::Run` with `generate` (one model turn),
  `run_tools` (the turn's calls, then the session, loop guard, budget and step-cap checks),
  `step`, `complete` (the `Loop.run` result hash), `done?`, `reason` and `result`.
  `Loop.run` is `start(...).complete`, with the same events and results as before.
- Changed: each `Loop.run` turn is a `Chat#generate`, not a one-step `Chat#complete`, so a
  run no longer sends a `chat` instrumentation event per turn (its `request` and `usage`
  events still carry the chat id and the turn). Results of a halting call, and of an
  aborted turn, carry `meta[:turn_end]`, so `result[:chat].phase` is `:halted` /
  `:aborted`.
- Added: `requires_approval` / `approval :always | :never | { |input, call| ... }`, `preview`
  and `hints` on `Definition` and as `Base` class macros. A `Cosmos::Llm::Chat` asks before
  running such a call and can be saved and resumed while it waits.
- Added: `Tool.ask` / `Tool.confirm` (and `Base#ask` / `#confirm`): the call pauses in a chat
  and runs again from the top with the answer. `rescue_from` does not catch the question.
- Added: a tool can return a `Tool::Task` and finish it in `resume(task, **input)` (or a
  `resume { |task, input| }` block); `Definition#resume_outcome`.
- Added: `Tool::ApprovalPolicy.new(mode: :read_only | :ask | :full_auto, allow:, deny:)`, a
  small policy by mode after the Rust `PolicyEngine`, for `Chat#with_approval_policy` or
  `Loop.run(approver:)`.
- Added: `Loop.run(approver:)` asks the approver about calls that need approval
  (`LoopApprovals`); `allow_always` grants last for the run and `Decision.abort` ends it with
  reason `:aborted`. A run cannot wait, so without an approver such calls are denied, and a
  tool that asks or returns a task gets an error result.

- Added: array `items` (`parameter :tags, type: :array, items: :string`,
  `array :ids, of: :integer`, or a block for arrays of objects), nested objects
  (`object :address do ... end`), type helpers (`string`, `number`, `integer`, `boolean`,
  `array`, `object`) and `parameters(json_schema)` for a raw input schema. Nested input is
  checked before the tool runs (`Tool::SchemaCheck`, a subset of JSON Schema), and
  problems name their path (`people[1].name: is required`).
- Added: class tools, `class Weather < Cosmos::Llm::Tool::Base`, with the DSL as class
  macros (`description`, parameters, `effect`, `rescue_from`, `timeout`, `idempotent`,
  `billable`, `tool_name`, `namespace`) and `execute` as a method taking keywords.
  The name is the class name without a `_tool` suffix. A `Registry`, `Loop.run` and
  `Cosmos::Llm::Chat` take the class itself.
- Added: with no parameters declared, the schema is inferred from the keywords of
  `execute` (a class tool's method or a DSL block): string parameters, required when the
  keyword is. `tool_call:` is reserved and receives the call being answered.
- Added: `rescue_from Err, with: :method` (or a block): the handler's value is the result,
  sent with `is_error`, unless it returns an `Outcome`.
- Added: `Tool::Outcome`, the result IR (Rust `ToolOutcome` shape: content blocks,
  `is_error`, `display`), and `Definition#call_outcome`, which never raises for bad input
  or the tool's own errors. A tool may return content blocks (`Tool.image`,
  `Tool.image_url`, `Tool.document`, `Tool.attachment(path)`), or text and blocks in an
  Array, for a multimodal result.
- Added: `Tool::Spec`, the data half of a tool (Rust `ToolSpec` shape: parameters as
  `ParameterDef`, `timeout_ms`, `effect`, `idempotent`, `billable`), with
  `Definition#spec` and `Definition.from_spec`.
- Added: `timeout seconds` per tool (raises `Tool::ToolTimeoutError`, rescuable), and
  `Tool.progress(message, value:, total:)` (or `progress` in a class tool), which the loop
  emits as `:tool_progress` and as a `tool_output_delta` AgentEvent.
- Changed: bad arguments, unrescued exceptions and Hash results with a truthy `error`
  come back to the model as `is_error` results. An exception is the JSON
  `{"error": message, "type": class}`, not `"Tool error: Error executing tool ..."`.
  The preset tools' `{ success: false, error: ... }` results are now sent with
  `is_error`.
- Changed: a Hash or Array result is sent to the model as JSON, not Ruby `inspect`.
- Changed: the three schema formats share one lowering. Anthropic schemas now carry
  `default`, and nested `properties`/`items` appear in the OpenAI and Anthropic formats
  (before, only the JSON Schema format had object `properties`). The JSON Schema format
  writes `$schema` once (it was written under both a symbol and a string key).
- Changed: the loop's `:tool` event payload adds `is_error:` and `content:`; the
  `tool_finished` AgentEvent's `result` is the full `Outcome#to_h`.
- Changed: `Tool::Loop.run` runs on a `Cosmos::Llm::Chat` and keeps a provider-neutral
  history of `Cosmos::Llm::Message` values. The client's protocol lowers the history and
  the tool schemas for each request, so the loop sends valid tool turns on every
  provider the client speaks (OpenAI and the other chat-completions providers,
  Anthropic, Gemini), including a scripted client standing in for any of them.
  Before, it picked between an Anthropic and an OpenAI hash format from the provider
  class.
- Changed: `result[:messages]` holds `Message` values (led by the system message when
  `system:` is given), not wire hashes. The result also has `chat:`, the
  `Cosmos::Llm::Chat` the run used, which can be continued.
- Changed: the loop-guard reminder is a user message after the turn's tool results.
  Anthropic and Gemini send it inside the tool-result turn, after the results; chat
  completions sends it as a user message after the `tool` messages.
- Changed: tool results answer the call by the client's own tool-call id (the
  provider's id is `ToolCall#provider_id`), and a result whose tool raised is sent with
  `is_error` set.
- Changed: `client:` must answer `reply` (a `Cosmos::Llm::Client`); other objects raise
  `ArgumentError`.
- Deprecated: `format:` and `schema:` on `Loop.run` are ignored.
