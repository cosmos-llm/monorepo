# cosmos-llm-observe

Redaction for anything that leaves the process as a log, trace or export.
Run text through a `Redactor` before it is written anywhere, and run tool
payloads through a `PayloadPolicy`.

This is the Ruby half of the Rust crate
[cosmos-llm-observe](../../rust/cosmos-llm-observe). Both read the same rules
file and run the same fixtures.

## Installation

```ruby
gem 'cosmos-llm-observe'
```

## Usage

```ruby
require 'cosmos/llm/observe'

r = Cosmos::Llm::Observe::Redactor.builtin
text, counts = r.redact('LANGFUSE_SECRET_KEY=sk-lf-1a2b3c4d5e6f7a8b9c0d')
text   # => "LANGFUSE_SECRET_KEY=[REDACTED:langfuse]"
counts # => { "langfuse" => 1 }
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
order id, not a card, and is kept. The phone rule makes separators optional,
so a bare 10-digit run such as a Unix timestamp is redacted too.

`mask` also replaces home-directory paths (`/home/<user>/…`, `/Users/<user>/…`,
`/root/…`, `C:\Users\<user>\…`) with `[REDACTED:local_path]`. Plain `redact`
leaves paths alone.

Input that is not valid UTF-8 is read as UTF-8 with bad bytes replaced by
U+FFFD, and the output is always UTF-8.

## The rules file

The rules and fixtures belong to the Rust crate, and this gem reads them from
there; there is no checked-in Ruby copy to keep in sync:

| File | Holds |
|---|---|
| `lib/rust/cosmos-llm-observe/data/redaction_rules.json` | the built-in rules (`RuleSet`) |
| `lib/rust/cosmos-llm-observe/tests/fixtures/redaction.json` | inputs with the output and counts both implementations must produce |
| `lib/rust/cosmos-llm-observe/tests/golden/payload_policy.json` | `PayloadPolicy.builtin` |

`Cosmos::Llm::Observe::BUILTIN_RULES_PATH` points at the rules file. In a
checkout of the monorepo (including Bundler's `github:` source) that is the
crate's file. A packaged gem ships a copy in its own `data/`: `rake build`
(and so `rake release`) first runs `rake data:sync`, which copies the rules
file in. The copy is git-ignored and listed explicitly in the gemspec, so a
plain `gem build` without it fails. At runtime the crate's file wins when it
exists and the gem's copy is read otherwise (`Observe::DataFiles`). The test
fixtures are not shipped.

The patterns are written for Rust's `regex` crate and use only syntax that
Onigmo reads the same way: no look-around, `[0-9]` rather than `\d`, inline
flags only at the start, and `(?<secret>…)` to replace only part of a match.
A rule may add `"validator": "luhn"` or `"boundary": "digit"` (no digit right
before or after the match) where a look-around would otherwise be needed.

The one difference the gem papers over: Ruby's `\s`, `\d` and `\w` are ASCII
by default and Rust's are Unicode, so every pattern is compiled under `(?u)`.
`\b` and `(?i)` case folding are Unicode-aware in both. The shared fixtures
include cases for each (a no-break space ending a query value, an em space
ending a path, a Kelvin sign matching `(?i)k`, Arabic-Indic digits that are
not a phone number). If you write your own rules, also avoid `^`/`$` (line
anchors in Ruby, text anchors in Rust) and the `s`/`m` flags, which mean
different things in the two engines.

Load your own rules with `Redactor.new(rule_set)`, where `rule_set` is a
`RuleSet` or its hash shape:

```ruby
Cosmos::Llm::Observe::Redactor.new(
  'v' => 1, 'version' => 'local.1',
  'rules' => [{ 'kind' => 'ticket', 'pattern' => 'TKT-[0-9]+' }]
)
```

## Tool payloads

Tool arguments and results can hold anything: file contents, command output,
a third-party MCP server's data. A `PayloadPolicy` picks one action per tool
name:

- `:pass` keeps the payload.
- `:mask` applies lexical redaction plus home-path masking.
- `:drop` replaces the payload with `[REDACTED:tool_input:<family>]` (or
  `tool_output`).

Tools the policy does not list get its `default`, which is `:drop`.
`PayloadPolicy.builtin` masks the shell and file tools (`bash`, `read`,
`write`, `edit`, `grep`, …) and drops the rest.

```ruby
Observe = Cosmos::Llm::Observe

policy = Observe::PayloadPolicy.builtin
value, counts = policy.redact_value(
  Observe::Redactor.builtin, 'mcp__crm__lookup_customer', :input,
  { 'email' => 'bob@example.com' }
)
value  # => "[REDACTED:tool_input:mcp]"
counts # => { "tool_input" => 1 }
```

Tool names are untrusted too, since a custom name can hold a path or an id.
Placeholders carry a family from a fixed list (`shell`, `file_read`,
`file_write`, `search`, `web`, `think`, `mcp`, `unknown_tool`) and never the
raw name. `policy.safe_tool_name(name)` gives the name when the policy lists
it, and its family otherwise.

The policy is plain data with the Rust serde shape:

```ruby
Observe::PayloadPolicy.from_h('default' => 'drop', 'tools' => { 'bash' => 'mask', 'calculator' => 'pass' })
Observe::PayloadPolicy.builtin.with_tool('calculator', :pass).to_h
```

## Tool-loop events

`EventRedactor` sits in front of the `on_event` callback of
`Cosmos::Llm::Tool::Loop.run`. Assistant text is redacted, tool inputs and
results follow the policy, and tool names the policy does not list are
replaced by their family. Counts accumulate in `#counts`.

```ruby
events = Observe::EventRedactor.new
Cosmos::Llm::Tool::Loop.run(
  client: client, tools: tools, user: msg,
  on_event: events.wrap(->(kind, payload) { logger.info([kind, payload]) })
)
events.counts # => { "email" => 2, "tool_input" => 1, ... }
```

## Trace export

`Loop.run(events:)` writes the run's events in the Rust `AgentEvent` shape.
`TraceBuilder` turns them into redacted `TraceEvent`s: every event goes
through an `AgentEventRedactor` (the Rust `EventRedactor`), adjacent deltas
are merged first so a secret split across two of them is still caught, and
each event gets a stable id,
`sha256("cosmos-llm-observe/event/v1\n{purpose}\n{type}\n{run_id}/{seq}")`,
the same bytes Rust computes. Exporting a run twice repeats every id.

```ruby
Observe = Cosmos::Llm::Observe

trace = Observe::TraceBuilder.new('run-1')
result = Cosmos::Llm::Tool::Loop.run(client: client, tools: tools, user: msg, events: trace)

hub = Observe::ExportHub.new
                        .with(Observe::JsonlExporter.append('traces.jsonl'))
                        .with(Observe::Langfuse::Exporter.new(my_transport))
hub.export(trace.take_batch) # => [["jsonl", [Delivery, ...]], ["langfuse", [...]]]
hub.record_feedback(Observe::Feedback.thumbs('run-1', false, 'edited the wrong file'))
```

- An `ExportBatch` is only built by a redacting path (`TraceBuilder`,
  `Feedback#to_batch`, `BusTrace`, or `ExportBatch.masked`).
- An exporter's `export(batch)` returns one `Delivery` per event, delivered
  or dropped with a typed `DropReason`, and never raises into the run;
  `DeliveryState` (`{idempotency_key, status, attempts}` per id) skips what
  was already delivered and can be saved and reloaded.
- `JsonlExporter` writes a `{"type":"header","schema":"cosmos-llm-trace","v":1}`
  line, then one event per line. `MemoryExporter` keeps events in process.
- `Langfuse::Exporter` holds the network-free half of Langfuse ingestion
  (`event-create` / `score-create` mapping, per-event errors in a 207,
  retries only on 429 and 5xx) and sends through a transport you provide:
  any object with `post_json(path, body)` returning a `Langfuse::Response`.
- `Shadow.new(primary, candidate)` sends through the primary and, in `:dual`
  mode, compares the candidate's locally built payload (`matched` or
  `mismatch` with JSON-pointer paths) without sending it.
- `ExportHub#subscribe(Cosmos::Llm, run_id:)` exports the instrumentation
  bus's events (which carry no content) as they arrive.
- `Feedback` is a score event with one id per run and name, and a
  `FeedbackLabel` for eval records.
- `Transcript` (and `Transcript.export_jsonl(prompt, events)`) writes a
  readable JSONL transcript: merged text and thinking blocks, whole tool
  calls and results, telemetry dropped.

The IRs round-trip the Rust crate's `tests/golden/*.json`. There is no OTLP
exporter yet, in either language.

## Eval records

An `EvalRecord` is a finished run as a devset candidate: inputs by field,
outputs, the prompt digest, the model, usage, the outcome, feedback labels,
and `completeness`, which lists what is missing (`prompt_identity_missing`,
`snapshot_incomplete`, `trace_not_materialized`, `outcome_missing`,
`model_missing`). Records are built only by `RecordBuilder` and
`EvalRecorder`, and both mask every string they are given.

```ruby
store = Observe::ObjectStore.disk('tmp/objects')
record = Observe::EvalRecord.builder('run-1')
                            .input('question', 'Summarize the notes for bob@example.com')
                            .freeze_file('notes', store, 'notes.md', 'text/markdown')
                            .prompt_digest(digest).model('claude-sonnet-4-5').outcome(:success).traced
                            .build
record.inputs['notes'].object  # => #<data ObjectRef sha256="7831…", redacted=true, ...>

recorder = Observe::EvalRecorder.new('run-2')
recorder.builder { |b| b.input('question', msg).model(model).prompt_digest(digest) }
Cosmos::Llm::Tool::Loop.run(client: client, tools: tools, user: msg, events: recorder)
recorder.finish  # the answer, usage and outcome, from the events
```

Attachments are `ObjectRef`s into a content-addressed `ObjectStore`, never
bytes in the record. A body is read once when frozen, so overwriting the file
later changes nothing. Text bodies are masked before they are hashed; binary
bodies are kept as given and raised to `:private`, so cosmos-llm-evaluate's
`Dataset.from_records` leaves them out unless promoted.

## Run crystallization

A `SourcePacket` is a finished run compressed for a proposal pipeline: the
prompt, a summary, and the last 8 messages at 2000 characters each
(`CrystallizeCaps`), every string masked. `compression` records the token
estimate before and after, how many messages were dropped, and the run that
still holds the originals.

```ruby
packet = Observe::Crystallize.from_run('run-1', prompt, events)  # nil unless the run succeeded
packet = Observe::SourcePacket.from_messages('run-1', [[:user, 'Rename the flag'], [:assistant, 'Done.']])
packet.id  # stable over the run and the kept content
```

`from_run` reads the run's `Transcript`, so tool payloads follow the payload
policy. cosmos-llm-evaluate's `Proposals` cite a packet as a `SourceRef`.

## AG-UI

`AgUi::Encoder` turns a run's events (the `events:` log of `Tool::Loop.run`,
or what cosmos-llm-backend's normalizers produce from a foreign agent) into
[AG-UI](https://docs.ag-ui.com) 1.0 events, the protocol CopilotKit and
other agent frontends read. It is the Ruby half of the Rust
`cosmos-llm-agent-core` `ag_ui` module and produces the same frames, byte
for byte, for the same events.

```ruby
enc = Observe::AgUi::Encoder.new('thread-1', 'run-1', redactor: Observe::AgentEventRedactor.new)
frames = events.flat_map { |e| enc.encode(e) } + enc.finish
frames.first.to_sse  # => "id: 1\ndata: {\"type\":\"RUN_STARTED\",...}\n\n"
```

Text and reasoning become bracketed `TEXT_MESSAGE_*` and `REASONING_*`
events; tool calls become `TOOL_CALL_START`/`ARGS`/`END`/`RESULT`; approvals
and questions for the user become `ACTIVITY_SNAPSHOT`s (`cosmos.approval`,
`cosmos.input_request`). Events with no AG-UI counterpart (usage, loop
warnings, deadlines, verdicts, the timeline) are sent whole as `CUSTOM`
events named `cosmos.<type>`. `finish` ends the run with `RUN_ERROR` after
an error that was not retried, otherwise `RUN_FINISHED`, whose outcome is
`interrupt` while a question or approval is unanswered.

Each frame has a `seq` that rises by one. The encoder is pure, so encoding a
stored event log again gives the same numbering, and a client that
reconnects with `Last-Event-ID: n` gets the frames after `n`
(`AgUi.frames_after`). Pass a redactor for any feed a browser sees: without
one, prompts, replies and tool payloads go out as they are.

### Serving it over SSE

`AgUi::SseBody` is a Rack response body. It encodes events as they arrive
from anything with `each` (an array, a stored log, an `Enumerator` over a
`Queue` the run writes to), skips what the client has already seen, and
finishes the run. No Rack or Rails dependency is needed.

```ruby
# config.ru
run lambda { |env|
  body = Cosmos::Llm::Observe::AgUi::SseBody.new(
    RunStore.events('run-1'), thread_id: 'thread-1', run_id: 'run-1',
    after: Cosmos::Llm::Observe::AgUi.last_event_id(env),
    redactor: Cosmos::Llm::Observe::AgentEventRedactor.new
  )
  Cosmos::Llm::Observe::AgUi.rack_response(body)
}
```

In Rails, stream it from an `ActionController::Live` action:

```ruby
class RunEventsController < ApplicationController
  include ActionController::Live

  def show
    run = current_user.runs.find(params[:id])
    response.headers.merge!(Cosmos::Llm::Observe::AgUi::SSE_HEADERS)
    body = Cosmos::Llm::Observe::AgUi::SseBody.new(
      run.event_stream, # yields event hashes until the run ends
      thread_id: run.conversation_id, run_id: run.id,
      after: Cosmos::Llm::Observe::AgUi.last_event_id(request.env),
      redactor: Cosmos::Llm::Observe::AgentEventRedactor.new
    )
    body.each { |chunk| response.stream.write(chunk) }
  rescue ActionController::Live::ClientDisconnected
    # The browser went away; it resumes with Last-Event-ID.
  ensure
    body&.close
    response.stream.close
  end
end
```

`last_event_id` reads the `Last-Event-ID` header, or a `last_event_id` (or
`after`) query parameter for clients that cannot set headers. The
`on_close:` hook of `SseBody` runs when Rack closes the body, which is the
place to stop a producer that is only running for this client.

## Development

```
rake test      # minitest
rake rubocop
rake doc       # yard
```

## License

MIT. Copyright (c) 2026 Durable Programming, LLC.
