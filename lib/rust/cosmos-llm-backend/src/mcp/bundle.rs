//! The per-run tool bundle IR: which MCP servers a foreign agent gets.

use std::collections::BTreeMap;

use cosmos_llm_tool::ToolSpec;
use serde::{Deserialize, Serialize};

use super::McpError;

/// The tools a foreign agent gets for one run.
///
/// `mcp_servers` are handed to the backend as its spec's
/// [`McpInjection`](crate::McpInjection) says ([`super::lower`]).
/// `local_tools` are our own tools, which the agent reaches through the one
/// server marked [`McpServerSpec::host`]: our
/// [`ToolServer`](super::ToolServer) (feature `mcp`), which puts each call
/// through our approver. They are listed here so the run's record says what
/// was offered; a bundle with local tools and no host server is refused.
///
/// # Examples
///
/// ```
/// use cosmos_llm_backend::mcp::{McpServerSpec, ToolBundle};
///
/// let bundle = ToolBundle::new()
///     .server(McpServerSpec::stdio("crm", "crm-mcp").arg("--readonly"))
///     .server(McpServerSpec::http("docs", "https://docs.example/mcp"));
/// assert_eq!(bundle.mcp_servers.len(), 2);
/// assert!(bundle.checked().is_ok());
/// ```
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct ToolBundle {
    /// The servers, in order.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub mcp_servers: Vec<McpServerSpec>,
    /// Our tools, served by the host server.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub local_tools: Vec<ToolSpec>,
}

impl ToolBundle {
    /// An empty bundle.
    pub fn new() -> Self {
        Self::default()
    }

    /// Whether there is nothing to hand over.
    pub fn is_empty(&self) -> bool {
        self.mcp_servers.is_empty() && self.local_tools.is_empty()
    }

    /// Adds a server.
    #[must_use]
    pub fn server(mut self, server: McpServerSpec) -> Self {
        self.mcp_servers.push(server);
        self
    }

    /// Adds local tools.
    #[must_use]
    pub fn local_tools(mut self, tools: impl IntoIterator<Item = ToolSpec>) -> Self {
        self.local_tools.extend(tools);
        self
    }

    /// The bundle with names sanitized and duplicates removed.
    ///
    /// A name keeps ASCII letters, digits, `_` and `-`; anything else
    /// becomes `_`. Two servers that end up with the same name are merged
    /// when they are identical, and refused when they are not. Local tools
    /// with no host server are refused, as are two host servers.
    ///
    /// # Errors
    ///
    /// See [`McpError`].
    pub fn checked(&self) -> Result<Self, McpError> {
        let mut servers: Vec<McpServerSpec> = Vec::new();
        for s in &self.mcp_servers {
            let mut s = s.clone();
            s.name = sanitize_name(&s.name)?;
            s.transport.check(&s.name)?;
            match servers.iter().find(|o| o.name == s.name) {
                Some(o) if *o == s => {}
                Some(_) => return Err(McpError::DuplicateName(s.name)),
                None => servers.push(s),
            }
        }
        let hosts = servers.iter().filter(|s| s.host).count();
        if hosts > 1 {
            return Err(McpError::TwoHosts);
        }
        if hosts == 0 && !self.local_tools.is_empty() {
            return Err(McpError::LocalToolsUnserved);
        }
        Ok(Self {
            mcp_servers: servers,
            local_tools: self.local_tools.clone(),
        })
    }
}

/// One MCP server.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct McpServerSpec {
    /// The name the agent knows it by; its tools show up as
    /// `mcp__<name>__<tool>` in most CLIs.
    pub name: String,
    /// How to reach it.
    pub transport: McpTransport,
    /// This is our own tool server, which serves the bundle's
    /// [`ToolBundle::local_tools`].
    #[serde(default, skip_serializing_if = "is_false")]
    pub host: bool,
}

#[allow(clippy::trivially_copy_pass_by_ref)]
fn is_false(b: &bool) -> bool {
    !*b
}

impl McpServerSpec {
    /// A server the agent starts as a subprocess.
    pub fn stdio(name: impl Into<String>, command: impl Into<String>) -> Self {
        Self {
            name: name.into(),
            transport: McpTransport::Stdio {
                command: command.into(),
                args: Vec::new(),
                env: BTreeMap::new(),
            },
            host: false,
        }
    }

    /// A server the agent reaches over streamable HTTP.
    pub fn http(name: impl Into<String>, url: impl Into<String>) -> Self {
        Self {
            name: name.into(),
            transport: McpTransport::Http {
                url: url.into(),
                headers: BTreeMap::new(),
            },
            host: false,
        }
    }

    /// Adds an argument to a stdio server; ignored for HTTP.
    #[must_use]
    pub fn arg(mut self, arg: impl Into<String>) -> Self {
        if let McpTransport::Stdio { args, .. } = &mut self.transport {
            args.push(arg.into());
        }
        self
    }

    /// Sets an environment variable of a stdio server, or a header of an
    /// HTTP one.
    #[must_use]
    pub fn env(mut self, key: impl Into<String>, value: impl Into<String>) -> Self {
        match &mut self.transport {
            McpTransport::Stdio { env, .. } => env.insert(key.into(), value.into()),
            McpTransport::Http { headers, .. } => headers.insert(key.into(), value.into()),
        };
        self
    }

    /// Marks the server as our own tool server.
    #[must_use]
    pub fn host(mut self, on: bool) -> Self {
        self.host = on;
        self
    }
}

/// How an agent reaches an MCP server.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum McpTransport {
    /// The agent spawns `command args` and speaks JSON-RPC on its stdio.
    Stdio {
        /// The executable.
        command: String,
        /// Its arguments.
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        args: Vec<String>,
        /// Extra environment.
        #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
        env: BTreeMap<String, String>,
    },
    /// Streamable HTTP.
    Http {
        /// The endpoint.
        url: String,
        /// Headers to send, such as `Authorization`.
        #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
        headers: BTreeMap<String, String>,
    },
}

impl McpTransport {
    fn check(&self, name: &str) -> Result<(), McpError> {
        let empty = match self {
            Self::Stdio { command, .. } => command.trim().is_empty(),
            Self::Http { url, .. } => url.trim().is_empty(),
        };
        if empty {
            return Err(McpError::Incomplete(name.to_owned()));
        }
        Ok(())
    }
}

/// A server name made safe for every CLI's config and tool-name scheme.
fn sanitize_name(name: &str) -> Result<String, McpError> {
    let clean: String = name
        .trim()
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '_' || c == '-' {
                c
            } else {
                '_'
            }
        })
        .collect();
    if clean.chars().all(|c| c == '_') {
        return Err(McpError::BadName(name.to_owned()));
    }
    Ok(clean)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn names_are_sanitized_and_duplicates_merged_or_refused() {
        let b = ToolBundle::new()
            .server(McpServerSpec::stdio("my crm", "crm"))
            .server(McpServerSpec::stdio("my.crm", "crm"));
        let c = b.checked().unwrap();
        assert_eq!(c.mcp_servers.len(), 1);
        assert_eq!(c.mcp_servers[0].name, "my_crm");

        let b = ToolBundle::new()
            .server(McpServerSpec::stdio("a", "one"))
            .server(McpServerSpec::stdio("a", "two"));
        assert_eq!(b.checked(), Err(McpError::DuplicateName("a".into())));
        let b = ToolBundle::new().server(McpServerSpec::stdio("..", "x"));
        assert_eq!(b.checked(), Err(McpError::BadName("..".into())));
        let b = ToolBundle::new().server(McpServerSpec::stdio("x", " "));
        assert_eq!(b.checked(), Err(McpError::Incomplete("x".into())));
    }

    #[test]
    fn local_tools_need_exactly_one_host() {
        let b = ToolBundle::new().local_tools([ToolSpec::new("read")]);
        assert_eq!(b.checked(), Err(McpError::LocalToolsUnserved));
        let b = b.server(McpServerSpec::stdio("cosmos", "relay").host(true));
        assert!(b.checked().is_ok());
        let b = b.server(McpServerSpec::stdio("cosmos2", "relay").host(true));
        assert_eq!(b.checked(), Err(McpError::TwoHosts));
    }
}
