## [Unreleased]

- Added: a write log on `Workspace` for output contracts (`lib/TODO/-1120`, the Ruby side of
  the Rust `FileTracker::run_writes`). `write_all` logs the paths it writes, and so do the
  `exec` presets for the files a command wrote; `write_mark`, `run_writes(since:)` (a
  `Tool::RunWrites`) and `check_output_contract(contract, succeeded:, since:)` check that a
  run wrote its declared file, so a file left over from an earlier run is
  `entry_not_touched`. A workspace is also an `output_fs:` for `Loop.run(output_contract:)`.

- Added: the `web_search` preset (`lib/TODO/-1138`, the Rust `web_search_tool`):
  `Preset.web_search(provider, Search::Config)` over any search provider (`name`, `base_url`,
  `search(request)`), with `Preset::TavilyProvider` (`TAVILY_API_KEY`; a missing key raises a
  typed `missing_key` error without making a request, redirects are not followed). `query`
  and `max_sources` (clamped to `1..max_sources`); a fallback summary from the top snippets
  when the provider gives no answer. The summary and every source's title and snippet are
  `UntrustedContent` envelopes, so the model reads them as keyed untrusted blocks; failures
  are `{"success": false, "error": <Search::Error>, "message": ...}`. Each search is checked
  with route `search` and the provider's base URL against the config's egress policy and
  the current configuration's (a configuration context carries it); a denied search never
  reaches the provider. Read-only.
- Changed: `webfetch` returns the page in an `UntrustedContent` envelope (`content.body`,
  source the final URL) instead of a bare string, is marked read-only, and checks every
  request and redirect with route `fetch` and the URL's origin against `webfetch(egress:)`
  and the current configuration's egress policy. A denied URL is never requested and comes
  back as `{success: false, error: "fetch is not allowed: ...", denial: {...}}`; a denied
  redirect is not followed (`"redirect is not allowed: ..."`).

- Added: the `catalog_fetch` preset (1103, Rust's `catalog_fetch_tool`):
  `Preset.catalog_fetch(catalogs, bodies:)` reads one `Context::Catalog` entry by
  `catalog` (optional with one catalog) and `id`. Only the entry's own body ref is read,
  so an id that looks like a path never reaches the filesystem; an unknown catalog or id
  is an error listing the valid names. `Preset.with_catalogs(chat, catalogs, bodies:)`
  puts the catalogs' index in the chat's system prompt and adds the tool.
- Tests: an integration test checks that a spilled `grep` result passes a chat's context
  budget (`Chat#with_context_budget`, client 1065) unchanged, and that an unspilled one is
  cut. No library change.
- Added: `Preset::SandboxPolicy`, the IR of what a sandboxed command may touch (1072):
  `name`, `description`, `readable` and `writable` paths (relative to the run directory,
  or absolute host paths), `network` (`SandboxNetwork`: `none`, `all`, or `allow` with
  hosts), `timeout_ms` and `env`. `to_h`/`from_h` round-trip
  `test/golden/sandbox_policy.json`; `summary` is the line an approver reads; `digest`.
  Presets: `isolated` (the default), `read_only`, `online`.
- Added: `Preset::Sandbox` backends taking a policy: `Sandbox::Gvisor` (the default; a
  fresh `runsc --rootless` container per command, empty read-only root, system
  directories read-only) and `Sandbox::Bubblewrap` (`bwrap --unshare-all`). Both answer
  `supported?` and `unsupported_reason(policy)`; `run` raises `Sandbox::Unsupported`
  instead of ever running unsandboxed, and both refuse a network host allowlist (no
  egress proxy yet). `Sandbox.verify!(backend, *policies)` checks at boot. Output is kept
  head and tail per stream (`Sandbox::HeadTail`, 20,000 characters), and the process
  group is killed on timeout.
- Added: escalation (`Preset::Escalation`). `exec` and `run_code` take
  `escalate_to: [policies]`; the tool then has `sandbox` (an enum of the names) and
  `reason` arguments, and a call naming a wider sandbox needs a single-use approval whose
  preview shows the command or code, the reason, the policy summary and the policy. The
  approval is bound to the call, checked again before the run and used once; it cannot
  be remembered. An unknown name is an error, never the default.
- Added: the `run_code` preset (`Preset.run_code(languages:, sandbox:, escalate_to:,
  mounts:, packages:)`): Ruby, Python, shell or JavaScript in a fresh directory per call;
  written files come back (images and PDFs as attachments, small text files inline);
  `mounts` appear read-only under `/mnt`; package sets are installed once by
  `Preset::PackageCache` and mounted read-only under `/packages`.
- Changed: `exec` runs under a `SandboxPolicy` (`sandbox:`, default `isolated`) through
  a backend (`backend:`, default gVisor), one container per command instead of one
  long-lived container (whose root filesystem was an empty directory, so `/bin/sh` could
  not have started in it). Its changes
  are now written to the workspace's store (`apply_changes: true`) without refreshing
  read stamps, so `edit` sees them as changed since the last read; deletions are applied
  too, symlinks are ignored, and `fs_changes` lists `path`, `change` (`created`,
  `modified`, `deleted`), `size` and `applied` (with the content only when
  `apply_changes: false`). Images and PDFs it writes come back as attachments (the
  result is then an `Outcome`). stdout and stderr are kept head and tail, lines stream
  as tool progress, a command refused the network reports `network_blocked: true` and
  a note, and each call reports its effect (`ShellEffect.command_effect`: `:read_only`
  for `cat`, `ls`, `git diff`...). `timeout` can shorten the policy's limit but not
  extend it. The result also has `sandbox`, `timed_out` and `duration_ms`.
- Removed: the mock-based `exec` unit test; `exec` is tested in `test/integration`
  against a fake backend, plus real Bubblewrap and gVisor tests that skip when the
  runtime is missing.

- Added: the `load_skill` preset (`Preset::LoadSkill`, `Preset.load_skill(set)`) over a
  `Cosmos::Llm::Context::SkillSet` (1073, 1105). `skill` takes an id from the index;
  a deprecated id forwards and the result carries a `warning`. Without `file` it
  returns the lowered skill (pre-flight line, path preamble, body); with `file`, one
  of the skill's listed side files, up to 256 KiB. Anything not listed (absolute
  paths, `..`, `SKILL.md`, symlinks out of the folder) is refused with the valid
  files named. `effect :read_only`, idempotent.
- Added: `Preset.with_skills(chat, set, only: nil)` puts the skill index in the
  chat's system prompt on every request (`Chat#with_extra_instructions`, so it is
  neither a message nor saved) and offers `load_skill`.
- Changed: depends on `cosmos-llm-context`. `preset/load_skill` is autoloaded, so
  the other presets do not load it.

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
