# Changelog

## Unreleased

### Known secrets (1132)

- `Redactor#with_secret(kind, secret)` returns a copy that redacts one
  literal value before every other rule, as the Rust
  `Redactor::with_secret`: the backend gem registers its MCP tool server's
  per-run bearer token this way.

### AG-UI encoder (1135)

- `AgUi::Encoder` lowers events in the Rust `AgentEvent` shape (`Tool::Loop.run(events:)`,
  cosmos-llm-backend's normalizers) into AG-UI 1.0 `Frame`s numbered with a per-run `seq`, as
  the Rust `cosmos-llm-agent-core` `AgUiEncoder` does, byte for byte: the Ruby test encodes the
  Rust test's recorded run and matches the `ag_ui_run.json` golden. Approvals and questions are
  `ACTIVITY_SNAPSHOT`s, events with no AG-UI counterpart are `CUSTOM` `cosmos.<type>`, and
  `finish` decides `RUN_FINISHED` (outcome `success`, `interrupt` or `cancelled`) or
  `RUN_ERROR`. Every known type is listed in `NATIVE_TYPES` or `CUSTOM_TYPES`; a test fails if
  an `AgentEvent` variant in the Rust source, or a type the Ruby tool loop or backend gem
  emits, has no encoding. An unknown type is sent whole as `CUSTOM`. `redactor:` (an
  `AgentEventRedactor`) runs before encoding.
- `AgUi.frames_after(frames, seq)` and `Frame#to_sse` for resuming with `Last-Event-ID`.
- `AgUi::SseBody`, a Rack response body that streams a run as Server-Sent Events from any
  `#each` of events (a live queue included) and skips frames a reconnecting client has seen;
  `AgUi.rack_response`, `AgUi.last_event_id(env)` and `SSE_HEADERS`. The README shows it in a
  Rails `ActionController::Live` action. No Rack or Rails dependency.

### Run crystallization (1115)

- `SourcePacket`, `PacketMessage`, `Compression` and `CrystallizeCaps`: a run compressed for a
  proposal pipeline, masked, with the last 8 messages at 2000 characters each by default and what
  compression dropped recorded. The id matches Rust's; round-trips the `source_packet.json` golden.
- `Crystallize.from_run` builds a packet from a successful run's events through a `Transcript`,
  so tool payloads follow the payload policy; any other run gives nil.

### Eval records (1114)

- `ObjectStore`, `ObjectRef` and `Sensitivity`: content-addressed bodies for eval records. Text
  bodies are masked before they are hashed; binary bodies are kept and raised to `private`.
  `freeze_file` reads a file once, so a later write does not change the reference. Memory and disk
  backends. `ObjectRef` round-trips the Rust `object_ref.json` golden, sha256 included.
- `EvalRecord`, built only by `RecordBuilder` and `EvalRecorder` (`new` is private), both of which
  mask every string. `completeness` names what is missing (`prompt_identity_missing`,
  `snapshot_incomplete`, `trace_not_materialized`, `outcome_missing`, `model_missing`);
  `add_feedback` adds a masked `FeedbackLabel`; `rescrub` masks a record from elsewhere. Round-trips
  the Rust `eval_record.json` golden.
- `EvalRecorder` builds a record from `AgentEvent`-shaped events: the last turn's text (masked
  whole), the running usage, and the outcome from `run_verdict` (`Observe.outcome_of`) or `error`.

### Trace export (1125)

- `AgentEventRedactor`: the Rust `EventRedactor` for events in the `AgentEvent`
  shape (`Tool::Loop.run(events:)`), remembering each call's tool so its
  payloads follow the `PayloadPolicy`; unknown event types are masked.
- `TraceEvent`, `ExportBatch` (built only by redacting paths), and
  `Observe.event_id`, byte-identical to the Rust recipe. `TraceBuilder` merges
  adjacent deltas before redacting and maps turns, attempts and tool calls to
  observations as Rust does.
- `Delivery`, `DropReason`, `DeliveryState`; `JsonlExporter`, `MemoryExporter`,
  `Shadow` (`:primary`, `:dual`, `:candidate`) with `ShadowOutcome` /
  `DiffEntry`, and `Langfuse` (mapping, 207 handling, retry rules) over a host
  transport. `ExportHub` fans out, keeps a raising exporter out of the run, and
  subscribes to the instrumentation bus (`BusTrace`, Ruby-only).
- `Feedback` / `FeedbackLabel`, and `Transcript` with `export_jsonl`.
- Tests round-trip the Rust crate's `trace_event`, `delivery`,
  `delivery_state`, `feedback`, `feedback_label`, `shadow_outcome` and
  `transcript` goldens, and port its exporter tests.

### Fixed

- The packaged gem ships `data/redaction_rules.json`, copied from the Rust
  crate by `rake data:sync`, which `rake build` and `rake release` run
  first. Installed outside the repository the gem previously could not load
  its built-in rules. The crate's file stays canonical: it is read whenever
  it exists, and the copy is git-ignored. Added `Observe::DataFiles`.

### Added

- `RuleSet` / `RuleSpec` (`kind`, `pattern`, optional `validator` and
  `boundary`): redaction rules as `Data` values with the Rust serde shape.
  The built-in set is read from the Rust crate's
  `data/redaction_rules.json`, so both languages run the same rules.
- `Redactor`: `redact` returns the text with `[REDACTED:<kind>]`
  placeholders and per-kind counts, and is idempotent. `redact_paths` and
  `mask` add home-path masking. Patterns compile under `(?u)` so `\s`, `\d`
  and `\w` match Rust's Unicode classes.
- `PayloadPolicy`: `pass`, `mask` or `drop` per tool name, defaulting to
  `drop` with a `[REDACTED:tool_<direction>:<family>]` placeholder.
  `tool_family` maps any name onto a fixed list of families.
- `EventRedactor`: redacts `Cosmos::Llm::Tool::Loop` `on_event` events.
- Tests run the Rust crate's `tests/fixtures/redaction.json` and
  `tests/golden/payload_policy.json`.
