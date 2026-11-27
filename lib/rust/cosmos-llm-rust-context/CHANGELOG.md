# Changelog

## Unreleased

### Rule packs

Added:

- `RulePack { slug, body, checks, source }` with `CheckRef { id }`:
  reusable rule fragments, distinct from `cosmos-llm-evaluate`'s lint packs.
  `RulePack::parse` reads an optional `checks:` frontmatter key.
- `RuleSet { packs, roots, future }`: in-memory packs first, then
  `<root>/<slug>.md` in root order. `RuleRequest { requires, applies,
  invariants, exemptions }`.
- `RuleSet::resolve(&request, mode) -> ResolvedRules { packs, missing,
  exempted, invalid }`: `(requires ∪ applies ∪ invariants) − exemptions`,
  slugs trimmed, lowercased, checked against `^[a-z0-9][a-z0-9-]*$` and
  deduplicated. `RuleMode::Lenient` reports what is missing;
  `RuleMode::Strict` fails with `RuleError::Unresolved` listing every
  missing slug (except `future` ones) and every malformed one.
- `ResolvedRules::to_section`: one `rule_pack` section labelled
  `rule-packs`, each pack as `### slug` joined by `---`, with
  `DEFAULT_RULE_PRECEDENCE` as its first line. `ResolvedRules::checks` lists
  the attached checks.
- Golden files `rule_set`, `rule_request`, `resolved_rules`.

### Catalogs

Added:

- `Catalog { name, entries, fetch_hint, inline_cap_bytes }` with
  `CatalogEntry { id, label, body }` and `BodyRef` (`inline`, `vfs`,
  `store`). `BodySource` resolves refs; implemented for `Filesystem`, string
  maps and `InlineBodies`.
- `Catalog::lower(profile, source) -> CatalogLowering`: one
  `catalog_index` section labelled with the catalog's name. With tools it is
  an index of `- id: label` lines and a fetch instruction (`requires: tools`,
  reads no bodies); without tools it holds every body inline
  (`requires: no_tools`), keeping the first entries that fit
  `inline_cap_bytes` (default 32 KiB) and naming the rest in the text and in
  `omitted`.
- `Catalog::entry` and `Catalog::fetch`: the id is checked against the entry
  list before any read; an unknown id is `CatalogError::UnknownEntry`, which
  lists the valid ids.
- `CATALOG_FETCH_TOOL` (`"catalog_fetch"`) and golden file `catalog`.

### Intent signals and the signal latch

Added:

- `IntentSignal { name, detector, gates }` with a data-only `Detector`
  (`regex { pattern, flags }` or `any_of { words }`, case-insensitive
  substrings) and `SectionKey { kind, label }` naming the sections it gates.
- `Utterance { role, text, synthetic }` and `user_authored_text`: only
  non-synthetic user text is scanned, never assistant, system or tool text.
- `SignalLatch { fired }`, stored with the conversation. `update` returns a
  `LatchUpdate` (the joined set and `newly_fired`); nothing ever leaves the
  latch, so a gated section switches on once and stays.
- `ProfilePredicate::Signal { name }` and `RunProfile.signals` (omitted when
  empty), with `with_signal`/`with_signals`.
- `PromptPlan::gate_on_signals`: a named section then also requires one of
  its signals and is raised to at least `Stability::Conversation`, so it
  lands after the static and session prefix.
- Golden files `intent_signals`, `utterances`, `signal_latch`.

### Prompt digests, cache drift and token blame

Added:

- `PromptPlan::digest() -> PlanDigest`: sha256 (first 16 hex) of the whole
  rendered prompt and of each non-empty section's rendered text, with kind,
  label and byte size. An empty section is left out, so it appearing counts
  as a change.
- `PlanDigest::diff(&previous) -> CacheDrift` (`hit`, or `miss` with a
  `DriftReason`: `new_session`, `no_previous`, `changed`, `reordered`,
  `unattributed`). `changed` lists each `SectionChange` (added, removed,
  changed) matched by kind and label. `CacheDrift::between` handles a missing
  previous digest.
- `PlanDigest::attribute(&TokenCounts) -> TokenBlame`: input, cache-write
  and cache-read tokens split across sections by bytes, floored, with the
  remainder on the largest section. Labelled
  `proportional_by_section_bytes`; an estimate, not billing.
- `PromptSection.label`: tells sections of the same kind apart in digests
  (falls back to `source`). `SectionKind` is now `Hash`.
- Golden files `digest_plan`, `digest_drift`, `digest_blame`.

### Prompt plan: tiers, positions, precedence, run profiles

Added:

- `SectionKind::{Memory, Skill, RulePack, CatalogIndex, Mode, Override}` and
  `Stability::Conversation`, between `Session` and `Turn`.
- `PromptSection.position` (`Position::{Head, Normal, Tail}`),
  `PromptSection.precedence` (one sentence rendered as the section's first
  line) and `PromptSection.requires` (a `ProfilePredicate`). All three are
  omitted from the serde shape at their defaults, so existing plans load
  unchanged.
- `RunProfile` IR (`tools`, `mode`, `modalities`) and `ProfilePredicate`
  (`always`, `tools`, `no_tools`, `mode`, `modality`, `all`, `any`, `not`).
- Passes: `PromptPlan::for_profile` drops sections whose predicate fails;
  `PromptPlan::ordered` sorts into head → static → session → conversation →
  turn → tail, keeping insertion order within a tier; `PromptPlan::prepare`
  runs both. `PromptPlan::validate` rejects a head section with
  `Stability::Turn` (`PlanError::TurnStableHead`).
- Golden files `prompt_plan_tiers` and `run_profile` (JSON and `.trongo`).

Changed:

- `PromptSection::text` sets defaults by kind: `tool_guidance` requires
  tools, `override` goes at the head, `mode` is conversation-stable.
  `render()` still renders in stored order; call `prepare` first for cache
  order.

### Added

- `PromptPlan` IR (`PromptSection`, `SectionKind`, `Stability`, `CacheHint`,
  `PromptBlock`): the system prompt as typed, ordered sections, rendered to
  text last. `PromptPlan::assemble` builds the default order (base, tool
  guidance, instructions, environment) with the cache breakpoint after the
  instructions.
- Instruction loader: `load_instructions` reads the user-global
  `AGENTS.md` and each `AGENTS.md` / `CLAUDE.md` (plus `*.local.md`) from the
  git root down to the cwd, with `@path` imports (depth 5, cycle-safe,
  confined to the repo and config dir) and per-file / total size caps.
  `load_dir_instructions` loads one directory for lazy injection.
- Environment block: `probe_environment` gathers cwd, git state, platform and
  date into `EnvironmentFacts`; `EnvironmentFacts::render` renders it.
- `trongo` feature (default on): `from_trongo` / `to_trongo` for these IRs,
  with JSON and `.trongo` golden files under `tests/golden/`.
