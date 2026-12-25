# cosmos-llm-virtual-filesystem

A minimal in-memory virtual filesystem for LLM contexts.

It mirrors the Ruby `cosmos-llm-virtual-filesystem` gem: nested directories and
files, path-based lookup, per-entry metadata, and file content. Everything is
immutable once built, and the whole tree serializes with `serde`. There is no
async and no I/O; the only dependencies are `serde` and `thiserror`.

`cosmos-llm-context` uses it to give a prompt a sandboxed set of files, and
`cosmos-llm-tool` exposes it to agents through its file tools.

## Quick start

```rust
use cosmos_llm_virtual_filesystem::Filesystem;

let fs = Filesystem::build("/", |fs| {
    fs.directory("src", |src| {
        src.file("main.rs", Some("fn main() {}"), Default::default());
    });
});

let file = fs.find_file("src/main.rs").unwrap();
assert_eq!(file.content.as_deref(), Some("fn main() {}"));
```

## Requirements

Rust 1.75 or later.

## License

MIT. Enterprise support from [Durable Programming](https://durableprogramming.com).
