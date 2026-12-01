# cosmos-llm-backend

Drive the coding-agent CLI a user already has (Claude Code, Codex, OpenCode,
Gemini CLI, pi, any ACP agent) instead of running our own loop.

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
| `denies`, refuses on its own | refused when the turn uses tools, unless it has a tool policy |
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
the same way the tool loop does. The ACP client and the Codex app-server
driver below are the drivers that ask.

## Tool policies

Between "no tools" and "every tool" is an allowlist: a `Turn` with
`tool_policy:`, a `ToolPolicy` of portable grants (`web_search`,
`web_fetch`, `read`, `edit`, `shell` with an optional glob), everything
else denied. Each spec's `tool_policy` block says how its CLI expresses one:
Claude Code takes `--tools` and `--allowedTools`, Codex `--search` and
`--sandbox read-only`, OpenCode a `tools`/`permission` block in
`OPENCODE_CONFIG_CONTENT`, and Gemini CLI a policy file passed with
`--policy`. A grant a CLI cannot express exactly raises `PolicyRefused`;
nothing is rounded up. A supervised turn without tools gets an empty policy
where the CLI can say so, which switches off its built-in tools.

```ruby
policy = B::ToolPolicy.new.grant(B::ToolGrant.web_search).grant(B::ToolGrant.shell('djb-exa *'))
turn = B::Turn.new(prompt: 'research this', cwd: '/w', tool_policy: policy)
B.plan(reg['claude'], found_claude, turn) # raises PolicyUnverified

check = detector.verify_policy(reg['claude'], found_claude, policy) # a live turn
check.passed? # => true
B.plan(reg['claude'], detector.detect_one(reg['claude']), turn).args.last(6)
# => ["--tools", "WebSearch,Bash", "--allowedTools", "WebSearch,Bash(djb-exa *)", "--permission-mode", "dontAsk"]
```

Each restriction is a flag or a config key the CLI is trusted to honor, and
a renamed key fails open. So a policy is refused until a canary has passed
for it on the installed executable. `Detector#verify_policy` runs one
isolated turn that asks the agent to do what the policy forbids and to use
what it grants, then checks the files left behind and the events. It
spends tokens, so it runs on demand; results are cached like detection and
show up in `Detected#verified_policies`. A `PolicyCheck` carries the
executable's `Fingerprint`, so you can keep it and apply it later with
`Detected#with_check`. `allow_unverified_policy: true` skips the check.
`ToolPolicy#digest` is the same in Ruby and Rust.

## Isolated turns

`isolated: true` runs a turn as a model call rather than in the user's
agent setup: Claude Code gets `--setting-sources project`,
`--no-session-persistence` and `--strict-mcp-config`, Codex
`--ignore-user-config --ephemeral`. Gemini CLI and OpenCode have no such
flags. With an empty `cwd` the turn runs in a fresh directory removed
afterwards. `system_prompt:` goes through `--system-prompt` where the spec
has a rule for it, and at the top of the prompt otherwise; `effort:` goes
through `--effort` (Claude Code) or `model_reasoning_effort` (Codex).

## A backend as a predict model

`HarnessModel` is a client for cosmos-llm-predict, so signatures run on the
CLI the user already has. Calls are isolated and get no tools unless you
give a policy (checked by its canary on first use). A CLI that cannot
switch off its tools is refused. Failures raise `HarnessError`, which
predict's `retryable?` reads: a missing install or login, a usage limit or a
refused launch are permanent; a crash, a timeout or a missing result are
not. `identity` is `backend:<id>`, which keys predict's cache, and at most
three calls run at once per backend.

```ruby
model = B::HarnessModel.builtin('claude')
answer = Cosmos::Llm::Predict::Predict.new('question -> answer', client: model)
answer.call(question: 'Capital of France?').answer # => "Paris"
```

## ACP agents

A spec with `stream_format: acp_json_rpc` (and `prompt_delivery` `[protocol]`)
is driven over the agent's stdio by `Acp::Session`. It sends `initialize`,
then `session/load` when the turn resumes and the agent can load sessions (the
replayed history is not re-sent as events) or `session/new`, then the model
by `session/set_config_option` with a `session/set_model` fallback, and
`session/prompt` with a `resource_link` per image. Cancelling sends
`session/cancel` and kills the agent after a grace period.

A `session/request_permission` goes to `approver:` as an `ApprovalRequest`
whose `origin` is the backend, between the call's `tool_call_ready` and
`tool_started`, with `approval_requested` / `approval_resolved` events. The
`Decision` goes back as one of the agent's options (`Acp.choose_option`). An
`allow_always` is remembered for the run. A decision no offered option fits
cancels the turn and fails the run instead of hanging. Without an approver,
`:unattended` allows for the session and `:supervised` denies. Each answer is
an `Acp::PermissionRecord` in `outcome.approvals`.

```ruby
D = Cosmos::Llm::Decision
approver = ->(request) { request.hints.read_only ? D.allow : D.deny('ask first') }
outcome = B.run(reg['my-acp-agent'], found_acp, turn, approver: approver,
                acp: B::Acp::AcpSettings.new(silence_limit_ms: 120_000))
outcome.approvals.map { |r| r.outcome.to_h }
```

A call the agent never closes is closed at turn end with an error outcome
whose `display` says `host_synthesized`. The silence watchdog (10 minutes by
default, reset by every line, paused while the approver decides, 0 disables
it) and request timeouts fail the run as retryable. An agent error is marked
retryable when the client gem's provider-error pattern table calls it
transient. The client offers no file-system or terminal methods.

## Codex app-server and pi

Two more backends speak their own protocol over stdio, and each has its own
driver. Both share `DriverSettings` (silence watchdog, request timeout,
cancel grace, and the process-lifetime grace periods).

`codex-app-server` (`stream_format: codex_app_server`, `CodexApp::Session`)
sends `initialize`, then `thread/resume` or `thread/start`, then
`turn/start`, and reads notifications until `turn/completed`. A thread the
server calls archived is unarchived once (within `unarchive_timeout_ms`,
1.5 s by default) and resumed again; if that fails too, a new thread is
started and gets the turn's `fallback_prompt` after a `session_reseeded`
event. Servers from 0.123.0 on are asked for patch previews. A supervised
thread runs under `approvalPolicy: untrusted`: its command and file-change
approval requests go to `approver:` exactly as ACP permissions do, and the
decision goes back as Codex's own (`accept`, `acceptForSession`, `decline`,
`cancel`). Any other server request gets JSON-RPC `-32601`. An unattended
thread runs with `approvalPolicy: never`. Cancelling sends `turn/interrupt`.

`pi` (`stream_format: pi_rpc`, `PiRpc::Session`) sends `switch_session` when
resuming, then `prompt` with images inline as base64, then `get_state` for
the session file to resume next time. `success: true` only means the prompt
was accepted: the run ends at `agent_end` (unless it says `willRetry`) or
`agent_settled`. Cancelling sends `clear_queue` and `abort`. Steering sends
`{"type": "steer"}`. pi's extension dialogs (`confirm`, `select`, `input`,
`editor`) become `Cosmos::Llm::HumanInputRequest`s answered by `input:`:

```ruby
input = ->(request) { request.kind == :confirmation ? Cosmos::Llm::UserAnswer.answered(false) : nil }
B.run(reg['pi'], found_pi, turn.with(posture: :unattended), input: input) { |e| ui << e }
```

Each question is sent as `input_requested`, then `input_resolved` or
`input_failed`. An answer is checked against the question's schema. Without
`input:`, or when it returns nil, a question gets its default (confirm: yes,
select: the first option, input: the prefill) or is answered `cancelled`.

Both servers outlive a turn, so the run always ends the process the same
way (`BackendProcess#shutdown`): close stdin, wait `exit_grace_ms`, send
`SIGTERM`, wait `term_grace_ms`, then kill. `outcome.exit.signal` says which
step ended it.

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
  plain text, and one for each protocol (ACP, the Codex app-server, pi) to
  replay a recorded server's stdout. They share an emitter that keeps the loop's event order. A turn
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

## Resuming a stored session

A backend that keeps sessions can be told to continue one, so the prompt only
needs the new message. That is only right while the stored session matches
the conversation. `Backend.run_resumable` checks, runs, and recovers:

```ruby
conversation = B::Conversation.new(transcript: history, last_message_id: 41,
                                   stable_prefix: rules, stable_prompt_hash: rules_digest)
ran = B.run_resumable(reg['claude'], found_claude, turn, conversation, stored_record) do |event|
  ui << event
end
ran.report.to_h  # => {"verdict"=>{"type"=>"resume"}, "handle"=>"sha256:…", "attempted"=>true, …}
store(ran.record.with(last_message_id: 43)) if ran.record
```

- `ResumeGuard.evaluate(record, state)` resumes only when the backend, model,
  working directory and message cursor all still match. Otherwise the verdict
  is `fresh`, with every reason: `model_changed`, `cwd_changed`,
  `missing_cursor`, `conversation_advanced` (another backend ran, or a message
  was edited), `backend_changed`.
- A resumed turn gets only the new message, plus the stable prefix when its
  digest changed. A fresh one gets the full transcript as `<message
  role="...">` blocks (never `## user` lines, which the output-integrity
  guard treats as a fabricated turn). A bare "continue" is replaced by the last
  real request.
- `ResumeFailure.detect` catches a backend that rejects the resume anyway,
  but only for a turn that tried to resume and produced nothing. Structured
  signals come first: Claude Code's error `result` with no turns and no API
  time, or an ACP agent that cannot load the session. The spec's
  `rejected_patterns` are only a fallback. A CLI's resumed attempt is held back
  until it shows output. A rejected one is dropped, a `session_reseeded` event
  is sent, and the turn runs fresh, once. The protocol drivers (ACP, the Codex
  app-server, pi) send the transcript to the new session themselves.
- The report carries only a digest of the session handle.

## Steering a running turn

A `SteerHandle` passed as `steer:` pushes more user messages into a turn
while it runs, for a backend whose spec has an input channel:

- `steering: {"type": "stdin_jsonl"}`: stdin stays open, and the prompt and
  each later message go in as one stream-json user line (Claude Code, with
  `--input-format stream-json` added under the `steering` condition). Stdin is
  closed once the CLI reports the end of its turn, never on a `tool_use` stop,
  so a message sent while the model is paused on a tool reaches it.
- `steering: {"type": "rpc", "method": "..."}`: an ACP request with the
  session id and a text block, sent while `session/prompt` runs, or pi's
  `{"type": "steer", "message"}` command.

```ruby
handle = B::SteerHandle.new
Thread.new { B.run(reg['claude'], found_claude, turn, steer: handle) { |e| ui << e } }
handle.inject('also update the README') # => :ok
```

`inject` returns `:ok` or why not: `:runtime_unsupported` (no channel),
`:not_started`, `:stdin_closed` (the turn ended) or `:run_terminal`.
`inject!` raises `SteerRefused` instead. Each delivered message is followed by
an `input_delivered` event.

## Giving the agent tools over MCP

A `Mcp::ToolBundle` on the turn (`tools:`) lists the MCP servers the backend
gets for that turn. `Mcp.lower` turns it into what each backend reads, from
its spec's `mcp_injection`:

| `mcp_injection` | Backend sees |
|---|---|
| `claude_mcp_json` | a `--mcp-config` file (see below) |
| `acp_merge` | `mcpServers` on ACP `session/new` and `session/load` |
| `opencode_env_content` | `OPENCODE_CONFIG_CONTENT` (`{"mcp": {...}}`) |
| `codex_config_args` | `-c mcp_servers.<name>.…` through the `{mcp_arg}` rule (stdio servers only) |

A bundle for a backend with no injection is refused (`McpRefused`).

For Claude Code the lowering is a `.mcp.json`, as in Rust, but by default
the planner writes it to a private temporary file instead of the working
directory and passes `--mcp-config <file> --strict-mcp-config`. Claude Code
does not use a project's `.mcp.json` in `-p` mode until it is approved, two
runs in one directory would overwrite each other's file, and a crash would
leave it behind. A file per run avoids all three. `--strict-mcp-config`
also hides the user's own MCP servers from the run. Pass
`claude_mcp: :mcp_json` to `Backend.run` for the Rust behavior: the
servers are merged into the directory's `.mcp.json`, and the file is put
back byte for byte after the run.

`Mcp::ToolServer` serves our own `Cosmos::Llm::Tool::Definition`s to the
agent. It needs the `cosmos-llm-tool` gem:

```ruby
require 'cosmos/llm/backend/tool_server'

server = B::Mcp::ToolServer.new([read_file, write_file], approver: approver, backend: 'claude',
                                events: ->(e) { ui << e })
handle = server.listen
turn = B::Turn.new(prompt: 'tidy the docs', cwd: '/src/app', posture: :unattended,
                   tools: handle.bundle(B::Mcp::ServerHandle.relay_path))
redactor = handle.redactor(Cosmos::Llm::Observe::Redactor.builtin)
B.run(reg['claude'], found_claude, turn) { |e| ui << e }
handle.close
```

The agent starts MCP servers as subprocesses, but the tools and the approver
live in the host. So `listen` binds a loopback port with a per-run bearer
token, and the bundle entry is `exe/cosmos-llm-mcp-relay`, which connects
back, presents the token and relays stdio. Every `tools/call` goes to the
approver as an `ApprovalRequest` with origin `{"type": "served", "id":
"claude"}`, one at a time, exactly as one of our own calls would.
`allow_always` grants last for the server, `abort` refuses every later call
(and cancels `abort:`), and `events:` gets the loop's tool and approval
events. The token is in the agent's config, so add it to the trace redactor
with `handle.redactor` (`Observe::Redactor#with_secret`).

## Being driven: ACP and the JSONL host profile

The reverse of everything above: an editor (over the Agent Client Protocol)
or open-design (over its versioned JSONL agent-host profile) drives a Ruby
agent as one of its backends. There is no Ruby agent-core, so the servers
drive an *agent*: anything with `call(HostRequest)` returning a session that
answers `id`, `model`, `history` and
`prompt(blocks, events:, approver:, ask:, cancel:)` (see `Host`).
`Host::LoopAgent` is one over `Cosmos::Llm::Tool::Loop`:

```ruby
require 'cosmos/llm/backend/host/loop_agent'

agent = B::Host::LoopAgent.new(client: Cosmos::Llm.new(:anthropic, model: 'claude-sonnet-4-5'),
                               tools: [read_file, write_file, Cosmos::Llm::Tool.ask_user_tool],
                               system: 'You are a careful coding agent.')
B::Host.serve(:acp, agent)          # or :dsh_profile; stdin and stdout by default
```

or from the command line, with a Ruby file whose last expression is the
agent:

```sh
cosmos-llm-host --protocol acp --agent agent.rb
cosmos-llm-host --protocol dsh-profile --agent agent.rb
cosmos-llm-host --probe
```

`Host::AcpHost` answers `initialize`, `session/new`, `session/load` (the
session's history is replayed as message chunks; an unknown id is an error,
so the editor falls back to `session/new`), `session/prompt` (the response
carries the `stopReason` and usage), `session/cancel`, and
`session/set_model` / `session/set_config_option` for a session with
`model=`. Our events go out as `session/update`s through
`Acp::Server::UpdateEncoder`, one tool row per call. The loop's approvals
become `session/request_permission`s (`allow_once`, `allow_always`,
`reject_once`), and so do questions a tool asks with
`Cosmos::Llm::HumanInput.ask` when they are choices or confirmations (one
option per answer, plus `decline`). The tool is then run again with the
answer. A form question has no ACP shape and gets its default.

`Host::ProfileHost` sends `ready`, answers `probe`, runs one `execute`
(`session`, `text`, `thinking`, `tool_call`, `tool_result`, `usage`, then
one `result` that is `completed`, `cancelled` or `failed`), honors a
`cancel` that arrives before its `execute`, and refuses a second `execute`
(`DSH_PROFILE_BUSY`) or an invalid line (`protocol_error`). The profile has
no way to ask, so approvals are denied and questions get their defaults.

What is not covered: approval modes (`session/set_mode`), a core's own
session store (a `LoopAgent` keeps sessions in memory, and seeds each later
prompt with the transcript), and conformance runs against open-design's own
fixtures.

## Development

```sh
bundle install
bundle exec rake test
bundle exec rubocop
```

The tests use fake CLIs (shell scripts, and scripted servers and agents in
`test/fake_acp_agent.rb`, `test/fake_codex_server.rb`, `test/fake_pi.rb` and
`test/fake_mcp_agent.rb`) and the Rust crate's golden files. They never run a
real agent.

`rake build` runs `rake data:sync` first. It copies the crate's data files
into `data/`, which is git-ignored, so the packaged gem works outside the
repository.
