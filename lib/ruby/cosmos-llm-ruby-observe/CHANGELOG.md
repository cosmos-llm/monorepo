# Changelog

## Unreleased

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
