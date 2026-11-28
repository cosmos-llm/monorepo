# cosmos-llm-memory

Facts that persist across conversations, kept as markdown files the user can
read and edit. The layout is open-design's, and it reads Claude Code memory
folders as they are.

```rust
use cosmos_llm_memory::{MemoryEntry, MemoryKind, MemoryStore, RenderOptions, DirStore};

let mut store = DirStore::dir(".cosmos/memory");
let tabs = MemoryEntry::new(MemoryKind::Feedback, "Tabs, not spaces", "Indent with tabs.")
    .with_description("indentation preference");
store.put(&tabs, true)?;

// A `memory` section with `conversation` stability, or None.
if let Some(section) = store.render(&RenderOptions::default())? {
    plan = plan.with_section(section);
}
```

## Layout

```
memory/
  MEMORY.md                    the index
  feedback_tabs_not_spaces.md  one file per fact
  user_profile.md
  .config.json                 {"v": 1, "read": true, "write": false}
```

Each fact is front matter and a markdown body:

```markdown
---
name: Tabs, not spaces
description: indentation preference
type: feedback
source: llm
updated_at: 2026-11-27T14:30:45.123Z
---

Indent with tabs.
```

`type` is one of `profile`, `user`, `feedback`, `project`, `reference`,
`rule`. `source` (`heuristic`, `llm`, `manual`, `connector`, `brand`,
`annotation`) is optional. A file with an unknown `type` or `source` is
skipped with a warning in the snapshot, not guessed at.

Claude Code puts `type` and `modified` under a `metadata:` block. Those are
read too, every other front-matter key is kept in `MemoryEntry::extra`, and
an entry read that way is written back the same way.

## The index is the switch

Only entries linked from `MEMORY.md` are rendered:

```markdown
# Memory

- [Tabs, not spaces](feedback_tabs_not_spaces.md) — indentation preference
```

Delete the line and the fact is off, but its file stays, so pasting the line
back turns it on again. Headings and prose in the index are left alone.

`put` writes the entry file first and links it second; `remove` unlinks
first and deletes second. A crash in between leaves an unlinked file, never
a link to nothing.

## Ids

`mint_id(kind, name)` gives `<kind>_<slug>`: the name lowercased, runs
outside `[a-z0-9]` turned into `_`, trimmed, and cut to 48 characters. A
name with nothing left (all CJK) gets `n` plus the base-36 FNV-1a hash of
its UTF-16 code units. Both rules match open-design, so the two mint the same
ids. Ids read from disk may also contain `-` (Claude Code's file names) and
are refused if they could name a path outside the folder.

## Rendering

Buckets go in `RenderOptions::order`, by default profile, user, feedback,
project, reference, rule. The profile renders its `- Label: value` lines
under `### Profile`. Other buckets render `- **name** — description` with the
body indented below. Rules go last, under `### Verified rules`, as a rubric.

## Self-check rubric

`rubric_from_snapshot` turns the active `rule` entries into a
`cosmos_llm_evaluate::rubric::Rubric`: the entry id, the name as the
assertion, and the body's `Check:` line (or the description, or the body) as
the check. `rubric_section` renders it as a `rule_pack` section at the tail
of the plan, asking the model to check every rule, fix failures in place,
and emit one `<scorecard>`. `cosmos_llm_evaluate::rubric::check` audits that
card: every rule covered, no row failed. It tells you what the model
reported, not what it did.

```rust
let rubric = rubric_from_snapshot(&store.snapshot()?);
if let Some(section) = rubric_section(&rubric) {
    plan = plan.with_section(section);
}
// after the reply:
let coverage = cosmos_llm_evaluate::rubric::check_output(&rubric, Some(&reply));
```

## Profile

`merge_profile` (a pure function on an entry, and a store method on the
`user_profile` entry) updates fields by label, case-insensitively, keeping
the other fields and any prose. An empty value removes the field.

## Read on, write off

`MemoryConfig` defaults to `read: true, write: false`. With `read` off,
`render` returns nothing. `write` is for extractors: until it is on they
only propose entries. Writes through the store API are always allowed.

## Backends

`MarkdownStore<F: FileSet>` holds the layout. `DirStore` is a folder on disk
(writes go through a temporary file and a rename); `VfsStore` is a folder in
a `cosmos-llm-virtual-filesystem` tree. Implement `FileSet` for another flat
file store, or `MemoryStore` itself for something else, such as SQL.

## Extraction

The default `extract` feature adds `extract::Extractor`, which reads one chat
turn and proposes entries through a `cosmos-llm-predict` signature:
`existing_memory, user_message, assistant_reply -> entries`. The admission
test (about the user, still true in a week, would change a later unrelated
chat; not transient, known, a question, self-talk or a paste) is the
signature's instructions, so an optimizer can tune it.

```rust
use cosmos_llm_memory::extract::{ExtractMode, ExtractionInput, Extractor};

let extractor = Extractor::new(model).mode(ExtractMode::Write);
let turn = ExtractionInput::new(user_text)
    .in_conversation(conversation_id)
    .with_reply(reply_text);
let attempt = extractor.extract(&mut store, &turn).await;
```

What is kept is decided in plain code after the call: drafts with an unknown
or disallowed type (by default `user`, `feedback`, `project`, `reference`) or
an empty name or body are dropped, repeats within the reply are dropped, at
most 6 are kept, and drafts whose type and lowercased name are already in the
store are dropped. `ExtractMode::Write` writes the rest as active entries
with `source: llm`, but only when the store's config has `write` on;
otherwise it proposes.

A turn with a conversation id has a key (SHA-256 of
`[conversation_id, user_message, assistant_reply]`). The key is checked
before the call and recorded only after the attempt succeeds, in an
`IdempotencyKeys` set from `cosmos-llm-tool`. A model error, a refusal, a
reply cut off at the token limit (predict's `PredictError::Refused` and
`Truncated`), a reply that does not parse, or a store failure leaves the key
unrecorded, so the turn can be retried; a success never runs twice.

Every call returns an `ExtractionAttempt` (skipped, succeeded or failed, with
counts, usage and a 200-character preview of the user message) and passes it
to the `on_attempt` hook, the `extraction.attempt` event. The preview is not
redacted.

`extract::DEVSET` is a JSONL devset of turns worth remembering and junk
turns, and `admission_score` compares drafts with its labels by type, so a
change to the admission prompt can be measured.

## Rules from feedback

With `extract`, `distill::RuleDistiller` turns feedback notes into `rule`
drafts: an assertion, a `Check:` line (what `rubric_from_snapshot` reads),
and how it is verified.

```rust
use cosmos_llm_memory::distill::{FeedbackNote, RuleDistiller};

let notes: Vec<FeedbackNote> = scores.iter().filter_map(FeedbackNote::from_feedback).collect();
let d = RuleDistiller::new(model).distill(&store.snapshot()?, &notes).await;
for p in d.proposals() {
    book.submit(p); // a cosmos_llm_evaluate::proposal::ProposalBook
}
// later, once a ReviewPolicy or a person has approved one:
cosmos_llm_memory::apply_proposal(&mut store, book.get_mut(&id).unwrap())?;
```

Two passes run. The heuristic pass always runs and makes one draft per note
("Verify future artifacts satisfy: …"). The model pass generalizes related
notes into fewer rules, says which notes each covers, and lists the notes
that are one-off tweaks ("make THIS button green"). The model's drafts go
first; a heuristic draft is dropped when a model draft has the same
normalized assertion or covers all its notes, or when its note is one-off.
Rules already in memory are dropped, at most 24 notes are read and at most 8
drafts returned. The model's rules are parsed tolerantly: objects with any
spelling of `verified_by`, or `Assertion: / Check: / Verified by:` text.

When the model call fails, including a refusal or a reply cut off at the
token limit, the heuristic drafts come back alone, each with source
`heuristic`, and `Distillation::model` says why.

Distilled rules are never written directly. A rule lands in the self-check
rubric at the tail of every prompt, so one bad rule costs every later reply,
and feedback is noisy. Each draft becomes a pending
`cosmos_llm_evaluate::proposal::Proposal` (target `memory`, a `replace`
patch holding the entry file, a `feedback` source per note), so a
`ReviewPolicy` decides: a person, a trusted source, or an eval delta from
`proposal::gate`. `apply_proposal` writes an approved one as an active entry
with its provenance lines under the body. Applying it again writes nothing
and does not turn back on an entry someone has unlinked.

## Connector memory

`connector` reads the tools a user has connected (usually MCP servers) under
a budget, so memory can know what they work on before they say it.

```rust
use cosmos_llm_memory::connector::{ArgHints, ConnectorMemory, Explore, ExploreBudget};

let report = Explore::new(connectors, ExploreBudget::default())
    .hints(ArgHints::new().query("payments").since("2026-11-01"))
    .run()
    .await;
let attempt = ConnectorMemory::new(model).extract(&mut store, &report).await;
```

- `ConnectorTool::from_mcp` lowers a `tools/list` entry. Only tools with
  `readOnlyHint: true` are called; without the hint a tool is skipped.
- `ToolArgSynth::from_schema(schema, hints)` fills arguments from the JSON
  Schema: hint values by name, defaults, the first enum value, query, limit
  and date fields from the hints. A required field it cannot fill, such as an
  `id` or `*_id`, skips the tool. It is a pure function, useful for
  smoke-testing an MCP server too.
- `plan` ranks tools by keywords (+10 in the name, +3 in the description,
  −25 per required id-like field) and lays out calls round-robin across
  connectors. `ExploreBudget` defaults to 5 connectors, 14 reads per
  connector, 4 per tool (several queries), 6000 characters per source and
  24,000 in all.
- `Explore::run` calls through the `Connector` trait, drops meta lines
  ("Found 12 readable items", "next_cursor: …") and off-domain sources, cuts
  each source, stops at the total, and returns an `ExploreReport` listing
  what it skipped, did not reach (and why), and what failed.
- `ConnectorMemory` (feature `extract`) sends the fenced sources to an
  extraction signature and keeps `reference`, `project` and `user` drafts
  with source `connector`, under the same cap, de-duplication and `write`
  gate as the turn extractor.

Tool output is untrusted. The report keeps it verbatim, and the prompt
fences it and says it is data.

## IRs

`MemoryEntry`, `MemoryIndex`, `MemoryConfig`, `MemorySnapshot`,
`RenderOptions`, `ConnectorTool`, `ArgHints`, `Synthesized`, `ExploreBudget`,
`ExplorePlan` and `ExploreReport`, and with `extract` `MemoryEntryDraft`,
`ExtractionInput`, `ExtractionAttempt`, `FeedbackNote`, `RuleDraft`,
`Distillation` and `ConnectorAttempt`, are data-only serde types with JSON
and TrongoScript golden files under `tests/golden/`. The default `trongo`
feature adds `trongo::{from_trongo, to_trongo}`.
