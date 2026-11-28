## [Unreleased]

- Changed: `MCP::Untrusted` is now the tool gem's `Tool::Untrusted`, the one renderer for
  all external text (`lib/TODO/-1138`); MCP results render exactly as before.

- Added the gem (1074, stages 1 and part of 2): an MCP client whose server tools are
  `Cosmos::Llm::Tool::Definition`s.
  - `MCP.connect(command:|url:, ...)` connects at once. `Server.new(...)` and server
    classes (`command`, `url`, `transport`, `only`, `except`, `prefix`,
    `tool name, as:, fixed_arguments:`, `requires_approval`, `trusted`, `timeout`,
    `backoff`, `egress_policy`, `on_progress`, `on_log`) connect lazily. A server is a
    toolset: `chat.with_toolset(:name, server)`.
  - Transports: stdio (newline-delimited JSON-RPC to a subprocess, no shell) and
    Streamable HTTP (JSON or event-stream replies, `Mcp-Session-Id`, HTTPS unless
    loopback, no redirects, the `:mcp` egress route, bearer tokens with one retry after
    a 401). Protocol 2025-06-18, falling back to 2025-03-26 and 2024-11-05.
  - `ToolInfo` is the IR for one `tools/list` entry. `readOnlyHint`, `destructiveHint`,
    `idempotentHint` and `_meta["cosmos/billable"]` map onto `effect`, `idempotent` and
    `billable`. A tool that is not read-only and not `destructiveHint: false` requires
    approval by default.
  - Results are fenced as untrusted content (`Untrusted`, rendered as the Rust
    `untrusted::render_tool_value` renders one envelope) unless the server is `trusted`.
    Images stay image blocks, and `isError` makes an error result.
  - Outages: an unreachable or exited server offers no tools for `backoff` seconds (or
    its `Retry-After`), sends a `mcp_server` event, and a failed call is an error result.
    A declared tool missing on the server raises `MissingToolError` at connect.
  - Resources (`resources`, `resource_templates`, `read_resource`), prompts (`prompts`,
    `get_prompt`, as `Cosmos::Llm::Message`s), and progress notifications.
