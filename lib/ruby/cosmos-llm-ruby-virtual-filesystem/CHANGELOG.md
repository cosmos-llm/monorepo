## [Unreleased]

- Added: `Store`, a mutable file store for tools (the Ruby side of the Rust `ToolFs`).
  An implementation provides `list`, `read`, `write` and `delete`; the module adds
  `digest` (`"sha256:<hex>"`), `find`, `exist?`, `entries`, an all-or-nothing
  `write_all` and a reentrant `synchronize`. `Store.normalize_path` gives the
  root-relative form (refusing `..` above the root and null bytes) and `Store.coerce`
  makes a store from a `Filesystem` or a directory path.
- Added: `Store::Memory`, a `Filesystem` in a mutable handle. Each write builds a new
  tree and swaps it in, so `#filesystem` snapshots never change and the tree passed in
  is left as it was. `write_all` swaps once, so it is atomic.
- Added: `Store::Directory`, a directory on disk. Paths stay inside the root, symlinks
  are never followed, hidden files are skipped and refused unless `hidden: true`, and
  writes are atomic (a temporary file renamed over the target, keeping permissions).
  `write_all` puts back the files already written when a later write fails.
- Added: `Filesystem#with_file(path, content, attributes:)` and `#without_file(path)`,
  which return a new tree sharing the untouched subtrees, `#relative_files` (paths
  relative to the node, the paths `find_file` takes, unlike `all_files`), and
  `#deep_copy`.
