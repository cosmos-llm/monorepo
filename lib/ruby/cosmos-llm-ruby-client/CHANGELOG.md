## [Unreleased]

- Added: a Cloudflare Workers AI provider (`:cloudflare`, alias `:workers_ai`). Chat,
  streaming and embeddings use Workers AI's OpenAI-compatible endpoints under
  `accounts/<id>/ai/v1`. `Cloudflare#extract` and `Client#extract` call the Clairic
  extraction model on the native `ai/run/@cf/cloudflare/clairic` route and return a
  `Cosmos::Llm::Extraction` (typed answers, usage, `truncated`). Cloudflare's `result`
  envelope is unwrapped, and its `errors` list is read for error messages. The account
  id comes from `account_id:`, the `cloudflare` configuration's `account_id`, or
  `CLOUDFLARE_ACCOUNT_ID`; the token from `CLOUDFLARE_API_TOKEN` or
  `CLOUDFLARE_AUTH_TOKEN`. A `base_url:` pointing at AI Gateway works for both routes.
  Egress policies gain an `:extraction` route (Rust: `EgressRoute::Extraction`).

- Added: the `prompt_digest` event is sent (1101 item 5). `Chat#report_prompt_digest(digest,
  previous: nil)` sends a `PromptDigestEvent` with the digest and its drift from the last
  digest the chat reported (or `previous:`, a digest or its `to_h`): `new_session` for the
  first on a chat with no messages, `no_previous` on one with history, else
  `digest.diff(previous)`. It returns the drift hash and keeps the digest
  (`Chat#prompt_digest`, not saved in the state). `Chat#with_prompt_plan(plan)` sets the
  instructions to a context-gem `PromptPlan`'s `render` and reports its `digest`. The
  client does not depend on the context gem (any `render`/`digest`, `to_h`/`diff` will
  do); the payload holds the Rust serde hashes only, section kinds, labels, hashes and
  sizes, never prompt text.

- Fixed: `ContextBudget.truncate` (1065) no longer cuts through an untrusted-content block
  (1138) and leaves it open. When a result holds keyed `<untrusted-content key="…">` blocks
  (the key is read from the first opener that starts a line, and only counts when its closer
  is in the text too), a block the head leaves open is closed before the truncation marker
  and a block the tail starts inside of is reopened after it with `continued="true"`, as the
  Rust `untrusted::repair_cut`. Room for the repair comes out of the head and tail, so the
  cut still fits `max_chars`.

- Added `CancelToken.new(poll:)` (1121): a callable asked at every check of the token or a
  child of it; when it returns a reason the token cancels itself (and its children) with it.
  `Tool::Loop`'s deadlines are such a token, so every place that already checks the cancel
  token (the transport at each stream event and before each attempt, the chat, the tool
  pool, `CancelToken.pause`) honours a run deadline. `wait` returns at once on a due token.
- Changed: a scripted reply's `interval` waits through `Transport.sleeper` when one is set, so
  a test can pace a scripted stream on a fake clock without sleeping.

- `Failure::CATEGORIES` gained `output_contract` (1120): a run that finished without
  delivering the file it declared, as in the Rust `FailureCategory`.

- Added `Cosmos::Llm::Integrity` (1119, the Ruby half of the Rust `integrity` module):
  output-integrity filters for a stream of model text, all built on one `HoldbackScanner`
  (hold any tail that could still become a match, cap the hold, release it as prose on
  `flush`), so the output is the same at every chunk boundary. `RoleSpoofGuard` drops a
  line starting `## user`, `## assistant` or `## system` and everything after it
  (case-sensitive, a non-letter must follow the role word, never across lines, at most 64
  characters held). `MarkerProtocol` renders a prompt section with a per-run nonce, and its
  `MarkerExtractor` strips `<name key="…"/>` markers, reporting each as a `Marker` that is
  `authenticated` only when the key matches, with `fenced` set inside a code block and
  `offset` in bytes of visible text. `StreamFilter` applies them to `StreamChunk`s (`push`,
  `finish`, `wrap`). `StreamChunk` gained `warning` (a `StreamWarning`) and `markers`;
  `MarkerProtocol` and the filtered chunk round-trip the Rust goldens. `Failure::CATEGORIES`
  gained `output_rejected`.

- Added: the `search` and `fetch` egress routes (`lib/TODO/-1138`, as Rust), for tools that
  reach the network to share the client's `Egress::Policy`: a web search is checked against
  the search provider's API root, a fetched page against its origin.
  `Egress.origin(url)` gives `scheme://host[:port]` (userinfo dropped, the default port
  left out), and `Egress.check_page(policy, url)` checks a page by it. The client itself never
  sends these routes.

- Added: human input requests act on their scope and timeout (`lib/TODO/-1134`, the Ruby half
  of the Rust `human_input` module). A `Chat` settles a question without the person when it
  can: from an earlier answer to the same question (`key` and `schema_digest`) in its `scope`,
  found in the transcript (`:run` within the current run, `:conversation` and `:project`
  anywhere in the chat) or in a shared store (`with_human_input(cache:, project:)`, a
  `HumanInput::MemoryAnswerCache` or anything with `get`/`put` of a `HumanInput::CacheKey`);
  with the default when nobody can be asked (`available: false`); or by `on_timeout` once
  `timeout_ms` has passed since it was asked (`:default` and `:skip` resolve, `:abort` fails
  the call). `default_timeout_ms:` / `on_timeout:` apply to questions without a timeout,
  `clock:` injects the time, and `input_deadline_ms` says when to call `complete` again. What
  settled each question is recorded in the call state (`responses`, `errors`, `asked_at`), so
  a reloaded chat agrees. New IRs in the Rust serde shapes: `HumanInputResponse`
  (`responded_by` `user` / `cache` / `default` / `timeout`), `InputError`, `HumanInput::ScopeIds`,
  `HumanInput::CacheKey`, and `HumanInput::Questionnaire` / `Question` / `Collected` / `Draft` /
  `Confirmation` with `HumanInput::Confirmations#confirm`, idempotent by answer digest (the same
  answers return the same confirmation, other answers raise `HumanInput::ConfirmError`
  `conflict`). `HumanInput.respond` is `ask` returning the response (a decline raises
  `HumanInputError`); `HumanInput.collect` asks a questionnaire's open questions in a tool.
  Round-trips the Rust `human_input_request`, `human_input_response`, `input_error`,
  `user_answer`, `questionnaire` and `input_event` goldens.
- Changed: answers are checked as the Rust `validate_answer` checks them (`const`, nested
  `properties`, array `items`; `integer` no longer accepts `1.0`), and the messages read as the
  Rust ones (`$.size: must be one of "s", "m"`). A question answered from the cache or a
  default no longer pauses the call. `InputRequiredError#resolved` carries what a run settled
  without the person; `ToolRun` returns it as a third element of `[:input, ...]`.

- Added `Cosmos::Llm::Media` (1137), the Ruby half of the Rust `cosmos_llm::media` module; each
  IR has the Rust serde shape and round-trips its golden (`media_capability`, `model_info_media`,
  `media_snapped`, `media_job`, `media_error_timeout`, `wait_options`, `prompt_template`).
  - `MediaCapability` (OpenRouter `/videos/models` field names; `from_openrouter_video` reads a
    listing entry), and `MediaRequest#snap`, which is pure and returns a `Snapped` request with
    every `Adjustment` it made: durations to the nearest allowed (ties to the shorter), pixel
    resolutions to tokens by their short side, sizes within their orientation, aspect ratios,
    unlisted frame roles and passthrough parameters dropped, defaults filled. The Rust fixture is
    what snapping produces in Ruby too.
  - `Job`, `JobProgress`, `WaitOptions` (12-minute ceiling, 5-second interval, the setting a
    timeout names, `bounded_by` for a run deadline) and `Media.interrupt_in_flight`.
  - `MediaError`, raisable, with `code` (`Media::Codes`), `subject`, and `retryable` and
    `next_step` that are nil when not proven; `Media.next_step_for` classifies from the code,
    then a real HTTP status, then a proven retry verdict.
  - `PromptTemplate` with inline `{argument name="…" default="…"}` slots (`slots`, `render`,
    `validate`, `attribution`; byte offsets in `bad_slot` errors, as in Rust), `TemplateError`,
    and `Media.load_templates(root)` for `<root>/{image,video}/*.json`, which reports bad files
    instead of failing.
  - The runtime is a separate require, as the Rust `media` feature: `cosmos/llm/media/client`
    gives `MediaClient` and the `JobBackend` contract, `cosmos/llm/media/fake_job_backend` the
    network-free `FakeJobBackend`. `submit` checks egress (route `:media`), refuses a capability
    for another kind, snaps, and calls the backend once: a submit is never retried. `wait`
    reports progress before the first poll, follows `Retry-After`, retries only proven-retryable
    poll failures, checks a poll URL off the provider's origin by its own origin, and past the
    ceiling raises `poll_timeout` naming the elapsed time, last status, ceiling and setting.
    `download` checks route `:media_download` against the asset's origin; `Media.attach_auth?`
    allows credentials only on the provider's own origin. The clock and sleeper are injectable
    and a `CancelToken` stops the wait (not the job). The current context's egress policy
    applies as well as the client's own. There is no real provider backend in Ruby yet.
- Added `ModelInfo#media` (a `Media::MediaCapability`, nil unless described) and
  `ModelInfo#outputs?`, matching the Rust `ModelInfo`.
- Added egress routes `:media` and `:media_download` and `Egress.url_origin`.

- `ApprovalRequest` carries `origin` (the Rust `ToolOrigin` shape), left off the wire for our own
  loop's calls as in Rust: a foreign agent's call (`cosmos-llm-backend`'s ACP client, 1128) is
  `{"type" => "backend", "id", "tool"}`. The digest covers it.

- Added `Cosmos::Llm::RunTimeline` (1124), the Rust `RunTimeline` IR: lifecycle marks
  (`model_call_start`, `first_model_event`, `first_token`, `first_visible_output`,
  `first_tool_call`, `first_tool_start`, `first_tool_result`, `finalize_start`, `run_end`) and
  tool and approval intervals, in microseconds since the run started, filled from events in
  the Rust `AgentEvent` shape. Empty reasoning frames are a model event, not a token or
  visible output. `phases` (versioned by `RUN_PHASE_SCHEMA_VERSION`, 1), `bottleneck`,
  `last_phase`, `time_to_first_token` and `tool_occupancy`, an interval union clipped to the
  active window that carries its `method`. A producer's start time wins over arrival for a
  tool reported after it ended. Round-trips the Rust `run_timeline.json` golden.
  `RunTimeline::Recorder` holds the clock (injectable, monotonic microseconds) and is
  thread-safe. `Chat#with_timeline(recorder)` feeds one from the chat's requests, stream
  chunks and tool runs. New `timeline` instrumentation event (`TimelineEvent`).

- Added `ModelInfo#estimate_cost_status` and `Cost.status_for(pricing)` (1123): an estimate for
  a model with no price is `CostStatus.unpriced(:no_pricing)`, never a zero, as the Rust
  `ModelInfo::estimate_cost_status`. (The rest of 1123's `Usage` provenance, `accounting`,
  `source`, `cost_status` and `uncached_input`, was already here.)

- Added `Chat#rewind_to(size)`: keeps the first `size` messages wherever the cut falls (Rust's
  `history.truncate`), and raises `HistoryError` if that would leave a tool call without its
  result; usage keeps what was spent. `Tool::Loop`'s run-level retry uses it to undo a failed
  attempt (1117).

- Added configuration contexts and typed provider options (1055).
  `Cosmos::Llm.context(name:, **overrides) { |config| }` returns a `ConfigContext`: a copy of
  the default configuration with its own keys, base URLs, default models, transport, egress
  policy, logger and log settings, `redact_error_messages`, attachment limits and converters,
  `assume_model_exists` and model registry (`model_registry` or `models_file`). It offers
  `client`, `chat`, `complete`, `embed`, `models`, `model_info` and `context` (a child), and
  `use { }` makes it current. Clients and chats keep the context they were built in
  (`Client#context`, `Chat#context`, `#with_context`); clients built without one take
  `Cosmos::Llm.current_context`. A client's requests, and a chat's verbs with their tools, run
  with that context current, in fiber storage that threads and fibers started inside inherit,
  so subagents, fallback clients, clients built by tools and `ToolPool` worker threads (which
  also carry it explicitly) all stay on the same tenant. `Tool::Loop` runs its tools in the
  client's context. `Cosmos::Llm.configuration` stays the default context.
- Provider sections are now `ProviderSettings`: only the options the provider class declares
  (`api_key`, `base_url`, `model`/`default_model`, `embedding_model`/`default_embedding_model`,
  plus `config_option` declarations such as OpenAI's `organization` and Azure's `resource_name`
  and `api_version`). An unknown provider (`config.opneai`) or option raises
  `ConfigurationError`; `inspect` masks keys. An env variable naming an unknown option is
  skipped with a warning. The configured `model` is used when a client names none, and
  `embedding_model` for embeddings when no model is given.
- Added the `Cosmos::Llm::Config` IR and config files: `CLLM_CONFIG_FILE`, else
  `~/.config/cosmos-llm/config.{json,yml,yaml}`, read in the order defaults, file, env, code.
  `Configuration#update`, `#load_file`, `#to_config` and `#provider` are new.
- `Configuration#egress_policy` (the Rust `Config`'s global policy) is checked before a
  client's own; both must allow a request.
- Changed: `Cosmos::Llm.chat`, `.complete`, `.embed` and `.models` default the provider to the
  configured `default_provider` rather than always `:openai`, and `.complete` / `.chat` with
  messages accept a configured default model. `Cosmos::Llm.model_registry` is now the current
  context's registry; the shared one is `Cosmos::Llm.shared_model_registry` (the writer is
  unchanged). `Cosmos::Llm.configuration` is built lazily. Provider sections are no longer
  OpenStructs: setting an undeclared option raises, and `respond_to?` on a configuration is
  true only for provider keys.

- With fallbacks, cancellation, toolsets and subagents (1062, 1063, 1074, 1076): every
  request a chat sends, a fallback's included, is built in one place (`ChatRequest`), so it
  gets the context budget (fitted to that route's model window), the relaxed forced tool
  choice, the extra instructions and the toolsets' tools. The tool pool covers toolset tools
  and call caps count them. It checks the run's `CancelToken` before starting each call,
  on whichever thread runs it. After a cancel, finished calls keep their results, and the
  calls that were running or never started are closed as 1063 describes. Each worker gets
  the cancel token, the instrumentation context and the fiber-locals registered with
  `ToolPool.carry` (the subagent depth). Usage that subagents report from worker threads is
  charged to the chat on the caller's thread. `failure.rb` maps `InvalidToolChoiceError`
  explicitly.

- Added `Chat#with_context_budget(per_result:, per_request:, window:, step:,
  chars_per_token:)` and the `Cosmos::Llm::ContextBudget` IR (1065), saved with the chat
  (`ChatSettings#context_budget`). Just before each request the history goes through
  `ContextBudget#fit`, an IR to IR pass; `chat.messages` is never changed. A tool result over
  `per_result` is cut to its head and tail on line boundaries, with a marker line saying how
  much was left out (`ContextBudget.truncate`). Over `per_request`, the oldest results the
  model has already seen are replaced by a one-line note, `step` results at a time (default
  4) so the cut point, and the prompt-cache prefix, move only every few rounds; if that is not
  enough the latest round's results are cut to share the room left. Limits are a share of the
  window (from the model registry, or `window:`) or a token count; sizes are estimated at four
  characters a token. A result a tool already spilled to a file (`"spilled": true`) is never
  cut again. `Chat#context_fit` shows what the next request would cut, and a request that cut
  something sends a `context_trimmed` event (`ContextTrimmedEvent`: token estimates before
  and after, results truncated and left out).

- Added `Chat#with_tool_options(choice:, calls:, concurrency:, workers:, rounds:, around:)`
  (1068). `choice:` (`:auto`, `:none`, `:required`, a tool name or a tool) is a portable
  `Cosmos::Llm::ToolChoice` that every protocol lowers: chat completions `tool_choice`,
  Anthropic `{type: auto|any|none|tool}`, Gemini `toolConfig.functionCallingConfig`, Cohere
  `NONE` / `REQUIRED` (a named tool raises `UnsupportedParameterError` there). A forced
  choice holds for the first request of a turn; requests after tool results go out with
  `:auto`. `calls:` (`:one` or an Integer) caps the calls of one reply: calls past it get an
  error result without running or asking, and a `tool_calls_capped` event is sent; `:one`
  also sends `parallel_tool_calls: false` / `disable_parallel_tool_use: true`.
  `concurrency: :threads` runs a reply's calls on a thread pool (`workers:`, default 4) with
  results recorded in call order; approvals, questions and tasks are still decided per call
  first, a handler with `exclusive?` true runs alone, and each worker gets the chat's
  instrumentation context (`around:` sets up anything else, such as `Thread.current` state).
  `rounds:` makes `complete` raise the new `ToolRoundLimitError` (a `LocalError`, category
  `:limit_reached`) after that many tool rounds; `max_steps` still caps requests quietly.
  `choice:` and `calls:` are saved with the chat (`ChatSettings#tool_calls` is new).
- Added `InvalidToolChoiceError < InvalidRequestError`, raised before sending when a choice
  forces a call and no tool is offered, or names a tool that is not offered.
- Added `Cosmos::Llm::ToolPool`, the ordered thread pool `Chat` and `Tool::Loop` share, and
  `Instrumentation.carrying(context)`.
- **Behaviour changes.** A provider-shaped `tool_choice` the client can read (`'auto'`,
  `'none'`, `'required'`, `'any'`, OpenAI's `{type: 'function', ...}`, Anthropic's
  `{type: 'tool', ...}`) is now lowered for the provider it goes to, so `'auto'` reaches
  Anthropic as `{type: 'auto'}` and Cohere without the field, where both APIs used to reject
  it, and Gemini accepts it instead of raising `UnsupportedParameterError`. Without tools a
  readable `auto` / `none` choice is left out, and a forced one raises
  `InvalidToolChoiceError`. A forced `Chat` tool choice set with `with_tool_choice` no longer
  applies to the requests that answer tool results. A shape it cannot read is sent as
  before.
- Added `Chat#with_toolset(key, source = nil, &block)`: tools worked out again for every
  request from an object that responds to `tools` (or `call`), such as a
  `cosmos-llm-mcp` server whose tools come and go. Like `with_extra_instructions` it is
  kept on the chat object, out of `ChatState`, `to_h` and `Chat#tools`. The calls in a
  reply run on the tools that request offered, and a `with_tools` tool wins over a
  toolset tool of the same name.
- Added the `:mcp` egress route (Ruby-only), which `cosmos-llm-mcp` checks before each
  request to an HTTP MCP server, and the `mcp_server` instrumentation event
  (`Instrumentation::McpServerEvent`: server, transport, status, tools, error class,
  `retry_in_ms`). It is logged at `warn` on an outage.

- Added `Cosmos::Llm::InheritedUsage`: a tool reports usage it spent on the chat's behalf
  (`InheritedUsage.report(usage, source:)`, a subagent's requests) and the chat running
  the tool adds it to `Chat#usage`, kept apart by source in `Chat#inherited_usage`,
  `#inherited_usage_by_source` and `#own_usage` (Rust's inherited ledger entries).
  `Chat#add_inherited_usage(usage, source:)` adds it directly. `ChatState` has a new
  `inherited` field, saved as `inherited_usage` only when there is some, so saved chats
  without it load unchanged.
- Added `HumanInput.recorded`: what earlier runs of the current tool call asked, with
  each question's `detail`, so a tool can keep its state in a question it asks.

- Added single-use approvals (1072). A handler whose `approval_single_use?(input)` is
  true (a sandbox escalation) is gated more strictly: the chat's approval policy can deny
  the call but not allow it, no remembered `allow_always` grant covers it, and
  `approve(remember: true)` / `decide(id, allow_always)` raise `ArgumentError`. An
  approval is recorded with the digest of the request it approved
  (`ApprovalRequest#digest`, in the call's `meta[:call_state]` as `approved`); just
  before the call runs the request is built again, and if its input or preview changed
  the call gets an error result (`ChatInput::CHANGED_AFTER_APPROVAL`) instead of running.
- Added `ApprovalRequest#digest`: `"sha256:<hex>"` of the request's JSON.

- Added `Chat#with_extra_instructions(key, text = nil, &block)` and `Chat#system_prompt`.
  An addition is sent after the instructions on every request but kept on the chat
  object, out of `ChatState`, `to_h` and `messages`, so a skill index (1073) is worked
  out again rather than saved stale. A block is called per request; `nil` removes the
  addition under `key`.

- Attachments (1046): `Chat#ask(text, with:)` and `ask_later(text, with:)` take paths,
  `Pathname`s, IOs, http(s) and `data:` URLs, raw bytes, hashes and blocks.
  `Cosmos::Llm::Attachment.from(source, mime_type:, filename:)` lowers one to an `Image`,
  `Document` or `Audio` block, detecting the MIME type from magic bytes, then the extension
  (`Attachment::MimeType`, no new dependency). Before a request is rendered,
  `Attachment::Preparer` fits every attachment, in messages and tool results, to the protocol
  and the model: URLs the API fetches itself are passed through; others (a PDF or audio URL on
  chat completions) are fetched by the client under its egress policy
  (`Client#attachment_fetcher`, route `:attachment`, `Egress::Policy#check_fetch`, redirects
  rechecked, a 20 MiB cap set by `config.attachment_max_bytes`); a type the protocol cannot
  carry, or one the model registry's `modalities` say the model lacks (skipped with
  `assume_model_exists`), goes through `config.attachment_converters` (keyed by exact type,
  `type/*` and `*`; the shipped converter sends text files as a `<file>`-tagged text block),
  and otherwise raises the new `UnsupportedAttachmentError` (`< InvalidRequestError`, variant
  `unsupported_attachment`). Unreadable sources raise `AttachmentError` (a `LocalError`).
  `Block::Document` has an optional `filename`, sent as the chat-completions `file.filename`.
- **Behaviour changes (1046).** Gemini sends images, documents and audio from tool results as
  parts after the function responses, with a note in the response text; it used to drop them.
  Chat completions moves audio out of tool results, as it already moved images and
  documents. Gemini's legacy hash path lowers `image` / `document` / `audio` and `image_url`
  hashes and raises for other unknown blocks instead of sending empty text. Every protocol
  raises `UnsupportedAttachmentError` (an `InvalidRequestError`, as before) for media it cannot
  carry, now including image types the API rejects (TIFF, SVG, ...) and audio other than
  WAV/MP3 on chat completions, where it used to send them.

- Added cancellation (1063). `Chat#cancel(reason = nil)` is thread-safe and stops the verb running
  on the chat (`complete`, `ask`, `generate`, `run_tools`, `step`), which raises the new
  `Cosmos::Llm::CancelledError` (a `LocalError`, category `:cancelled`, never retried and never a
  fallback). Each verb runs under a `CancelToken`, checked before each request and each HTTP attempt,
  at every stream event (aborting the read), during a retry backoff (which it cuts short) and before
  each tool. The history stays valid: a cancelled stream leaves an assistant message with the text the
  caller saw (`Message#cancelled?`, `finish_reason: "cancelled"`; half-streamed tool calls and
  thinking dropped); a reply that arrives after the cancel is dropped but its usage counted; tool calls
  that did not finish get an `is_error` result (`ChatCancel::CANCELLED_NOT_RUN` /
  `CANCELLED_RUNNING`) marked `turn_end: "cancelled"`. A `cancelled` event
  (`Instrumentation::CancelledEvent`: stage, kept partial, closed calls) is sent.
  `Chat#with_cancel_token(token)` runs every verb under a child of a caller's token; `Chat#running?`.
  `CancelToken` (`cancel`, `cancelled?`, `check!`, `wait`, `child`, and the fiber-local
  `CancelToken.current` / `.with_current` / `.check!` / `.pause`) works without a `Chat` too.
- **Behaviour changes.** `ChatLoop::PHASES` gains `:cancelled` (after a cancel during tools; `complete?`
  is true, `status` is `:idle`). `ToolRun` lets `CancelledError` through instead of turning it into an
  error result. The scripted provider checks the current token before each step and each streamed
  chunk, and `Scripted.error(:cancelled)` now gives a `CancelledError` instead of raising
  `ArgumentError`. `HttpClient#status_for` is a table lookup (same results).

- Added model fallbacks to `Chat` (1062). `chat.with_fallbacks('gpt-4o-mini', { model: 'claude-haiku-4-5',
  provider: :anthropic }, on:, drop_unsupported:, health:)` sends the same request (history, instructions,
  tools lowered for the fallback's protocol, settings) to the next model when one fails with a category that
  implicates the model or its provider (`ChatFallbacks::DEFAULT_ON`: rate limit, server, timeout, network,
  model not found, empty output, invalid response, streaming). Invalid requests, context overflows, content
  filters, configuration, authentication and quota errors are raised as before, and so is any failure after
  stream chunks reached the caller. Signed thinking is stripped for another model by the existing replay
  rule. A fallback that answered takes the rest of that `complete`; each such reply has
  `meta[:fallback_for]`. `drop_unsupported: true` retries the same model once without a parameter it
  rejected (`UnsupportedParameterError`, or a 400 naming the `param`). Each move sends a `fallback` event
  (`Instrumentation::FallbackEvent`) and calls `before_fallback { |event| }`.
- Fallbacks are coordinated with the transport's retries: inside `Transport.with_fallback_ready`, which a
  chat with a fallback left sets, a timeout or failed connection is not retried on the same model and a
  retry wait longer than `Transport::FALLBACK_WAIT_MS` (2 s) stops with `stopped_because: :fallback_ready`.
  `RetryPolicy#decide` takes `fallback_wait_ms:`. The scripted provider follows the same rule.
- Added `ModelHealth` and `HealthMark`, a port of the Rust health registry (`first_healthy`, `mark_failure`,
  TTL marks on an injectable clock, the Rust `health_marks.json` serde shape). A chat given `health:` skips
  degraded models and marks the ones that fail.
- `ProviderUtilities.complete_with_fallback` is deprecated in favour of `Chat#with_fallbacks`; its behaviour
  is unchanged.

- Reworked the error hierarchy so the classes are the ones actually raised (1053).
  `Cosmos::Llm::Error` now means a provider failure and carries `status`, `provider`,
  `code`, `param`, `provider_message` and `retry_after` (seconds, from `Retry-After`), plus
  `retryable?`, `retry_after_ms` and `to_h`. New classes: `ContextLengthExceededError`,
  `ContentFilterError` (both `< InvalidRequestError`), `ServiceUnavailableError` (503) and
  `OverloadedError` (529) (`< ServerError`), `Cosmos::Llm::LocalError` and the
  `Cosmos::Llm::AnyError` module that both roots include. The class comes from the
  provider's error code or type (OpenAI `error.code`, Anthropic `error.type`, Gemini
  `error.status`), else the status, then the shared provider error pattern table refines a
  generic one exactly as `Failure.classify_error` does. `ErrorDetail` is the IR a protocol
  reads from an error response.
- **Behaviour changes.** `ConfigurationError`, `UnsupportedProviderError`, `HistoryError`,
  `InputRequiredError`, `Egress::DeniedError` and the scripted provider's errors are
  `LocalError`s now, so `rescue Cosmos::Llm::Error` no longer catches them (rescue
  `Cosmos::Llm::AnyError` for both). 403 raises `AuthenticationError` (was
  `InvalidRequestError`), 402 `InsufficientQuotaError`, 404 `ResourceNotFoundError` (still an
  `InvalidRequestError`), and an OpenAI 429 with `insufficient_quota` raises
  `InsufficientQuotaError` instead of `RateLimitError`. `UnsupportedOperationError` is an
  `InvalidRequestError` (a `StandardError`) rather than a `NotImplementedError`.
- Errors never keep the request or a response object, and the credentials the request
  carried are scrubbed from their text. `config.redact_error_messages = true` reduces the
  message to status, provider and code and leaves `provider_message` nil.
- Every protocol now refuses options it cannot carry with `UnsupportedParameterError`
  before sending: a top-level `system` on chat completions, Cohere and Hugging Face;
  OpenAI-only sampling options (`seed`, `n`, `frequency_penalty`, ...) on Anthropic; `tools`
  on Hugging Face; and on Gemini, any option it does not lower (`tool_choice`, `system`,
  `safety_settings`, ...), which it used to drop. `stop` is lowered instead of refused or sent
  as is: `stop_sequences` on Anthropic and Cohere, `stopSequences` on Gemini; Cohere gets
  `top_p` / `top_k` as `p` / `k`.
- `Client#with_system` with hash messages prepends a system message instead of sending a
  top-level `system:` that only Anthropic understands. Anthropic hoists every leading
  system message into `system`.

- Added `Providers::OpenAICompatible` (`:openai_compatible`): chat, streaming, embeddings and
  the model list against any chat-completions server at `base_url:` (required), with an
  optional `api_key:` (no `Authorization` header without one), extra `headers:` and
  `stream_usage: false` for servers that reject `stream_options`. Added `Providers::Ollama`
  (`:ollama`), the same with `http://localhost:11434/v1` as its default base URL. Their
  class-level `models` is empty (the list depends on the base URL); ask an instance or
  `Cosmos::Llm.models(:ollama)`.
- Every provider reads `base_url` from its configuration entry, so
  `CLLM__<PROVIDER>__BASE_URL` works for all of them; it wins over the older
  `ANTHROPIC_BASE_URL` / `ISOQUANT_BASE_URL`, and an explicit `base_url:` wins over both.
  Azure OpenAI takes `base_url:` (the deployments root; the deployment is appended).
- Request paths are now joined to the base URL even when a protocol names an absolute one
  (Anthropic's `/v1/messages`, Gemini's `/v1beta/...`), so a base URL's own path prefix is
  kept. Before, `https://gw.example/anthropic` sent to `https://gw.example/v1/messages`.
- Added `assume_model_exists:` on `Client` (and so on `Chat`), kept by `clone_with` and
  `with_provider`, and `Provider#assume_model_exists=`. It skips the model registry's
  capability checks (`structured_output?`, the embedding-model check); costs are still
  priced from the registry.
- `Providers.providers` lists each class by its `slug`.

- Added `Cosmos::Llm::Embedding`, a data-only IR (`vectors`, `model`, `provider`, `usage`,
  with `to_h`/`from_h`): one vector per input, in input order. `Client#embedding(input,
  model:, dimensions:)` and `Cosmos::Llm.embed(input, provider:, model:)` return one; every
  embedding response object also answers `to_embedding` and `usage` (OpenAI-style
  `usage.prompt_tokens`, Cohere's billed input tokens), so embedding calls now send a
  `usage` event after their `request` event.
- `dimensions:` is sent as `dimensions` (chat-completions providers), `outputDimensionality`
  (Google) and `output_dimension` (Cohere); Hugging Face raises `UnsupportedParameterError`.
  Google also lowers `task_type:` and `title:` and raises for any other embedding option.
- Google embeds an Array input through `batchEmbedContents`; it used to send the Array as
  one text to `embedContent`.
- Added `UnsupportedOperationError` (a `NotImplementedError`, with `provider`, `operation`
  and `model`). It is raised for an operation a provider lacks (`embed` on Anthropic or
  Isoquant), and, before anything is sent, for `embed` with a model the model registry
  lists on that provider as a chat model. Unknown models and bare user entries are sent as
  before. `ModelInfo#supports?(:embedding)` / `#embedding?` read the entry's `kind`, and
  `ProviderUtilities.supports_capability?(p, :embeddings)` asks the provider's declared
  operations instead of `respond_to?(:embedding)`, so it is false for Anthropic now.
- Cohere embed requests ask for `embedding_types: ['float']`. Hugging Face
  `EmbeddingResponse#embedding` is the first vector for a batch (it was the whole body;
  `to_a` still is).


- Added the loop verbs to `Chat` (`Cosmos::Llm::ChatLoop`): `ask_later` (stage a user
  message), `generate` (one request, no tools run), `run_tools` (run what the open calls
  allow), `step` (whichever is next) and `complete` (step until complete, waiting, halted or
  `max_steps`); `ask` is `ask_later` + `complete`. `phase` reports `:needs_generate`,
  `:needs_tools`, `:waiting`, `:tool_calls`, `:complete`, `:halted` or `:aborted`, read from
  the transcript alone, so a chat saved between any two verbs continues elsewhere. Also
  `complete?`, `halted?` and `pending_tool_calls`. See `WORKFLOWS.md` for plain-Ruby
  routing, handoff, fan-out and evaluator patterns.
- Added `Cosmos::Llm::ToolHalt`: a tool that returns one answers its call with the halt's
  content and ends the turn without another request once the turn's other calls have their
  results. The result message carries `meta[:turn_end] = "halted"`, so a restored chat is
  halted too; `complete` returns that message.
- Changed: `ask`, `ask_later` and `generate` raise `HistoryError` (kind
  `:dangling_tool_use`) while tool calls of the last turn have no result, instead of
  appending a message that made the history invalid.
- Changed: an aborted turn stays ended. Its results carry `meta[:turn_end] = "aborted"`, and
  a later `complete` makes no request until a new message is added (`status` is `:idle`,
  not `:ready`).
- Changed: `complete` runs the calls it has handlers for even when the same turn also has
  calls without one, then stops (`phase` `:tool_calls`). Before, it sent a request with
  those calls unanswered.
- Added approvals, questions and long-running calls to `Chat` (`Cosmos::Llm::ChatInput`). A
  call whose handler answers `approval_required?(input, call)` true, or that the chat's
  `with_approval_policy { |request| ... }` says to ask about, is not run: `complete` stops,
  `waiting?` is true, `status` is `:waiting`, and `pending_questions` / `pending_approvals`
  list what it waits on. `approve(id, remember:)`, `decline(id, reason:)`, `answer(id, value)`
  and `decide(id, decision)` record the answer and the next `complete` carries on. Calls that
  need nothing still run first. A declined call gets an `is_error` result the model reads; an
  aborted one ends the turn, every open call getting a result.
- The waiting state lives in the transcript: decisions, questions, answers and tasks are
  kept on the assistant message's `meta[:call_state]`, which `ChatState` saves, so a chat
  saved while waiting and restored elsewhere waits on the same things and runs an approved
  tool once. `remember: true` grants are read back from the same place.
- Added `Cosmos::Llm::HumanInput.ask(prompt, choices:/schema:/confirm:)`: a tool asks, the
  call pauses, and once answered it runs again from the top with the answer. Outside a chat
  it raises `Cosmos::Llm::InputRequiredError`. A tool can also return a `Cosmos::Llm::ToolTask`;
  each `complete` hands it to the handler's `resume_outcome` until that returns a result
  (`pending_tasks`).
- Added the IRs, in the Rust serde shapes: `ApprovalRequest`, `ApprovalScope`, `Decision`,
  `ToolHints` (matching the Rust golden files), and `HumanInputRequest` / `UserAnswer` in
  the shape proposed for the Rust human-input requests (plus a Ruby-only `call_id`).
- `tool_call` instrumentation events: a denied or aborted call reports `status: :error`
  (failure `:denied` / `:aborted`); a call that pauses reports nothing until it finishes.

- Added prompt caching. `Chat#with_caching(ttl: '5m' | '1h', key:)` (sticky, saved in
  `to_h`; `with_caching(false)` turns it off) marks, on every request, the tool list, the
  system prompt and the two newest messages, as the Rust `apply_default_cache_breakpoints`
  does; `CompletionRequest#with_default_cache_breakpoints` and
  `Cosmos::Llm::CachePolicy.apply_default_breakpoints` do the same for a bare request.
  `key:` is sent as OpenAI's `prompt_cache_key` on chat-completions requests.
- Anthropic now lowers `CompletionRequest#cache_tools` (`cache_control` on the last tool)
  and keeps a request within four breakpoints, dropping the oldest message hints first,
  then system ones. While any message carries a hint, every message is sent as a block
  array, so a breakpoint moving to a later turn leaves the earlier turns' bytes unchanged.
  OpenRouter forwards message hints as `cache_control` on content parts. Other protocols
  ignore hints; `cache_tools` no longer raises `UnsupportedParameterError` there.
- `Usage#cache_write_long_tokens` (Ruby-only) reads Anthropic's one-hour cache writes, and
  `Cost.for` bills them at twice the input price.
- Tool-call arguments are serialized with their keys in sorted order on chat completions
  and Gemini (`Block.canonical`), so the same call is the same bytes however its hash was
  built. Anthropic `tool_use.input` is sent as the model produced it.

- Added reasoning settings. `Cosmos::Llm::Reasoning` mirrors the Rust `Reasoning`
  (`off`, `effort`, `budget`), plus a Ruby-only `default` (the model's registered default),
  efforts `xhigh` / `max` and `display: :summarized | :omitted`. `Chat#with_thinking`
  (sticky, saved in `to_h`) and `Client#with_thinking` (next request) take `true`, `false`,
  `nil`, an effort name, a token budget or `effort:` / `budget:` / `display:`; the
  `thinking:` request option carries it (an Anthropic-shaped `thinking` hash is still sent
  as it is). Anthropic gets adaptive thinking with `output_config.effort` on Claude 4.6 and
  later and `budget_tokens` before (with `max_tokens` raised above the budget, and
  `temperature` / `top_p` dropped while thinking); chat completions `reasoning_effort`;
  OpenRouter `reasoning`; Gemini `thinkingConfig`. Cohere and Hugging Face raise
  `UnsupportedParameterError`.
- The setting is fitted to the model registry when each request is sent: a model known not
  to reason raises `ConfigurationError` before any HTTP, an effort the model lacks moves to
  the nearest listed one, a budget is clamped to the model's range, and `default` is
  resolved again after `Chat#with_model`.
- Gemini thought signatures are kept, also on function-call parts, and replayed on the part
  that follows them; OpenRouter `reasoning_details` are parsed (also streamed) and replayed.
  `Message#thinking_blocks`; `Message#thinking` is nil when there is no thinking text.
  `Usage#thinking_tokens` reads `reasoning_tokens`.
- Added `split_think_tags: true` (`Client#reply`, `Chat#with_thinking(split_think_tags:)`)
  and `Cosmos::Llm::ThinkTags`: `<think>...</think>` in reply text becomes thinking, also
  when a tag is cut across stream chunks.
- Changed: Gemini's legacy `response.text` / `choices.first.to_s` no longer include
  thought text, and Gemini empty text parts are no longer parsed into empty text blocks.
  `Block::Thinking#inspect` / `RedactedThinking#inspect` redact the signature and payload.

- Fixed the packaged gem: it now ships `data/models.json` and
  `data/provider_error_patterns.json`, copied from the Rust crate by `rake data:sync`, which
  `rake build` and `rake release` run first. Installed outside the repository the gem
  previously had an empty model registry and could not load its failure pattern table. The
  crate's files stay canonical: they are read whenever they exist, and the copies are
  git-ignored. Added `Cosmos::Llm::DataFiles`.

- Added instrumentation events and a logger (`Cosmos::Llm::Instrumentation`).
  `Cosmos::Llm.subscribe(pattern) { |event| }` receives `request` (one per client
  call, retries included), `usage`, `retry_decided` (one per failed HTTP attempt),
  `tool_call` (each tool a `Chat` runs) and `chat` (each `Chat#complete`). Events
  sent inside a chat carry `chat_id` and `turn` in their context. Each payload is
  a data-only IR (`RequestEvent`, `UsageEvent`, `RetryEvent`, `ToolCallEvent`,
  `ChatEvent`, plus `PromptDigestEvent`, which is reserved for the context gem)
  with `to_h`/`from_h`, and holds metadata only: counts, sizes, statuses,
  durations, and error class names, never content or error messages. The
  default instrumenter is a built-in `Bus`, or `ActiveSupport::Notifications`
  (`request.cosmos_llm`, ...) when it is loaded. `Cosmos::Llm.instrumenter=`
  replaces it.
- Added `config.logger`, `config.log_level` (default `:info`) and
  `config.log_bodies` (default off). The logger writes one metadata line per
  event. `log_bodies` adds request and response bodies at `debug`, with every
  credential from the request's headers and query string scrubbed wherever it
  appears. When `cosmos-llm-observe` is loaded, the bodies also pass through
  its `Redactor`.
- `Transport::Retrier#on_attempt=` takes a callback for each failed attempt.

- Added the model registry. `Cosmos::Llm::ModelInfo` mirrors the Rust `ModelInfo` (context
  window, input and output caps, tool, image, reasoning, prompt-cache and structured-output
  flags, modalities, reasoning options, pricing) and `Cosmos::Llm.model_registry` holds about
  950 entries for our providers, from a snapshot built from models.dev
  (`lib/rust/cosmos-llm-rust/data/models.json`, shared with the Rust crate; `rake
  models:refresh` rebuilds it). `find(id, provider:)` matches exact ids, aliases (a bare name
  resolves to each provider's own id, labs before aggregators), normalized ids and dated
  variants. `supports?`, `supporting`, `for_provider`, `register`, `price` and `refresh!`
  (merges live model lists; a provider that fails keeps its entries). A user file at
  `~/.config/cosmos-llm/models.json` (or `CLLM_MODELS_FILE`) is laid over the snapshot.
- `Cost.for` takes a `ModelInfo`; added `Cost.for_model(usage, model)`, `Cost.sum` and
  `Cost#+` (a sum with an unknown part is nil). `ModelInfo#estimate_cost(usage)`.
- Added `Chat#cost` (each reply priced at the model that wrote it), `Chat#model_info` and
  `Client#model_info`.
- `Provider#structured_output?(model)` / `Client#structured_output?` are now false for a
  model the registry says has no structured output; unknown models still follow the wire
  format.
- `Providers::Anthropic.models` lists the registry's current Claude models instead of three
  retired Claude 3 ids.

- Added structured output. `Chat#with_schema` and `Client#with_schema` take a JSON Schema
  hash, a `Cosmos::Llm::Signature` or anything with `to_json_schema` (`nil` removes it), and
  `Message#parsed` reads the reply as JSON, raising the new `Cosmos::Llm::ParseError`
  (with `raw`) when it is not. The schema is a `Cosmos::Llm::ResponseSchema` and travels in
  `CompletionRequest#extra` as an OpenAI-shaped `response_format`, as in the Rust client
  (`CompletionRequest#schema` / `#with_schema`). Chat completions sends it as it is,
  Anthropic as `output_config.format`, Gemini as `responseMimeType` + `responseSchema`.
  `Client#structured_output?` and `Protocol#structured_output?` say whether the wire format
  has it. A `Chat`'s schema is saved in `to_h` (`settings.schema`).
- Changed: a `response_format` a protocol cannot lower now raises
  `UnsupportedParameterError` instead of being dropped or sent as it is. Gemini used to
  drop it; Anthropic, Cohere and Hugging Face used to send it unchanged. Anthropic accepts
  only `json_schema`, Gemini `json_schema` and `json_object`; chat completions still sends
  any `response_format` unchanged.
- Gemini tool and response schemas turn a type list with `"null"` into one type plus
  `nullable: true`, which Gemini requires.

- Changed: `Chat` runs a tool that responds to `call_outcome` (a `Tool::Definition` or
  `Tool::Base` class from cosmos-llm-tool) through it, so the result keeps the tool's
  content blocks (images, documents) and its own error flag. Other callables are run
  as before.
- Changed: chat completions moves documents in a tool result, not only images, into the
  user message after the `tool` messages (the result text notes
  `[file attached in the next message]`). Before, documents were dropped.
- Added the `:scripted` provider (`Cosmos::Llm::Providers::Scripted`) and
  `Cosmos::Llm::TestHelper` (`require 'cosmos/llm/test_helper'`): `stub_replies` scripts
  what the model replies, with `reply`, `tool_call`, `thinking`, `usage`, `error` and
  `chunks`, so code that uses the client can be tested through the real client, tool loop
  and streaming without HTTP fixtures. Replies stream as `StreamChunk`s that add up to the
  non-streamed message; scripted errors (any error class, or a failure category) are
  retried under the transport retry policy as the HTTP transport would; a request past the
  last reply raises `Scripted::ExhaustedError`. While stubbed, every provider slug answers
  from the script unless `intercept: false`.
- Fixed: `CompletionRequest` froze the caller's `messages` array, so `Tool::Loop` raised
  `FrozenError` on its second turn against any real provider.
- Added `Cosmos::Llm::Message` and `Cosmos::Llm::Block` content blocks (text, image,
  document, audio, thinking, redacted thinking, tool use, tool result). `to_h`/`from_h`
  match the Rust client's JSON shape; older hash shapes are still read.
- Anthropic, OpenAI and Google lower `Message` values in `messages:` to their wire
  formats; other providers get chat-completions messages from the client. Hash
  messages pass through unchanged.
- Added `to_message` on Anthropic, Google and chat-completions responses. Tool calls
  get our own ids, with the provider's id kept as `provider_id`.
- Thinking is replayed only to the provider and model that produced it.
- `Client#with_system` sends a leading system message when `messages:` holds
  `Message` values.
- Now requires Ruby 3.2 or later (`Data.define`).
- Split provider from protocol. `Cosmos::Llm::Protocol` subclasses (`Protocols::ChatCompletions`,
  `AnthropicMessages`, `Gemini`, `CohereChat`, `HuggingfaceInference`) turn a
  `Cosmos::Llm::CompletionRequest` into a request body and parse the response;
  `Cosmos::Llm::Provider` subclasses hold the base URL, key and headers. The eleven
  chat-completions providers share one set of response classes; their old names
  (`GroqResponse`, ...) are kept as constants.
- Added `Cosmos::Llm::CompletionRequest`, the request IR, with the Rust client's JSON
  shape. `completion` and `stream` accept one, or the options hash as before.
- Added `Providers.register(:slug, Klass)`.
- Every chat-completions provider now lowers `Message` values itself, including when
  called directly rather than through `Client`.
- Added `UnsupportedParameterError`. Gemini raises it for `stop` and `tool_choice`,
  which it used to drop without a word.
- Changed: Anthropic streaming sends `max_tokens: 1024` when none is given, as
  completion already did. Providers no longer modify the options hash passed in.
  Error messages read the provider's error text from parsed bodies too.
- Deprecated `Cosmos::Llm::Wire`; its modules are now aliases of the protocol classes.
- Added `Cosmos::Llm::Usage`, the normalized usage IR, with the Rust client's JSON shape
  (`prompt_tokens` including cached input, cache read/write and reasoning tokens, the
  charged `cost`, and `accounting` / `source` / `cost_status` provenance). A count or
  cost the provider did not report is nil, never 0. `response.usage` and
  `message.meta[:usage]` now return a `Usage` for every protocol;
  the provider's own hash is `response.raw_usage`. `Usage#[]` still
  reads the old keys for one release. `Usage#+` and `Usage.sum` add nil-aware.
- Added `Cosmos::Llm::Pricing` and `Cosmos::Llm::Cost`: `Cost.for(usage, pricing)` (or
  `usage.estimate_cost(pricing)`) prices a usage per component and is nil when the
  price or the counts are unknown. Removed `ResponseHelpers.estimate_cost` and its
  hardcoded price table.
- OpenRouter requests now send `usage: { include: true }`, so `usage.cost` carries the
  charged figure.
- Changed: streaming yields `Cosmos::Llm::StreamChunk` values (`delta` text, `thinking`
  deltas, `tool_calls` argument fragments, `finish_reason`, `usage`; the Rust client's
  JSON shape) for every protocol, and `stream` returns the assistant `Message`, built by
  `StreamAccumulator` with the same blocks and `meta` a non-streamed call parses. Chunks
  that carry nothing (an OpenAI role preamble, Anthropic `ping`) are no longer yielded.
  `chunk.to_s` is still the text. Tool calls and thinking now stream; tool arguments that
  are not valid JSON when the stream ends raise `ToolCallParseError`
  (`ToolCallTruncatedError` on an early end or the output limit). A mid-stream error
  object raises the mapped error. Chat-completions streams send
  `stream_options: { include_usage: true }` (not Mistral), so the last chunk has usage.
- Fixed: the CLI's streaming chat added chunk objects to a String and failed.
- Added Isoquant provider (`:isoquant`): OpenAI-compatible chat completions, tool calls,
  streaming, and model listing; optional `zero_data_retention:` sends `Isoquant-ZDR: required`.
- Added `Cosmos::Llm::Egress::Policy` (`mode`, `base_urls`, `models`, `deny_routes`, the
  Rust client's JSON shape). The client checks it before every completion, chat, stream,
  embedding and model listing, and raises `Egress::DeniedError` with a typed `Denial`
  without sending anything. Set it with the `egress_policy:` option or
  `Client#with_egress_policy`; the default allows everything. Added `Client#models`, and
  `Cosmos::Llm.models` goes through it.
- Added request timeouts and retries (`Cosmos::Llm::Transport`): `RetryPolicy` with the
  Rust `retry_policy` fields, honouring `retry-after-ms`, `Retry-After` and
  `RateLimit-Reset` up to a cap. Set globally with `configuration.transport` or per
  client with `timeout:`, `open_timeout:`, `max_retries:` or `retry_policy:`
  (`false` turns retries off). Retries are on by default (3 attempts); Rust's are off.
- Changed: requests time out after 300 s (read) and 30 s (connect); before, Net::HTTP's
  60 s read timeout applied. Faraday timeout, connection and SSL errors become
  `Cosmos::Llm::TimeoutError` or the new `ConnectionError`, with the attempts attached.
- A stream is retried only until bytes of a successful response arrive. A
  non-streaming POST is not replayed after a read or write timeout, since the provider
  may already have run and billed it (`stopped_because: :sent_request_timed_out`);
  connect failures and retryable statuses are still retried, and GET is retried as before.
- Added `Cosmos::Llm::Chat`, a conversation object. `Cosmos::Llm.chat(provider:, model:)`
  (no messages) returns one. Settings set with `with_instructions`, `with_temperature`,
  `with_max_tokens`, `with_top_p`, `with_stop`, `with_tool_choice`, `with_params` and
  `with_tools` stick for every turn. `ask(text) { |chunk| }` appends the user message and
  returns the assistant `Message` (streamed when a block is given); tools that respond to
  `call` are run and the model asked again, up to `max_steps` requests. `with_model(id,
  provider:)` switches model or provider mid-conversation. `usage` sums every request.
  `before_request { |body| }` changes the rendered request body; the egress policy is
  checked again afterwards. `truncate_to(index)` drops a turn for edit-and-resend.
- Added `Cosmos::Llm::ChatState` / `ChatSettings`, the chat as data (`to_h` / `from_h`,
  versioned with `v`). A restored chat sends the same request body. Keys, the egress
  policy and transport settings are not stored in it.
- Added `Cosmos::Llm::ToolSchema` (tool schemas in the Rust client's `name` /
  `description` / `input_schema` shape, lowered to OpenAI functions for chat-completions
  protocols) and `Cosmos::Llm::History.validate!` / `HistoryError` (the Rust
  `validate_history` checks).
- Added `Client#reply(params) { |chunk| }`, which returns the assistant `Message` from a
  completion or a stream. `completion` and `chat` still return the response objects.
  `Provider#completion` / `#stream` take a `before_send:` hook.
- Fixed: `Client#clone_with(model:)` ignored the model it was given. It now also keeps
  the provider options (`api_key:`, `base_url:`) on the same provider, and takes
  `provider:` to switch provider while keeping the egress policy and transport settings.
  Added `Client#provider_slug`.
- Changed: Anthropic and Gemini lower a user message that directly follows tool results
  into the same user turn, after the results, so turns keep alternating (the tool loop's
  loop-guard reminder takes this shape). Chat completions still sends it as a separate
  user message after the `tool` messages.

## [0.1.4] - 2024-10-13

- Enhanced version.rb with Version class for semantic version parsing and comparison
- Added comprehensive tests for version functionality

## [0.1.0] - 2024-10-09

- Initial release
