# Changelog

## Unreleased

### Added

- `distill` (feature `extract`): `RuleDistiller` turns `FeedbackNote`s
  (`from_feedback` reads a `cosmos_llm_observe::Feedback` reason) into
  `RuleDraft`s. `heuristic_rules` always runs, one draft per note; the model
  pass (`DistillRules` signature: `existing_rules, notes -> rules, one_off`)
  generalizes and names one-off tweaks. `merge` puts model drafts first and
  drops heuristic drafts they match or cover. Caps of 24 notes and 8 drafts;
  rules already in memory dropped. A model failure, refusal or truncation
  returns the heuristic drafts alone, with the failure on the
  `Distillation`. Drafts are handed out as pending
  `cosmos_llm_evaluate::proposal::Proposal`s, never written. Adds an
  optional dependency on `cosmos-llm-observe` without default features.
- `entry_proposal` and `apply_proposal`: a memory entry as a proposal, and
  an approved proposal written as an active entry, idempotently.
- `connector`: `ConnectorTool` (from MCP `tools/list`), `ToolArgSynth`
  (arguments from a JSON Schema and `ArgHints`, or a skip), `score` and
  `plan` (keyword ranking, −25 per required id-like field, round-robin under
  an `ExploreBudget`), and `Explore` over the `Connector` trait, which calls
  only `readOnlyHint: true` tools, drops meta lines and off-domain sources,
  and reports what it skipped and did not reach in an `ExploreReport`. With
  `extract`, `ConnectorMemory` extracts `connector`-sourced entries from a
  report. `extract::SkipReason::NoSources` is new, and
  `MemoryEntryDraft::to_entry_from` sets the source.
- `rubric_from_snapshot` lowers the active `rule` entries into a
  `cosmos_llm_evaluate::rubric::Rubric` (id, name, `Check:` line), and
  `rubric_section` renders it as a tail `rule_pack` section with
  `conversation` stability, labelled `rubric`. Adds a dependency on
  `cosmos-llm-evaluate` without default features.
- `extract` (default feature): `Extractor`, memory extraction as a
  `cosmos-llm-predict` signature (`signature()`, `predictor()`) with the
  admission test as its instructions and the JSON adapter. Post-processing in
  code: type filter (`DEFAULT_KINDS`), optional candidate filter, repeats
  dropped, a cap of 6, de-duplication against the store by type and
  lowercased name. `ExtractMode::Propose | Write`; writing needs the store's
  `write` config. A turn key over `[conversation_id, user_message,
  assistant_reply]` is recorded in `cosmos_llm_tool::IdempotencyKeys` only
  after success, so truncated, refused, failed and unparseable replies stay
  retryable. Each call returns an `ExtractionAttempt`
  (`skipped | succeeded | failed`) and passes it to `on_attempt`.
  `MemoryEntryDraft`, `ExtractionInput` and `ExtractionAttempt` have JSON and
  trongo goldens. `DEVSET` and `admission_score` measure the admission
  prompt.
- `MemoryEntry { id, name, description, kind, source, body, updated_at,
  extra }`, with `MemoryKind` (`profile | user | feedback | project |
  reference | rule`) and `MemorySource` (`heuristic | llm | manual |
  connector | brand | annotation`). `from_markdown` / `to_markdown` read and
  write `<id>.md` front matter, including Claude Code's `metadata:` block.
- `mint_id`: `<kind>_<slug>`, slug cut to 48 characters, FNV-1a fallback for
  names with no ASCII letters or digits, matching open-design. `valid_id`
  allows `[A-Za-z0-9_-]`, at most 96 characters.
- `MemoryIndex { active }`, parsed from `MEMORY.md` link lines. Only active
  entries render; unlinking keeps the file.
- `MemoryStore` trait (`config`, `snapshot`, `put`, `set_active`, `remove`,
  `get`, `render`, `merge_profile`). `put` writes the entry before linking
  it, and `remove` unlinks before deleting.
- `MarkdownStore<F: FileSet>` with `DirStore` (atomic writes on disk) and
  `VfsStore` (a folder in the virtual filesystem).
- `render_text` / `render_section`: a `cosmos_llm_context::PromptSection` of
  kind `memory`, stability `conversation`, label `memory`. The bucket order
  is `RenderOptions::order`, the profile first and rules last by default.
- `MemoryConfig { v, read, write }`, defaulting to read on, write off, from
  `.config.json`.
- `merge_profile`: merges `- Label: value` fields by label into the
  `user_profile` entry.
- JSON and TrongoScript golden files for every IR.
