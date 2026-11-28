# cosmos-llm-memory

Facts that persist across conversations, kept as markdown files a user can
read and edit. This is the Ruby half of the Rust crate
[`cosmos-llm-memory`](../../rust/cosmos-llm-memory). Both use the same IRs,
JSON shapes and files on disk, so a folder written by one reads the same in
the other.

## The layout

A memory folder uses the open-design layout, which is also how Claude Code
stores its memory folders:

```
memory/
  MEMORY.md                 the index
  feedback_tabs.md          one fact per file, with front matter
  user_profile.md
  .config.json              {"v": 1, "read": true, "write": false}
```

```markdown
---
name: Tabs
description: indentation preference
type: feedback
source: llm
updated_at: 2026-11-27T14:30:45.123Z
---

Indent with tabs.
```

**The index is the on/off switch.** Only entries linked from `MEMORY.md`
(`- [Name](id.md) — description`) are rendered. Delete a line and the fact
stops being used, but its file stays, so pasting the line back turns it on
again. Headings and prose in the index are kept as written.

Kinds are `profile`, `user`, `feedback`, `project`, `reference` and `rule`.
Sources are `heuristic`, `llm`, `manual`, `connector`, `brand` and
`annotation`. Front-matter keys the gem does not know are kept. A Claude Code
entry's `metadata:` block (`metadata.type`, `metadata.modified`,
`originSessionId`) is read and written back where Claude Code expects it.

## Usage

```ruby
require 'cosmos/llm/memory'

M = Cosmos::Llm::Memory

store = M::MarkdownStore.dir(File.expand_path('~/.cosmos/memory')) # or MarkdownStore.in_memory('memory')
store.put(M::MemoryEntry.create(:feedback, 'Tabs', 'Indent with tabs.').with_description('indentation'))
store.merge_profile('Role' => 'designer', 'Domain' => 'fintech')
store.merge_profile('role' => 'engineer')            # updates one field, keeps the others

section = store.render                               # a Context::PromptSection, or nil
plan = Cosmos::Llm::Context::PromptPlan.new.with_section(section)
puts section.rendered
# ### Profile
# - Role: engineer
# - Domain: fintech
#
# ### Feedback
# - **Tabs** — indentation
#   Indent with tabs.

store.set_active('feedback_tabs', false)             # off; the file stays
store.remove('feedback_tabs')                        # unlinks, then deletes
```

The rendered section has kind `memory`, stability `conversation` and label
`memory`. The profile comes first as key/value lines, and rules come last
under `### Verified rules`. Pass `RenderOptions.new(order: [...])` to change
the bucket order or leave buckets out.

### Ids

`Memory.mint_id(kind, name)` gives `<kind>_<slug>`: the lowercased name,
with each run of characters outside `[a-z0-9]` replaced by `_`, cut to 48
characters. A name with nothing left, such as one written only in CJK
characters, gets `n` plus the base-36 FNV-1a hash of its UTF-16 code units.
The ids match the Rust crate and open-design byte for byte. A valid id is 1
to 96 characters from `[A-Za-z0-9_-]` and is never `MEMORY`. This rule keeps
an id from naming a file outside the folder.

### Config

`.config.json` turns reading on and writing off by default. With `read`
off, `render` returns nil. With `write` off, extractors only propose
entries. Automatic extraction from chat produced junk facts, so writing is
something the user opts into.

### Safe writes

`put` writes the entry file before it links the entry from the index, and
`remove` unlinks the entry before it deletes the file. The index therefore
never links a file that does not exist. On disk, each write goes to a
temporary file that is then renamed into place.

## Extracting memory from chat

`Extract::Extractor` runs the `MemoryExtraction` signature
(`existing_memory, user_message, assistant_reply -> entries`) through
`cosmos-llm-predict` with the JSON adapter. The signature's instructions
hold the admission test, so an optimizer can tune it later. A fact is kept
only if it is about the user, will still be true in a week, and would change
a later conversation on a different topic.

```ruby
extractor = M::Extract::Extractor.new(client: Cosmos::Llm.new(:anthropic), mode: :propose)
turn = M::Extract::ExtractionInput.new(user_message: 'Always indent with tabs.', conversation_id: 'c1')
                                  .with_reply('Will do.')
attempt = extractor.extract(store, turn)
attempt.status    # => :succeeded
attempt.proposed  # => [#<data MemoryEntryDraft kind=:feedback, name="Tabs", ...>]
```

The model only proposes. Plain code after the call decides what is kept:

- Drafts with an unknown or disallowed type (`user`, `feedback`, `project`
  and `reference` by default) are dropped, and so are drafts with an empty
  name or body. Names are cut to 80 characters and descriptions to 200.
- An optional `filter:` drops drafts it rejects.
- Repeats within the reply are dropped. A repeat has the same type and the
  same lowercased name.
- At most `cap:` drafts are kept (6 by default).
- Drafts already in the store are dropped, whether or not they are active.

`mode: :write` writes active entries with source `llm`. It does so only
when the store's `.config.json` has `write` on; otherwise it proposes.

**Each turn runs once, and only a success counts.** The turn key is the
SHA-256 of `[conversation_id, user_message, reply]` as JSON, which is the
Rust and open-design recipe. It is recorded only after a successful attempt,
in a 256-entry `Cosmos::Llm::Tool::IdempotencyKeys` set. A reply that was
cut off (`TruncatedError`) or refused (`RefusedError`), a provider error, a
reply that does not parse even after predict's correction turn, and a store
failure all leave the key unrecorded, so the turn can be retried. Without a
conversation id there is no key, and every call runs.

`extract` never raises. It returns an `ExtractionAttempt` with status
`skipped`, `succeeded` or `failed`, a capped user preview and the usage, and
passes it to `on_attempt:` (the `extraction.attempt` hook). The preview is
user text, so redact the attempt before you log it.

`Extract.devset` loads the Rust crate's
`data/extraction_devset.jsonl`, a mix of good turns and junk turns.
`Extract.admission_score(predicted, expected)` scores a run against it, so
you can measure the effect of a prompt change. A packaged gem carries a copy
of the devset, which `rake data:sync` writes before `rake build`.

## Rules as a self-check rubric

Active `rule` entries can become a rubric the model scores its own output
against. `Memory.rubric_from_snapshot` lowers them into a
`Cosmos::Llm::Evaluate::Rubric` (id = entry id, assertion = name, check = the
body's `Check:` line, else the description, else the body), and
`Memory.rubric_section` renders it as a `rule_pack` section at the tail of the
prompt plan. `Evaluate::RubricCoverage.check_output` then audits the
`<scorecard>` the model emits.

```ruby
rubric = Cosmos::Llm::Memory.rubric_from_snapshot(store.snapshot)
section = Cosmos::Llm::Memory.rubric_section(rubric)  # nil when no rule is active
Cosmos::Llm::Evaluate::RubricCoverage.check_output(rubric, reply).status  # => "pass", "fail", "missing", ...
```

## Rules from feedback

`Distill::RuleDistiller` turns feedback notes into rule drafts. A heuristic
pass always runs (one draft per note: "Verify future artifacts satisfy:
..."). A model pass (the `DistillRules` signature) generalizes related notes
and names the one-off tweaks ("make THIS button green"), which get no rule.
Model drafts win over heuristic drafts with the same assertion or the same
notes. It reads at most 24 notes and returns at most 8 drafts, and drops rules
already in memory. If the model call fails, is refused or is cut off, the
heuristic drafts come back alone, with the failure on the `Distillation`.

Nothing is written. Each draft is a pending evaluate `Proposal`, and
`Memory.apply_proposal` writes an approved one as an active `rule` entry, once.

Every note is masked with the observe `Redactor` before either pass reads it,
so a secret in a feedback reason reaches neither the model nor a draft. Pass
`redactor: nil` to turn this off. The Rust crate does not mask notes.

```ruby
notes = feedbacks.filter_map { |f| Cosmos::Llm::Memory::Distill::FeedbackNote.from_feedback(f) }
d = Cosmos::Llm::Memory::Distill::RuleDistiller.new(client: client).distill(store.snapshot, notes)
d.proposals.each do |p|
  p.decide(policy.review(p))
  Cosmos::Llm::Memory.apply_proposal(store, p) if p.review.decision == :apply
end
```

## Memory from connected tools

`Connector::Explore` reads a little from each connected MCP server under an
`ExploreBudget` (5 servers, 14 reads per server, 4 per tool, 6000 characters
per source, 24,000 in all). Pass `Cosmos::Llm::MCP::Server`s directly. The
tools come from `tool_infos`, and every call goes through `Server#call`. Any
object with `id`, `list_tools` and `call_tool(tool, args)` also works.

- Only tools with `readOnlyHint: true` are called. A tool without the hint is
  skipped.
- `ToolArgSynth.from_schema` fills arguments from the JSON Schema and
  `ArgHints` (queries, limit, dates, values by name), or skips a tool whose
  required id it cannot guess.
- Tools are ranked by keyword (-25 per required id-like field) and called
  round-robin across servers.
- Meta lines ("Found 12 items") and off-domain sources are dropped. Tool text
  is masked with the observe `Redactor` (the Rust crate keeps it as returned).
- The `ExploreReport` lists what was skipped, what was not reached and why,
  and what failed.

`Connector::ConnectorMemory` sends the report's sources to an extraction
signature, each in a `Tool::Untrusted` block, and proposes (or, in `:write`
mode with `write` on, writes) entries with source `connector`.

```ruby
report = Cosmos::Llm::Memory::Connector::Explore.new([linear, slack]).run
attempt = Cosmos::Llm::Memory::Connector::ConnectorMemory.new(client: client).extract(store, report)
attempt.proposed.map(&:name)
```

## IRs

| IR | Shape |
|---|---|
| `MemoryEntry` | `{id, name, description?, kind, source?, body?, updated_at?, extra?}` |
| `MemoryIndex` | `{active: [id]}` |
| `MemoryConfig` | `{v, read, write}` |
| `MemorySnapshot` | `{entries, index, warnings?}` |
| `RenderOptions` | `{order: [kind]}` |
| `Extract::MemoryEntryDraft` | `{type, name, description?, body}` |
| `Extract::ExtractionInput` | `{conversation_id?, user_message, assistant_reply?}` |
| `Extract::ExtractionAttempt` | `{v, key?, conversation_id?, mode, user_preview, usage?, status, ...}` |
| `Distill::FeedbackNote` | `{id, text, verdict?}` |
| `Distill::RuleDraft` | `{assertion, check, verified_by, source, notes?}` |
| `Distill::Distillation` | `{v, drafts, model: {status, ...}, usage?, notes_dropped?, one_off?, known, over_cap}` |
| `Connector::ConnectorTool` | `{server, name, description?, input_schema, read_only?}` |
| `Connector::ArgHints` | `{queries?, limit?, since?, until?, values?}` |
| `Connector::Synthesized` | `{type: "args", args, uses_query?}` or `{type: "skip", field, reason}` |
| `Connector::ExploreBudget` | `{servers, reads_per_server, reads_per_tool, chars_per_source, chars_total}` |
| `Connector::ExplorePlan` | `{calls, skipped?, unreached?}` |
| `Connector::ExploreReport` | `{v, budget, sources?, chars_used, skipped?, unreached?, failed?, empty, off_domain}` |
| `Connector::ConnectorAttempt` | `{v, mode, sources, usage?, status, ...}` |

Each has `to_h`, `to_json` and `from_h`. The tests load the Rust crate's
JSON golden files (`lib/rust/cosmos-llm-memory/tests/golden/`) and its
Claude Code fixture folder, and check that they round-trip.

## Development

```sh
bundle install
bundle exec rake        # tests and rubocop
```
