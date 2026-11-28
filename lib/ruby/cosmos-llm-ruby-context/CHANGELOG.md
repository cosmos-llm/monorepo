# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- Cache drift on the client instrumentation bus (1101 item 5): a chat given a
  plan with `chat.with_prompt_plan(plan)` (cosmos-llm client) gets the plan's
  rendering as its system prompt and sends a `prompt_digest` event with
  `PlanDigest#to_h` and the `CacheDrift#to_h` from the last plan it was given.
  No prompt text is in the event.
- `PromptPlan` IR mirroring the Rust `cosmos-llm-context` plan: typed
  `PromptSection`s with kind, stability tier, position, precedence, cache
  hint and a `ProfilePredicate`, plus `RunProfile`. `to_h`/`from_h` use the
  Rust serde shape and round-trip the Rust golden fixtures.
- `PromptPlan#for_profile`, `#ordered` (cache order: head, static, session,
  conversation, turn, tail) and `#prepare`; `#render`, `#to_s(:text | :json)`,
  `#cache_breakpoints`, `#section_sizes` and a chars/4 `#token_estimate`.
- `PromptPlan#digest`, `PlanDigest#diff` (`CacheDrift`) and
  `PlanDigest#attribute` (`TokenBlame`). Hashes equal Rust's for the same
  plan (sha256, first 16 hex digits).
- `Builder#to_plan(inline_limit:)` lowers the DSL to a plan; block metadata
  (`role:`, `kind:`, `cache:`, `stability:`, `position:`, `precedence:`,
  `requires:`, `label:`, `source:`) sets section fields, and
  `filesystem(cache: true)` marks the file tree. Files over `inline_limit`
  bytes (32 KiB by default) are listed by path with a read-tool hint.
- `PromptPlan#to_messages` and `Builder#to_messages(profile:)` produce
  `Cosmos::Llm::Message` values; each system section is its own text block,
  so a cache hint becomes `cache_control` on exactly that block.
- Agent Skills (1073, 1105), mirroring the Rust skill registry in
  `cosmos-llm-agent-core`: `SkillRegistry` (ordered `SkillRoot`s with an
  origin of `:project`, `:user` or `:builtin`, plus rename aliases),
  `SkillSpec` and `SkillSet`. `to_h`/`from_h` use the Rust serde shape and
  round-trip the Rust `skill_registry` and `skill_set` goldens.
  - `SkillRegistry#load(workspace:)` walks `<root>/<id>/SKILL.md` folders. The
    first root with an id wins and the losers are recorded in
    `SkillSet#shadowed`; a `hidden: true` skill is skipped before it claims its
    id. A skill that does not load is a warning, not an error.
  - The frontmatter reader is a port of the Rust one (not YAML). `description`
    is required (at most 1024 characters) and the id is at most 64; a key of
    the wrong type is rejected with a message naming it. `allowed-tools` is
    carried, not enforced.
  - Side files are listed at load time (no hidden files or symlinks, depth 4,
    at most 200). A skill with side files is lowered with a preamble naming
    its folder (relative to the workspace, absolute as a fallback); pre-flight
    reads come from `preflight:` or from the side files the body names, and
    render as one line at the top.
  - `SkillSet#resolve` follows one alias hop and returns a `SkillDeprecation`;
    `#read_side_file` reads only listed side files that still resolve inside
    the folder, cut at 256 KiB; `#only(*ids)` narrows a set.
  - `SkillSet#lower(profile)` gives one `PromptSection` of kind `skill`,
    labelled `skills`: the index (`- id: description` lines and an instruction
    to call `load_skill`) for a run with tools, every lowered body inline
    (32 KiB cap) for one without. The text matches Rust's catalog lowering.
- Intent signals (1102), mirroring Rust's `signal.rs`: `IntentSignal`,
  `Detector` (`regex`, `any_of`, and a Ruby-only `custom` block that does not
  serialize), `SectionKey`, `Utterance`, `SignalLatch` and `LatchUpdate`.
  `to_h`/`from_h` round-trip the Rust `intent_signals`, `utterances` and
  `signal_latch` goldens.
  - `Signals.user_authored_text` reads only non-synthetic user text;
    `Utterance.from_messages` lowers client messages (tool results become
    `tool` utterances, `meta[:synthetic]` marks host-written text).
  - `SignalLatch#update(utterances, signals)` only grows; `PromptPlan#gate_on_signals`
    adds `ProfilePredicate.signal` requirements and raises gated sections to
    `conversation` stability, so a newly fired signal changes the prompt only
    after the cached prefix.
  - Regex detectors take Rust `regex` syntax and are translated for Onigmo:
    compiled with `(?u)`; `^`/`$` anchor the whole text unless `m` is set
    (inline `(?m)` groups are followed); Rust's `s` becomes Ruby's `m`; `U` is
    accepted (it never changes whether a pattern matches); `(?P<name>` and
    `\pL` are rewritten. The cases in the Rust crate's
    `tests/golden/detector_cases.json` pass in both languages.
- Catalogs (1103), mirroring Rust's `catalog.rs`: `Catalog`, `CatalogEntry`,
  `BodyRef` (`inline`, `vfs`, `store`) and `CatalogLowering`. `to_h`/`from_h`
  round-trip the Rust `catalog` golden.
  - `Catalog#lower(profile, source)` gives one `catalog_index` section labelled
    with the catalog's name: an index of `- id: label` lines and a
    `catalog_fetch` instruction for a run with tools (no bodies read), every
    body inline for one without, cut to `inline_cap_bytes` (32 KiB by
    default) with the omitted ids named and returned.
  - `Catalog#fetch(id, source)` checks the id against the entries before
    reading anything; an unknown id is a `CatalogError` listing the valid ids.
  - `BodySources.coerce` reads bodies from a Hash (store keys), a virtual
    filesystem or VFS store (vfs paths), a Proc, or an Array of these.
- Rule packs (1104), mirroring Rust's `rule_pack.rs`: `RulePack`, `CheckRef`,
  `RuleSet`, `RuleRequest`, `ResolvedRules` and `RuleError`. `to_h`/`from_h`
  round-trip the Rust `rule_set`, `rule_request` and `resolved_rules` goldens.
  - `RuleSet#resolve(request, mode:)` computes `(requires ∪ applies ∪
    invariants) − exemptions`, normalising slugs (`^[a-z0-9][a-z0-9-]*$`
    after trimming and lowercasing) and keeping first occurrences. Packs come
    from memory, then `<root>/<slug>.md` in root order (optional `checks:`
    frontmatter).
  - `mode: :lenient` (the default) reports `missing`, `exempted` and
    `invalid`; `mode: :strict` raises a `RuleError` listing every missing slug
    not in `future` and every malformed one, for a repository lint.
  - `ResolvedRules#to_section` gives one static `rule_pack` section labelled
    `rule-packs`, `### slug` blocks joined by `---`, with a precedence
    sentence (`Rules::DEFAULT_PRECEDENCE` unless `precedence:` is given).
  - The request builders are `with_requires`, `with_applies`,
    `with_invariants` and `exempt` (Rust's `requires`, `applies`,
    `invariants`, `exempt`; the plain names are the Ruby readers).

### Changed
- `SkillSet#lower` is built on `SkillSet#catalog` (a `Catalog` named
  `skills`), as in Rust. The text is unchanged; the section's kind is now
  `catalog_index` instead of `skill`, matching Rust's `SkillSet::lower`.
- Depends on `cosmos-llm` (for `Message`) and requires Ruby 3.2 or later.
- `Builder#filesystem` accepts section options as keywords.

- `Block#cache_hint`: `block :system, '...', cache: true` (or `'5m'` / `'1h'`) stores a
  prompt-cache hint (`:ephemeral` / `:ephemeral_long`). An unknown value raises
  `ValidationError`. The string renderers do not use it yet; a message renderer will.
- Comprehensive architecture improvements based on Durable Programming coding standards
- Custom exception hierarchy for better error handling
  - `Error` - Base exception class
  - `InvalidNameError` - Invalid name provided
  - `InvalidPathError` - Invalid path provided
  - `FileNotFoundError` - File not found in virtual filesystem
  - `RendererNotFoundError` - Unknown renderer format
  - `ValidationError` - Validation failed
  - `DuplicateRegistrationError` - Duplicate registration attempt
- Modular mixin architecture for Builder extensibility
  - `BuilderMixins::ContentMethods` - Content loading functionality
  - Dynamic mixin loading system
- Renderer registration system
  - `Renderers.register` - Register custom renderers
  - `Renderers.available_formats` - List available renderers
  - `Renderers.registered?` - Check if format is registered
  - Lazy loading for built-in renderers
- Immutability for core objects
  - Block objects are now frozen and immutable
  - VirtualFile objects are now frozen and immutable
  - `Block#with_content` - Create new block with updated content
  - `Block#with_metadata` - Create new block with updated metadata
  - `VirtualFile#with_content` - Create new file with updated content
  - `VirtualFile#with_attributes` - Create new file with updated attributes
- Comprehensive input validation
  - Block name validation and coercion
  - VirtualFile filename validation (prevents path separators, null bytes)
  - Metadata and attributes validation
- Equality and hash methods for value objects
  - `Block#==`, `Block#eql?`, `Block#hash`
  - `VirtualFile#==`, `VirtualFile#eql?`, `VirtualFile#hash`
  - `Filesystem#==`, `Filesystem#eql?`, `Filesystem#hash`
- Comprehensive YARD documentation with examples
- Detailed README with quick start, examples, and API reference
- CHANGELOG following Keep a Changelog format

### Changed
- Builder content methods moved to `BuilderMixins::ContentMethods`
- `Block#content` changed from `attr_accessor` to `attr_reader` (immutable)
- `Block#meta` changed from getter/setter to getter-only
- `VirtualFile#content` changed from `attr_accessor` to `attr_reader` (immutable)
- Renderer error changed from `ArgumentError` to `RendererNotFoundError`
- File loading validation improved with better error messages

### Fixed
- Thread safety through immutable objects
- Consistent error handling across all classes

## [0.1.0] - 2025-01-XX (Initial Release)

### Added
- Core DSL for building LLM contexts
- Virtual filesystem support with hierarchical directory structures
- Context block system for organizing content
- Multiple output renderers
  - Default text renderer
  - XML renderer
  - JSON renderer
  - Anthropic Claude-specific renderer
  - OpenAI-specific renderer
- Builder DSL with block evaluation
- Zeitwerk autoloading integration
- Comprehensive test suite with Minitest
- Development dependencies
  - RuboCop for code style
  - YARD for documentation
  - Mocha for test mocking
- Basic YARD documentation
- Example usage file

[Unreleased]: https://github.com/cosmos-llm/cosmos-llm-context/compare/v0.1.0...HEAD
[0.1.0]: https://github.com/cosmos-llm/cosmos-llm-context/releases/tag/v0.1.0
