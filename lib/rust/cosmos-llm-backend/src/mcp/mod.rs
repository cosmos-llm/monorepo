//! Giving a foreign agent tools: per-run MCP bundles, per-backend
//! injection, and (feature `mcp`) a tool server for our own tools (`-1132`).
//!
//! ## The bundle and its lowering
//!
//! A [`ToolBundle`] lists the MCP servers one run gets. It rides on the
//! [`Turn`](crate::Turn) ([`Turn::tools`](crate::Turn::tools)), and
//! [`plan`](crate::plan) lowers it with [`lower`], a pure function with one
//! case per [`McpInjection`]:
//!
//! | Injection | Backend sees |
//! |---|---|
//! | `claude_mcp_json` | `.mcp.json` in the working directory, merged into one already there and put back after the run |
//! | `acp_merge` | `mcpServers` on ACP `session/new` and `session/load` |
//! | `opencode_env_content` | `OPENCODE_CONFIG_CONTENT` (`{"mcp": {...}}`) |
//! | `codex_config_args` | `-c mcp_servers.<name>.…` overrides, through the spec's `{mcp_arg}` rule (stdio servers only) |
//!
//! A turn with a bundle is refused for a backend with no injection.
//!
//! ## Our tools over MCP (feature `mcp`)
//!
//! [`ToolServer`] serves a `cosmos_llm_tool::Registry` as an MCP server
//! (`initialize`, `tools/list`, `tools/call`, `ping`; newline-delimited
//! JSON-RPC). Each `tools/call` goes through our
//! [`Approver`](cosmos_llm_tool::Approver), exactly as a native call
//! would, and the handler runs in our process, so hooks that wrap the
//! registry's handlers apply too.
//!
//! The agent starts MCP servers as subprocesses, but the registry and the
//! approver live in the host. So [`ToolServer::listen`] binds a loopback
//! socket with a per-run bearer token, and the agent is given a stdio relay
//! (the `cosmos-llm-mcp-relay` binary, or [`relay_stdio`] from the host's
//! own executable) that connects back and presents the token first.
//! [`ServerHandle::bundle`] builds the bundle entry for it.
//!
//! The token is in the agent's config (a file, an env var, a protocol
//! field), so register it with the trace redactor
//! ([`ServerHandle::token`] → `cosmos_llm_observe::Redactor::with_secret`).

mod bundle;
mod inject;
#[cfg(feature = "mcp")]
mod relay;
#[cfg(feature = "mcp")]
mod server;

pub use bundle::{McpServerSpec, McpTransport, ToolBundle};
pub use inject::{
    lower, write_files, InjectError, InjectedFile, McpLowering, WrittenFiles, CLAUDE_MCP_FILE,
    OPENCODE_CONFIG_ENV,
};
#[cfg(feature = "mcp")]
pub use relay::{relay_from_env, relay_stdio, ADDR_ENV, TOKEN_ENV};
#[cfg(feature = "mcp")]
pub use server::{ServerHandle, ToolServer, MCP_PROTOCOL_VERSION};

/// Why a bundle cannot be handed to a backend.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[non_exhaustive]
pub enum McpError {
    /// The backend's spec has no [`McpInjection`](crate::McpInjection).
    #[error("this backend takes no MCP servers")]
    Unsupported,
    /// A server's name has no usable characters.
    #[error("MCP server name {0:?} has no usable characters")]
    BadName(String),
    /// Two different servers share a name.
    #[error("two different MCP servers are named {0:?}")]
    DuplicateName(String),
    /// A server has no command or URL.
    #[error("MCP server {0:?} has no command or URL")]
    Incomplete(String),
    /// The bundle has local tools but no host server to serve them.
    #[error("the bundle has local tools but no host server")]
    LocalToolsUnserved,
    /// More than one server is marked as the host's.
    #[error("the bundle has more than one host server")]
    TwoHosts,
    /// The backend cannot take this server's transport.
    #[error("MCP server {server:?}: this backend cannot use {transport} servers")]
    Transport {
        /// The server.
        server: String,
        /// The transport.
        transport: &'static str,
    },
}
