# cosmos-llm-backend

Drive the coding-agent CLI a user already has (Claude Code, Codex, OpenCode,
Gemini CLI) instead of running our own loop.

This is the Ruby half of the Rust crate
[cosmos-llm-backend](../../rust/cosmos-llm-backend). Both read the same
`data/backends.json` and `data/tool_names.json`, produce the same IRs, and
normalize the same recorded streams to the same events.

## Installation

```ruby
gem 'cosmos-llm-backend'
```

## Backends are data

Each CLI is a `BackendSpec`, plain data with no `run` method. It lists the
executables to look for, the version and auth probes, the model list, the
optional flags to probe for, an argument template, how the prompt is
delivered, and what the CLI prints. One engine reads every spec the same way,
so a new CLI needs a data entry, not code.

```ruby
require 'cosmos/llm/backend'

B = Cosmos::Llm::Backend

reg = B::Registry.builtin
reg.ids # => ["claude", "codex", "codex-app-server", "pi", "opencode", "gemini"]

# Your own specs load next to the built-ins. A bad entry is skipped and
# reported; the rest still load.
report = reg.load_file('config/backends.json')
report.loaded  # => ["mine"]
report.skipped # => ["\"broken\": backend \"broken\" is invalid: args[0]: unknown placeholder {nope}"]
```

The registry refuses a duplicate id (`DuplicateBackend`). Use `replace` to
override a built-in on purpose. TrongoScript has no Ruby binding yet, so a
`.trongo` file has to be converted to JSON with the Rust crate first.

## Detection

`Detector#detect` probes every spec in parallel. For each one it finds the
executable, then checks its version, login state, optional flags and models.
Each probe has its own timeout, so a CLI that hangs is reported as
unavailable and the others are still returned.

```ruby
detector = B::Detector.new(probe_timeout: 5)
found = detector.detect(reg.specs)
found.select(&:available).map(&:id) # => ["claude", "codex"]
found.first.has?('partial_messages') # => true
```

A flag is detected one of two ways. A `help` probe looks for it in the help
output. A `reject_check` probe passes the flag with a value nothing accepts.
A CLI that knows the flag rejects the value and names the flag. One that
doesn't says "unknown option". Results are cached by spec, executable path,
size and modification time, so reinstalling a CLI invalidates its entry.

## Planning and posture

`Backend.plan` turns a spec, a `Detected` and a `Turn` into an `Invocation`,
the exact command line. It is pure, so you can log or show what would run.
The prompt goes by the first delivery method that fits, so a prompt too big
for the command line goes by stdin instead.

There is no TTY, so an interactive approval prompt would hang. Most CLIs have
a "don't ask" flag for that. Those flags are off by default. A `Turn` is
`:supervised` unless you say otherwise:

| `approvals` in the spec | Supervised turn |
|---|---|
| `none`, may act or hang without its flags | refused |
| `denies`, refuses on its own | refused when the turn uses tools |
| `routed`, asks us over its protocol | allowed |

```ruby
codex = reg['codex']
found_codex = found.find { |d| d.id == 'codex' }
found_claude = found.find { |d| d.id == 'claude' }
turn = B::Turn.new(prompt: 'make the tests pass', cwd: '/src/app')
B.plan(codex, found_codex, turn) # raises PostureRefused

inv = B.plan(codex, found_codex, turn.with(posture: :unattended))
process = B.spawn(inv)
```

Approvals from a routed backend go through the client gem's approval layer.
`Approvals.request` builds a `Cosmos::Llm::ApprovalRequest`, and
`Approvals.decide` reads the approver's answer as a `Cosmos::Llm::Decision`
the same way the tool loop does. The protocol drivers that ask (ACP, the
Codex app-server) are not in this gem yet, so a routed backend can be planned
but not run (`UnsupportedFormat`).

## Running a turn and reading its events

`Backend.run` plans, spawns and reads one turn. Each CLI's stream becomes
the same events, Hashes in the Rust `AgentEvent` serde shape. That is the
shape `Cosmos::Llm::Tool::Loop.run(events:)` writes, so a frontend can read
a foreign agent's run like one of ours.

```ruby
outcome = B.run(reg['claude'], found_claude, turn.with(posture: :unattended)) do |event|
  print event['text'] if event['type'] == 'text_delta'
end
outcome.session_id # => "sess-1"
outcome.failed?    # => false
```

- `JsonLines` splits stdout into frames. A frame pretty-printed across lines
  is reassembled, up to 256 lines or 128 kB. If reassembly fails, each line
  is replayed on its own, so a valid frame is never lost.
- There is one normalizer each for Claude Code stream-json, Codex
  `exec --json`, OpenCode `run --format json`, Gemini CLI stream-json and
  plain text. They share an emitter that keeps the loop's event order. A turn
  runs from `turn_started` to `turn_finished`. A tool call runs from
  `tool_call_started` through `tool_call_ready` and `tool_started` to
  `tool_finished`. `usage` comes before the last `turn_finished`.
- Claude Code frames from a sub-agent never end the parent's turn. Its
  `stop_reason` is used once, whichever frame carries it.
- Tool names are mapped onto ours (`Bash` and `run_shell_command` both become
  `bash`) by `ToolNameMap`, using the crate's `data/tool_names.json`. The
  backend's own name stays on the event's `origin`.
- `PartialArgsFieldExtractor` reports a write's `file_path` as a
  `tool_call_target` as soon as its closing quote streams in.
- A crash, or an exit without a result, ends the run with an `error` event
  that carries the stderr tail. A `Cosmos::Llm::CancelToken` passed as
  `cancel:` kills the process and ends the turn as `interrupted`.

The Rust crate's recorded streams (`tests/fixtures/<backend>/*.jsonl`) are
replayed against their expected `*.events.json` here too, so both languages
normalize the same way.

## Development

```sh
bundle install
bundle exec rake test
bundle exec rubocop
```

The tests use fake CLIs (shell scripts) and the Rust crate's golden files.
They never run a real agent.

`rake build` runs `rake data:sync` first. It copies the crate's data files
into `data/`, which is git-ignored, so the packaged gem works outside the
repository.
