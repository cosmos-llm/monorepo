# Changelog

## Unreleased

- Added: a test that applies a cosmos-llm-evaluate `Proposal` targeting a memory entry to the
  entry's body and checks that a markdown round trip keeps it idempotent.
### Added

- `Distill::RuleDistiller`: rule drafts from `FeedbackNote`s (`from_feedback`
  reads an observe `Feedback` reason). The heuristic pass always runs, one
  draft per note. The model pass (`DistillRules`: `existing_rules, notes ->
  rules, one_off`) generalizes and names one-off tweaks. `Distill.merge` puts
  model drafts first and drops heuristic drafts they match or cover. Caps of
  24 notes and 8 drafts; rules already in memory are dropped. A failed,
  refused, truncated or unparseable model reply returns the heuristic drafts
  alone, with the failure on the `Distillation`. Drafts come out as pending
  evaluate `Proposal`s, never as writes. Unlike the Rust crate, every note is
  masked with the observe `Redactor` before either pass reads it
  (`redactor: nil` turns this off).
- `Memory.entry_proposal` and `Memory.apply_proposal`: an entry as a
  `replace` proposal on a `memory` target, and an approved proposal written
  as an active entry. Applying it again writes nothing.
- `Connector`: `ConnectorTool` (from an MCP `tools/list` entry or an MCP gem
  `ToolInfo`), `ToolArgSynth.from_schema` (arguments from a JSON Schema and
  `ArgHints`, or a skip), `Connector.score` and `Connector.plan` (keyword
  ranking, -25 per required id-like field, server, per-server and per-tool
  budgets, round-robin), and `Explore`, which calls only `readOnlyHint: true`
  tools, drops meta lines and off-domain text, masks tool text with the
  observe `Redactor`, stops at the character budget, and returns an
  `ExploreReport`. An `MCP::Server` is accepted directly (`McpConnector`):
  its tools come from `tool_infos` and every call goes through
  `Server#call`. `ConnectorMemory` extracts `connector`-sourced entries from
  a report, with the sources fenced in `Tool::Untrusted` blocks (the Rust
  crate uses `<source>` blocks).
- Golden tests for `FeedbackNote`, `RuleDraft`, `Distillation`,
  `ConnectorTool`, `ArgHints`, `Synthesized`, `ExploreBudget`, `ExplorePlan`,
  `ExploreReport` and `ConnectorAttempt` against the Rust crate's JSON files.
- The gem now depends on `cosmos-llm-observe` directly. The tests use
  `cosmos-llm-mcp`, which is not a runtime dependency.
- `Memory.rubric_from_snapshot`: the active `rule` entries, in index order, as a
  `Cosmos::Llm::Evaluate::Rubric` (the check is the body's `Check:` line, else
  the description, else the body), and `Memory.rubric_section`, which renders
  it as a `rule_pack` section at the tail with `conversation` stability and the
  label `rubric`. The gem now depends on `cosmos-llm-evaluate`.
- `Extract::Extractor`: proposes memory entries from a chat turn through the
  `MemoryExtraction` predict signature, with the admission test as its
  instructions. Plain code after the call applies the type filter, an
  optional candidate filter, repeat removal, a cap of 6, and
  de-duplication against the store. `mode: :write` writes active entries
  only when the store's config allows it.
- The turn key (SHA-256 of `[conversation_id, user_message, reply]`, the
  same recipe as Rust) is recorded only after a successful attempt. Truncated
  and refused replies, provider errors, replies that do not parse and store
  failures stay retryable. A success never runs twice.
- `ExtractionAttempt`, `ExtractionInput` and `MemoryEntryDraft` IRs. Every
  attempt is passed to `on_attempt:`.
- `Extract.devset` (the Rust crate's `data/extraction_devset.jsonl`, shipped
  in the gem through `DataFiles` and `rake data:sync`) and
  `Extract.admission_score`.
- `MemoryEntry`: one fact, stored as `<id>.md` with front matter (`name`,
  `description`, `type`, `source`, `updated_at`). Unknown keys are kept in
  `extra`, and a Claude Code `metadata:` block is read and written back in
  place.
- `MemoryIndex`: `MEMORY.md` parsed into the active ids. Only linked entries
  render. Deleting a line turns a fact off and keeps its file.
- `MarkdownStore` over `DirFiles` (a directory, with writes renamed into
  place) or `VfsFiles` (a `cosmos-llm-virtual-filesystem` store), in the
  open-design / Claude Code layout. `put` writes the entry before it links
  it, and `remove` unlinks the entry before it deletes it.
- `MemoryStore#render`: active memory as a `Context::PromptSection` of kind
  `memory`, with stability `conversation`. The profile comes first and rules
  come last; the bucket order is set with `RenderOptions`.
- `MemoryConfig`: `.config.json`, with read on and write off by default.
- `merge_profile`: updates profile fields by label and keeps the others.
- `mint_id` and `valid_id?`: the Rust crate's slug and FNV-1a fallback, so
  the ids match byte for byte.
- Tests round-trip the Rust crate's JSON golden files and read its Claude
  Code fixture folder.
