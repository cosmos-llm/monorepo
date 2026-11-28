# Changelog

## Unreleased

### Added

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
