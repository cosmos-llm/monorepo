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

## IRs

| IR | Shape |
|---|---|
| `MemoryEntry` | `{id, name, description?, kind, source?, body?, updated_at?, extra?}` |
| `MemoryIndex` | `{active: [id]}` |
| `MemoryConfig` | `{v, read, write}` |
| `MemorySnapshot` | `{entries, index, warnings?}` |
| `RenderOptions` | `{order: [kind]}` |

Each has `to_h`, `to_json` and `from_h`. The tests load the Rust crate's
JSON golden files (`lib/rust/cosmos-llm-memory/tests/golden/`) and its
Claude Code fixture folder, and check that they round-trip.

## Development

```sh
bundle install
bundle exec rake        # tests and rubocop
```
