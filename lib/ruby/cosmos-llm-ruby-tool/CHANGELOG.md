## [Unreleased]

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
