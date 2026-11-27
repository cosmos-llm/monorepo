# cosmos-llm-observe

Redaction for anything that leaves the process as a log, trace or export.
Run text through a `Redactor` before it is written anywhere, and run tool
payloads through a `PayloadPolicy`.

```rust
use cosmos_llm_observe::Redactor;

let r = Redactor::builtin();
let (text, counts) = r.redact("LANGFUSE_SECRET_KEY=sk-lf-1a2b3c4d5e6f7a8b9c0d");
assert_eq!(text, "LANGFUSE_SECRET_KEY=[REDACTED:langfuse]");
assert_eq!(counts["langfuse"], 1);
```

## Secrets and PII

Every match becomes `[REDACTED:<kind>]`, so a reader can see what was removed
without getting it back. `redact` returns per-kind counts for an audit
summary, and running it on its own output changes nothing.

Rules run in order, and each one runs on the previous one's output, so the
specific shapes go first. A Langfuse key (`sk-lf-…`) is reported as
`langfuse` and an Anthropic key (`sk-ant-…`) as `anthropic`, not as a generic
`openai` `sk-` key.

| Kind | Matches |
|---|---|
| `langfuse`, `anthropic`, `openai` | `pk-lf-`/`sk-lf-`, `sk-ant-`, `sk-` keys |
| `github` | `ghp_`/`gho_`/`ghs_`/`ghu_`/`ghr_` and `github_pat_` tokens |
| `aws_access_key` | `AKIA…`/`ASIA…` access key ids |
| `google_api_key` | `AIza…` and `AQ.…` keys |
| `slack`, `stripe` | `xox?-` tokens; `sk_`/`pk_`/`rk_` live and test keys |
| `jwt` | `eyJ….eyJ….…` |
| `bearer` | the token after `Bearer` (the scheme is kept) |
| `api_key_query` | `?key=`, `&api_key=`, `&token=`, … values |
| `api_key_header` | `x-api-key:`, `api_key=`, `"api_key": "…"` values |
| `email`, `ipv4`, `phone` | addresses, dotted quads, US-style phone numbers |
| `card` | 13–19 digit runs that pass the Luhn check |

The rules are lexical. They find well-shaped tokens, not names, addresses, or
secrets with no fixed form. A 16-digit number that fails the Luhn check is an
order id, not a card, and is kept.

`mask` also replaces home-directory paths (`/home/<user>/…`, `/Users/<user>/…`,
`/root/…`, `C:\Users\<user>\…`) with `[REDACTED:local_path]`. Plain `redact`
leaves paths alone.

## The rules file

The built-in rules are `data/redaction_rules.json`, compiled in with
`include_str!`, and `data/redaction_rules.trongo` holds the same data as
TrongoScript. The file is meant to be shared with the Ruby gem, so the
patterns use only syntax both regex engines read the same way: no
look-around, `[0-9]` rather than `\d`, inline flags only at the start, and
`(?<secret>…)` to replace only part of a match. A rule may add a
`"validator": "luhn"` or a `"boundary": "digit"` (no digit right before or
after the match) where a look-around would otherwise be needed.

`tests/fixtures/redaction.json` lists sample inputs with the output and counts
the rules must produce. Both implementations run it.

Load your own rules with `Redactor::new(rule_set)`.

## Tool payloads

Tool arguments and results can hold anything: file contents, command output,
a third-party MCP server's data. A `PayloadPolicy` picks one action per tool
name:

- `pass`: keep the payload.
- `mask`: lexical redaction plus home-path masking.
- `drop`: replace the payload with `[REDACTED:tool_input:<family>]` (or
  `tool_output`).

Tools the policy does not list get its `default`, which is `drop`.
`PayloadPolicy::builtin()` masks the shell and file tools from
`cosmos-llm-coding-tools` (`bash`, `read`, `write`, `edit`, `grep`, …) and
drops the rest.

```rust
use cosmos_llm_observe::{Direction, PayloadPolicy, Redactor};
use serde_json::json;

let policy = PayloadPolicy::builtin();
let (v, _) = policy.redact_value(
    &Redactor::builtin(),
    "mcp__crm__lookup_customer",
    Direction::Input,
    &json!({"email": "bob@example.com"}),
);
assert_eq!(v, json!("[REDACTED:tool_input:mcp]"));
```

Tool names are untrusted too, since a custom name can hold a path or an id.
Placeholders carry a family from a fixed list (`shell`, `file_read`,
`file_write`, `search`, `web`, `think`, `mcp`, `unknown_tool`) and never the
raw name.

The policy is plain serde data:

```json
{"default": "drop", "tools": {"bash": "mask", "calculator": "pass"}}
```

## Agent events

With the `agent` feature, `events::EventRedactor` takes
`cosmos_llm_tool::AgentEvent`s and returns copies that are safe to export.
Model and user text is redacted, tool payloads follow the policy, and tool
names the policy does not list are replaced by their family. It remembers
which tool each call id belongs to; a payload for an unknown call is dropped.

Streaming deltas are redacted one at a time, so a secret split across two
deltas is missed in both. The complete arguments (`ToolCallReady`) and result
(`ToolFinished`) are redacted whole.

## Exporting traces

An `Exporter` takes an `ExportBatch` and returns one `Delivery` per event:
`delivered`, or `dropped` with a typed reason (`io`, `encode`, `rejected`,
`retries_exhausted`, `transport`). It never fails the run.

A batch can only be built through a redacting path, so nothing reaches an
exporter unredacted:

- `trace::TraceBuilder` (feature `agent`) runs each `AgentEvent` through an
  `EventRedactor`. Adjacent deltas of one stream are merged first and
  redacted whole, so a secret split across deltas is caught.
- `Feedback::to_batch` masks the reason.
- `ExportBatch::masked` masks every string in bodies from anywhere else.

Each `TraceEvent` id is
`sha256("cosmos-llm-observe/event/v1\n{purpose}\n{type}\n{body_id}")`, with
`body_id` = `{run_id}/{seq}`, so exporting the same run twice yields the same
ids. Exporters keep a `DeliveryState` (`{idempotency_key, status, attempts}`
per id, serializable) and skip ids already delivered.

```rust,ignore
let redactor = EventRedactor::new(Redactor::builtin(), PayloadPolicy::builtin());
let mut trace = TraceBuilder::new("run-1", redactor);
for event in &events { trace.push(event); }

let mut hub = ExportHub::new().with(JsonlExporter::append("trace.jsonl")?);
hub.export(&trace.take_batch());
hub.record_feedback(&Feedback::thumbs("run-1", false, Some("wrong file".into())), &Redactor::builtin());
```

| Exporter | Notes |
|---|---|
| `JsonlExporter` | Header line `{"type":"header","schema":"cosmos-llm-trace","v":1}`, then one event per line. `append(path)` writes the header only to an empty file. |
| `MemoryExporter` | Clones share one store; for tests and in-process consumers. |
| `langfuse::LangfuseExporter` | Maps events to `event-create` and scores to `score-create`. Retries only 429 and 5xx; reads a 207's per-event errors. Sends through a host-provided `HttpTransport`; no HTTP client is bundled. |
| `Shadow` | `primary`, `dual` or `candidate` mode. `dual` sends through the primary, builds the candidate's payload locally, and records `matched` or `mismatch` with a diff of JSON pointers. |

There is no OTLP exporter yet; one would implement `Exporter` the same way.

`Feedback` (±1 plus a reason, named `user_rating` by default) has a stable
id per run and name, so re-scoring replaces the earlier score, and
`label()` gives a `FeedbackLabel` for eval records.

## Transcripts

`transcript::Transcript` (feature `agent`) writes a readable JSONL
transcript: a header (`cosmos-llm-transcript`, `v: 1`), then `user`, `text`,
`thinking`, `tool_call`, `tool_result` and `error` lines. Adjacent text and
reasoning deltas become one block each, tool calls and results are kept
whole (subject to the payload policy), and telemetry is dropped. It is the
readable sibling of the session log, not a replacement.

## Features

| Feature | Default | Adds |
|---|---|---|
| `trongo` | yes | `trongo::from_trongo` / `to_trongo` for the IRs |
| `agent` | no | `events::EventRedactor`, `trace::TraceBuilder`, `transcript` (pulls in `cosmos-llm-tool`) |

## License

MIT
