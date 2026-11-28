# cosmos-llm-mcp

A [Model Context Protocol](https://modelcontextprotocol.io) client for the
cosmos-llm gems. It connects to an MCP server, lists its tools, and offers
them to a `Cosmos::Llm::Chat` (or a `Tool::Loop`) as ordinary
`Cosmos::Llm::Tool::Definition`s.

```ruby
require 'cosmos/llm/mcp'

files = Cosmos::Llm::MCP.connect(command: %w[npx -y @modelcontextprotocol/server-filesystem /srv/docs])

chat = Cosmos::Llm.chat(provider: :anthropic, model: 'claude-sonnet-4-6')
chat.with_toolset(:files, files).ask('Which docs mention retention?')
```

`MCP.connect` connects at once and raises if it cannot. `Server.new` takes
the same options and connects lazily, the first time its tools are needed.

## Transports

- **stdio.** `command:` runs the server as a subprocess, without a shell,
  and speaks newline-delimited JSON-RPC on its stdin and stdout. `args:`,
  `env:` and `cwd:` are optional. The last lines the server writes to stderr
  are kept for error messages.
- **Streamable HTTP.** `url:` POSTs each message to one endpoint and reads
  the reply as JSON or as an event stream. It needs HTTPS unless the host is
  loopback, and it never follows a redirect. `headers:` are sent with every
  request, and `bearer:` is a token or a callable that returns one. A
  callable is asked again after a 401 or 403. Before each request the
  endpoint is checked against `egress_policy:` (a
  `Cosmos::Llm::Egress::Policy`, route `:mcp`). A denial raises
  `Egress::DeniedError`, and nothing is sent.
- **Your own.** `transport:` takes an object with `open`, `request`,
  `notify`, `alive?` and `close`, or a block that builds one.

The client asks for protocol version 2025-06-18 and also accepts 2025-03-26
and 2024-11-05.

## Server classes

```ruby
class GitHub < Cosmos::Llm::MCP::Server
  command 'github-mcp-server', 'stdio', env: { 'GITHUB_TOKEN' => ENV.fetch('GITHUB_TOKEN') }
  only :search_issues, :get_issue, :create_issue
  prefix 'gh_'
  tool :create_issue, as: :open_issue, fixed_arguments: { owner: 'acme', repo: 'web' }
  backoff 60
end

chat.with_toolset(:github, GitHub.new)
GitHub.new.call(:search_issues, query: 'login').text   # a direct call, no model
```

| Setting | Meaning |
|---|---|
| `command` / `url` / `transport` | how to reach the server |
| `only`, `except` | which tools to offer, by their server names |
| `prefix` | put before every offered name |
| `tool name, as:, fixed_arguments:, requires_approval:, description:` | settings for one tool. Fixed arguments are sent on every call and removed from the schema the model sees |
| `requires_approval` | `:destructive` (the default), `true`, `false`, or a block given the `ToolInfo` |
| `trusted` | do not fence results as untrusted content |
| `timeout`, `backoff` | seconds per request, and seconds an unreachable server is left alone |
| `egress_policy` | for HTTP servers |
| `on_progress { \|tool, progress\| }`, `on_log { \|params\| }` | progress and log notifications |
| `server_name` | the name used in events and messages (default: the class name in snake case) |

Each setting can also be passed as a keyword to `new` or `connect`, and a
keyword wins over the class. A subclass keeps its parent's settings.

A name given to `only`, `except` or `tool` that the server does not have
raises `MissingToolError` at connect. Tool names that providers would reject
(dots, slashes) are rewritten to `[a-zA-Z0-9_-]`, at most 64 characters.

## How tools are mapped

Each server tool keeps its JSON Schema, and its MCP annotations carry over:

| MCP | Tool gem |
|---|---|
| `readOnlyHint: true` | `effect :read_only` |
| `readOnlyHint: false`, or `destructiveHint: true` | `effect :mutating` |
| `idempotentHint: true` | `idempotent` |
| `_meta["cosmos/billable"]: true` | `billable` |

This is the shape the Rust `ToolServer` in `cosmos-llm-backend` writes.
`ToolInfo` is the data form of one `tools/list` entry. A hint the server did
not give stays `nil`.

**Approvals.** By default a tool needs approval unless it is read-only or
says `destructiveHint: false`. That follows MCP's own default, where a tool
that may write is treated as destructive. In a `Chat` the call waits
(`chat.pending_approvals`) until it is approved. Hints are the server's own
claims, so give a server you do not trust `requires_approval true`.

**Results** are external text. The text of a result is rendered as one
keyed `untrusted-content` block under a warning line, the same rendering as
the Rust `untrusted::render_tool_value`, with source `mcp:<server>/<tool>`.
Images stay image blocks. `isError` makes an error result, and
`structuredContent` is kept as the outcome's `display`.

## Outages

When a server cannot be reached or exits, `tools` returns no tools, so the
chat's next request leaves them out and the chat goes on. The server is then
left alone for `backoff` seconds (60 by default), or for the `Retry-After`
an HTTP server sent. A call that fails becomes an error result that the
model can read. Every change of state sends a `mcp_server` instrumentation
event (`Cosmos::Llm.subscribe('mcp_server')`) with the status
(`:connected`, `:outage` or `:closed`), the error class and the backoff. The
event never includes tool inputs, results or URLs. `server.status` and
`server.retry_in` report the same thing.

## Resources, prompts and progress

```ruby
server.resources                       # => [Resource]
server.read_resource('file:///readme') # => [ResourceContents]
server.resource_templates              # => [ResourceTemplate]
server.prompts                         # => [PromptInfo]
server.get_prompt(:review, code: src).messages.each { |m| chat.add_message(m) }
server.call(:index, path: '.') { |p| puts "#{p.progress}/#{p.total}" }
```

## Not yet

These are not built yet: OAuth (discovery, PKCE, refresh, a token store),
elicitation, the Tasks extension, a standing listener on the server's event
stream, and the 2026 stateless protocol revision. See
`lib/ruby/TODO/20261125-1074-mcp-client.md`.

## Tests

```sh
bundle exec rake test
```

The stdio tests run `test/fixtures/fake_server.rb` as a subprocess, and the
HTTP tests use an in-process fake connection and a loopback socket. Nothing
leaves the machine. To also run against the Rust `ToolServer`, build its
example first:

```sh
(cd ../../rust/cosmos-llm-backend && cargo build --example mcp_stdio_server --features mcp)
```

You can also point `COSMOS_MCP_RUST_SERVER` at the built binary.
