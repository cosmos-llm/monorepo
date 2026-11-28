# Changelog

## Unreleased

### Added

- `Redactor::with_secret(kind, secret)`: a literal rule, ahead of the
  others, for a secret known only at run time (an MCP tool server's per-run
  bearer token).

- `EventRedactor` has an explicit arm for `ToolOrigin::Served`: the backend
  id passes, as for `ToolOrigin::Backend`.

- `crystallize` module: `SourcePacket` (prompt, summary, the last 8
  messages at 2000 characters each, all masked) with `Compression`
  (`before_tokens`, `after_tokens`, `dropped_messages`,
  `preserved_source_id`) and configurable `CrystallizeCaps`.
  `crystallize::from_run` (feature `agent`) builds one from a successful
  run's events through a `Transcript`. JSON and trongo golden files for
  `SourcePacket`.

- `objects` module: `ObjectStore`, a content-addressed body store over any
  `cosmos-llm-cache` store, keyed by sha256. Bodies are frozen when stored
  (`freeze_file` reads the file once), text bodies are masked before they
  are hashed, and binary bodies are marked unredacted and raised to
  `private`. `ObjectRef { sha256, size, media_type, storage, sensitivity,
  redacted }` and the ordered `Sensitivity` (`public` < `internal` <
  `private` < `secret`).
- `record` module: the versioned `EvalRecord` (inputs as inline values,
  object refs or missing snapshots; outputs; prompt digest; model; usage;
  outcome; feedback labels with masked reasons; completeness `Reason`s),
  built only through `RecordBuilder`, which masks everything it is given.
  `rescrub` re-masks a record from elsewhere.
- `recorder::EvalRecorder` (feature `agent`): builds an `EvalRecord` from a
  run's events (final answer merged and masked whole, usage, outcome from
  `RunVerdict` or `Error`). Tool payloads are never recorded.
- JSON and trongo golden files for `EvalRecord` and `ObjectRef`.
- Depends on `cosmos-llm-cache`.

- `EventRedactor` passes `AgentEvent::DeadlineReached` through: it carries
  only which limit passed and its length.

- `EventRedactor` arms for `AgentEvent::Marker` (attribute values redacted
  as text) and `AgentEvent::RunVerdict` (todo items redacted as text, the
  contract's path and detail masked).

- `EventRedactor` passes `AgentEvent::StreamWarning` through unchanged: its
  detail is the filter's own wording, and the dropped text is never on it.


- `EventRedactor` has explicit arms for the human input events:
  `InputRequested` redacts its prompt and masks the strings in its schema,
  default and detail; `InputResolved` masks the answer values; `InputFailed`
  masks a decline reason or validation message.

- `EventRedactor` handles `AgentEvent::SessionReseeded`: the backend id
  passes, and a reason outside the known codes is masked.

- `export`: `TraceEvent` (stable `id`, `run_id`, `seq`, `kind`:
  `task_run | child_agent | model_call | tool`, `observation_id`,
  `event_type`, optional `timestamp_ms`, redacted `body`), and
  `event_id(purpose, type, body_id)`, a SHA-256 over a fixed recipe so a
  re-export repeats every id. `ExportBatch` can only be built through a
  redacting path and has no `Deserialize`.
- `Exporter` trait (`name`, `render`, `export`), returning one `Delivery`
  (`delivered` | `dropped` with a `DropReason`) per event and never failing
  the run. `DeliveryState` records `{idempotency_key, status, attempts}` per
  id so delivered ids are skipped. `ExportHub` fans a batch out.
- `JsonlExporter` (writer or `append(path)`, with a schema header line) and
  `MemoryExporter`.
- `Shadow` with `primary | dual | candidate` modes: `dual` sends through the
  primary and reports `matched | mismatch(diff) | render_failed` for the
  candidate's locally built payload, without sending it.
- `export::langfuse`: the ingestion mapping, `interpret` (207 per-event
  errors, retry only on 429/5xx) and `LangfuseExporter` over a host
  `HttpTransport`. No HTTP client is bundled.
- `Feedback` (score, reason, stable id per run and name) exported as a
  `score` event with its reason masked, and `FeedbackLabel` for eval
  records.
- Feature `agent`: `trace::TraceBuilder`, which redacts each `AgentEvent`
  through `EventRedactor` after merging adjacent deltas, and
  `transcript::Transcript` / `export_jsonl`, a readable JSONL transcript.
- `EventRedactor` passes `AgentEvent::Timeline` through unchanged.
- Golden files for `TraceEvent`, `Delivery`, `DeliveryState`, `Feedback`,
  `FeedbackLabel`, `ShadowOutcome` and the transcript.

- `RuleSet` / `RuleSpec` (`kind`, `pattern`, optional `validator` and
  `boundary`): redaction rules as a data-only serde IR. The built-in set is
  `data/redaction_rules.json` (rules version `2026-11-27.1`), with a
  TrongoScript twin, covering Langfuse, Anthropic, OpenAI, GitHub, AWS,
  Google, Slack and Stripe keys, JWTs, bearer tokens, API keys in headers and
  query strings, emails, IPv4 addresses, phone numbers, and Luhn-checked card
  numbers. Home-directory path rules are kept separately.
- `Redactor { rules, path_rules, version }`: `redact` returns the text with
  `[REDACTED:<kind>]` placeholders and per-kind counts, and is idempotent.
  `redact_paths` and `mask` add home-path masking.
- `PayloadPolicy`: `pass`, `mask` or `drop` per tool name, defaulting to
  `drop` with a `[REDACTED:tool_<direction>:<family>]` placeholder.
  `tool_family` maps any name onto a fixed list of families, so placeholders
  never echo a raw tool name. `PayloadPolicy::builtin` masks the coding-tools
  shell and file tools.
- `events::EventRedactor` (feature `agent`): redacts
  `cosmos_llm_tool::AgentEvent`s for export.
- `tests/fixtures/redaction.json`: shared input/output fixtures for the rules.
  The Ruby gem `cosmos-llm-observe` (`lib/ruby/cosmos-llm-ruby-observe`) reads
  this file and `data/redaction_rules.json` from here, so this crate holds the
  canonical copies. Cases cover where the two regex engines could disagree:
  Unicode white space, word boundaries and case folding, and non-ASCII digits.
