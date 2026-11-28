## [Unreleased]

- Tests: an integration test checks that a spilled `grep` result passes a chat's context
  budget (`Chat#with_context_budget`, client 1065) unchanged, and that an unspilled one is
  cut. No library change.

- Added: `Preset::Workspace`, what the file tools share: a `VirtualFilesystem::Store`,
  a `FileTracker` and the spill limits. Every preset takes a workspace, a store or a
  `Filesystem`; tools built from the same object share one workspace
  (`Workspace.for`), so `Preset.read(fs)` and `Preset.edit(fs)` see each other's reads
  and writes. `Preset.workspace(source, **options)` builds one with other limits, and
  `Preset.file_tools(source)` returns `read`, `write`, `edit`, `list`, `glob` and `grep`
  over one workspace. A workspace answers `find_file` and `all_files`, so `diff`, `jq`,
  `patch` and `exec` work with one too.
- Added: the `edit` preset. Exact-match replacement of `old_string` by `new_string`,
  unique unless `replace_all`; an empty `old_string` creates a new file. `edits` applies
  several replacements, across files, in order and all or nothing; the error names the
  failing edit. CRLF files are matched on LF and written back with CRLF. A miss explains
  itself (whitespace-only differences, `read`'s line-number prefixes). The result is a
  short summary with replacement and line counts.
- Added: the read-before-write guard (`Preset::FileTracker`, Rust 130's read stamps).
  `read` records the content digest; `write` and `edit` refuse an existing file that
  was not read, or changed since, with a message telling the model to read it. Their own
  writes refresh the stamp. `FileTracker#to_h`/`.from_h` for saving it with a session.
- Added: spilling. A `list`, `glob` or `grep` result over `inline_limit` (10,000)
  characters of JSON is written to `results/<tool>-<digest>.json`, and the model gets a
  2,000-character preview and the path. `read` pages through it; `list`, `glob` and
  `grep` skip `results/` unless the pattern starts with it. A `Store::Directory`
  workspace spills into memory, so results never land in the working tree.
- Added: `read` pages are capped at `page_chars` (20,000) characters; a page that stops
  early has `truncated: true` and `next_offset`.
- Added: `effect` on the tools (`:read_only` for `read`, `list`, `glob`, `grep` and a
  dry-run `write`; `:mutating` for `write` and `edit`) for the loop guard.
- Changed: `write` now writes to the store. The old describe-only result (with
  `content`, for the caller to apply) is `Preset.write(fs, dry_run: true)`, which needs
  no read.
- Changed: `list`, `glob` and `grep` return paths relative to the filesystem root, the
  paths `read` takes. They used `Filesystem#all_files`, whose paths start with the root
  directory's name (`project/src/a.rb`, or `//a.rb` for a root named `/`).
- Changed: `list`, `glob` and `grep`'s `file_pattern` match the same way: `**/` matches
  zero or more directories (`src/**/*.rb` now finds `src/main.rb` in `list` and `grep`
  too), `*` and `?` stay within one directory, `[abc]` classes work in all three, and a
  pattern without `/` also matches the base name at any depth (`*.rb` finds
  `src/main.rb` in `glob` too, as it already did in `list` and `grep`). In `list`, `*`
  no longer crosses `/` (`src*` used to match `src/main.rb`); in `grep`, patterns are
  anchored (`*.rb` no longer matches `a.rb.bak`).
- Changed: a `Filesystem` passed in is never modified; read the edited tree from
  `Workspace.for(fs).filesystem`.
- Tests: `rake integration` runs the presets against the real `cosmos-llm-tool` gem in
  a process of its own (the unit tests mock `Tool.define`); `rake` runs both.
