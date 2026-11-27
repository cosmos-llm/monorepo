# cosmos-llm-backend

Drive the coding-agent CLI a user already has (Claude Code, Codex, OpenCode,
Gemini CLI) instead of running our own loop.

Each CLI is a `BackendSpec`: plain data, with no `run()` method. One engine
reads every spec the same way, so supporting another CLI means adding data,
not code.

```rust
use cosmos_llm_backend::{plan, DetectOptions, Detector, PlanOptions, Posture, Registry, Turn};

let reg = Registry::builtin();
let detector = Detector::new(DetectOptions::default());
let found = detector.detect(reg.specs()).await;

let claude = reg.get("claude").unwrap();
let detected = found.iter().find(|d| d.id == "claude").unwrap();
let turn = Turn::new("make the tests pass", "/src/app").posture(Posture::Unattended);
let invocation = plan(claude, detected, &turn, &PlanOptions::default())?;
println!("{} {:?}", invocation.program.display(), invocation.args);
```

## Specs

The built-in specs are `data/backends.json` (with a TrongoScript twin,
`data/backends.trongo`). Load more from config with `Registry::load_json` or
`Registry::load_trongo`. Ids must be unique; `Registry::replace` overrides a
built-in on purpose. An entry that fails to parse or validate (say, a stream
format from a newer release) is skipped and reported, and the rest still load.

A spec lists:

- `bins`: the executable, then drop-in forks, searched on `PATH`.
- `version_args`, `auth_probe`, `models` (`static`, or a `command` with a
  fallback list).
- `capabilities_probe`: optional flags to detect, by `help` (the flag appears
  in `help_args` output) or `reject_check` (for hidden flags: pass the flag a
  value nothing accepts, and count it as supported only when the error names
  the flag and is not an "unknown option" complaint).
- `args`: the argument template, as rules with conditions and placeholders.
- `prompt_delivery`: `stdin`, `arg` or `file`, in preference order.
- `stream_format`, `approvals`, `mcp_injection`, `resume`, `env`.

### Argument templates

Rules render in order. A rule is emitted when all of its `when` conditions
hold and every placeholder it names has a value:

```json
{"args": ["--model", "{model}"]}
{"args": ["--add-dir", "{dir}"], "when": [{"type": "capability", "name": "add_dir"}]}
{"args": ["--permission-mode", "bypassPermissions"], "when": [{"type": "unattended"}]}
{"args": ["{prompt}"]}
```

| Placeholder | Value |
|---|---|
| `{model}` | the turn's model, unless absent or `default` |
| `{prompt}` | the prompt, only when delivered as an argument |
| `{prompt_file}` | the prompt file, only when delivered by file |
| `{resume_id}`, `{session_id}` | the session to continue; a new session id |
| `{cwd}` | the working directory |
| `{dir}`, `{image}` | each extra directory or image; the rule repeats |

Conditions are `capability`, `not_capability`, `unattended`, `supervised`,
`resuming` and `fresh`. Substitution is a single pass, so a prompt containing
`{model}` is passed through as is.

## Detection

`Detector::detect` probes every spec in parallel, with a timeout per probe.
A CLI that hangs or crashes comes back unavailable with a diagnostic, and the
others are unaffected. Detection probes the exact executable a run will spawn.
Results are cached by spec, path, size and modification time, so reinstalling
a CLI invalidates its entry. Timeouts are not cached.

## Prompt delivery

The first allowed method that fits is used. An argument must fit the
platform's limits: 128 KiB per argument on Linux, and 32 767 characters for
the whole Windows command line (8 191 through a `.cmd` shim), measured after
quoting. A larger prompt falls through to stdin or a file. Stdin is written in
the background, so a large prompt cannot deadlock against a full stdout pipe.

## Posture

There is no TTY, so an interactive approval prompt would hang. Specs mark
each CLI's "don't ask" flags with the `unattended` condition, and they are
**off by default**. A `Turn` is `Posture::Supervised` unless the caller passes
`Posture::Unattended`.

| `approvals` | Supervised, tools | Supervised, no tools | Unattended |
|---|---|---|---|
| `routed` (ACP) | allowed | allowed | allowed |
| `denies` (Claude Code, Codex, Gemini CLI) | refused | allowed | allowed |
| `none` (OpenCode) | refused | refused | allowed |

`denies` means the CLI's non-interactive mode refuses calls that need
approval on its own; `none` means it may act without asking, or wait on a
prompt. No built-in spec routes approvals yet; that is the ACP client.

## Features

| Feature | Default | Adds |
|---|---|---|
| `trongo` | yes | `trongo::from_trongo` / `to_trongo`, `Registry::load_trongo` |

## License

MIT
