# Changelog

## Unreleased

### Added

- `RuleSet` / `RuleSpec` (`kind`, `pattern`, optional `validator` and
  `boundary`): redaction rules as a data-only serde IR. The built-in set is
  `data/redaction_rules.json` (rules version `2026-11-27.1`), with a
  TrongoScript twin, covering Langfuse, Anthropic, OpenAI, GitHub, AWS,
  Google, Slack and Stripe keys, JWTs, bearer tokens, API keys in headers and
  query strings, emails, IPv4 addresses, phone numbers, and Luhn-checked card
  numbers. Home-directory path rules are kept separately.
- `Redactor { rules, path_rules, version }`: `redact` returns the text with
  `[REDACTED:<kind>]` placeholders and per-kind counts, and is idempotent.
  `redact_paths` and `mask` add home-path masking.
- `PayloadPolicy`: `pass`, `mask` or `drop` per tool name, defaulting to
  `drop` with a `[REDACTED:tool_<direction>:<family>]` placeholder.
  `tool_family` maps any name onto a fixed list of families, so placeholders
  never echo a raw tool name. `PayloadPolicy::builtin` masks the coding-tools
  shell and file tools.
- `events::EventRedactor` (feature `agent`): redacts
  `cosmos_llm_tool::AgentEvent`s for export.
- `tests/fixtures/redaction.json`: shared input/output fixtures for the rules.
  The Ruby gem `cosmos-llm-observe` (`lib/ruby/cosmos-llm-ruby-observe`) reads
  this file and `data/redaction_rules.json` from here, so this crate holds the
  canonical copies. Cases cover where the two regex engines could disagree:
  Unicode white space, word boundaries and case folding, and non-ASCII digits.
