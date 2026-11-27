# Changelog

## Unreleased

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
