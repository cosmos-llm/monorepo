//! Lowering a [`ToolBundle`] into what one backend reads, and writing the
//! files that needs.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};

use super::bundle::{McpServerSpec, McpTransport, ToolBundle};
use super::McpError;
use crate::spec::McpInjection;

/// The file Claude Code reads project MCP servers from.
pub const CLAUDE_MCP_FILE: &str = ".mcp.json";

/// The environment variable OpenCode reads extra config from.
pub const OPENCODE_CONFIG_ENV: &str = "OPENCODE_CONFIG_CONTENT";

/// What a backend needs to see a [`ToolBundle`]: the output of [`lower`].
///
/// [`plan`](crate::plan) folds it into the
/// [`Invocation`](crate::Invocation): `files` onto
/// [`Invocation::files`](crate::Invocation::files), `env` into its env,
/// `args` into the `{mcp_arg}` rule, and `protocol_fields` onto the
/// [`ProtocolTurn`](crate::ProtocolTurn).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct McpLowering {
    /// Files to write into the working directory before spawning.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub files: Vec<InjectedFile>,
    /// Environment to add.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub env: BTreeMap<String, String>,
    /// Arguments, substituted for `{mcp_arg}` one per repeat.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub args: Vec<String>,
    /// Fields for the stream protocol's session request (ACP
    /// `mcpServers`).
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub protocol_fields: BTreeMap<String, Value>,
}

impl McpLowering {
    /// Whether the lowering changes nothing.
    pub fn is_empty(&self) -> bool {
        self.files.is_empty()
            && self.env.is_empty()
            && self.args.is_empty()
            && self.protocol_fields.is_empty()
    }
}

/// A JSON file written into the working directory for the run, and put back
/// afterwards.
///
/// When the file already exists it must hold a JSON object. Each top-level
/// key of `contents` whose value is an object is merged into the existing
/// object at that key (ours win on a clash); other keys are replaced. When
/// the run ends the original bytes are restored, or the file removed if
/// there was none.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct InjectedFile {
    /// Relative to the working directory.
    pub path: PathBuf,
    /// What to write (or merge).
    pub contents: Value,
}

/// Lowers `bundle` for a backend whose spec says `injection`. Pure.
///
/// The bundle is [checked](ToolBundle::checked) first. An empty bundle
/// lowers to nothing for every backend.
///
/// # Errors
///
/// [`McpError`] for a bad bundle, a backend with no injection, or a
/// transport the backend cannot take.
///
/// # Examples
///
/// ```
/// use cosmos_llm_backend::mcp::{lower, McpServerSpec, ToolBundle};
/// use cosmos_llm_backend::McpInjection;
///
/// let bundle = ToolBundle::new().server(McpServerSpec::stdio("crm", "crm-mcp").env("K", "v"));
/// let l = lower(&bundle, McpInjection::ClaudeMcpJson).unwrap();
/// assert_eq!(l.files[0].path.to_str(), Some(".mcp.json"));
/// assert_eq!(l.files[0].contents["mcpServers"]["crm"]["command"], "crm-mcp");
///
/// let l = lower(&bundle, McpInjection::AcpMerge).unwrap();
/// assert_eq!(l.protocol_fields["mcpServers"][0]["env"][0]["name"], "K");
/// ```
pub fn lower(bundle: &ToolBundle, injection: McpInjection) -> Result<McpLowering, McpError> {
    let mut out = McpLowering::default();
    if bundle.is_empty() {
        return Ok(out);
    }
    let bundle = bundle.checked()?;
    let servers = &bundle.mcp_servers;
    match injection {
        McpInjection::None => return Err(McpError::Unsupported),
        McpInjection::ClaudeMcpJson => {
            let mut map = Map::new();
            for s in servers {
                map.insert(s.name.clone(), claude_entry(s));
            }
            out.files.push(InjectedFile {
                path: PathBuf::from(CLAUDE_MCP_FILE),
                contents: json!({ "mcpServers": map }),
            });
        }
        McpInjection::AcpMerge => {
            let list: Vec<Value> = servers.iter().map(acp_entry).collect();
            out.protocol_fields
                .insert("mcpServers".to_owned(), Value::Array(list));
        }
        McpInjection::OpencodeEnvContent => {
            let mut map = Map::new();
            for s in servers {
                map.insert(s.name.clone(), opencode_entry(s));
            }
            out.env.insert(
                OPENCODE_CONFIG_ENV.to_owned(),
                json!({ "mcp": map }).to_string(),
            );
        }
        McpInjection::CodexConfigArgs => {
            for s in servers {
                out.args.extend(codex_args(s)?);
            }
        }
    }
    Ok(out)
}

fn claude_entry(s: &McpServerSpec) -> Value {
    match &s.transport {
        McpTransport::Stdio { command, args, env } => {
            json!({"type": "stdio", "command": command, "args": args, "env": env})
        }
        McpTransport::Http { url, headers } => {
            json!({"type": "http", "url": url, "headers": headers})
        }
    }
}

fn pairs(map: &BTreeMap<String, String>) -> Vec<Value> {
    map.iter()
        .map(|(k, v)| json!({"name": k, "value": v}))
        .collect()
}

fn acp_entry(s: &McpServerSpec) -> Value {
    match &s.transport {
        McpTransport::Stdio { command, args, env } => {
            json!({"name": s.name, "command": command, "args": args, "env": pairs(env)})
        }
        McpTransport::Http { url, headers } => {
            json!({"type": "http", "name": s.name, "url": url, "headers": pairs(headers)})
        }
    }
}

fn opencode_entry(s: &McpServerSpec) -> Value {
    match &s.transport {
        McpTransport::Stdio { command, args, env } => {
            let mut cmd = vec![command.clone()];
            cmd.extend(args.iter().cloned());
            json!({"type": "local", "command": cmd, "environment": env, "enabled": true})
        }
        McpTransport::Http { url, headers } => {
            json!({"type": "remote", "url": url, "headers": headers, "enabled": true})
        }
    }
}

/// `-c mcp_servers.<name>.<key>=<toml>` pairs. A JSON string or array of
/// strings is also a valid TOML value, so `serde_json` renders them.
fn codex_args(s: &McpServerSpec) -> Result<Vec<String>, McpError> {
    let McpTransport::Stdio { command, args, env } = &s.transport else {
        return Err(McpError::Transport {
            server: s.name.clone(),
            transport: "http",
        });
    };
    let key = format!("mcp_servers.{}", s.name);
    let mut out = vec![
        "-c".to_owned(),
        format!("{key}.command={}", Value::String(command.clone())),
        "-c".to_owned(),
        format!("{key}.args={}", json!(args)),
    ];
    if !env.is_empty() {
        let table: Vec<String> = env
            .iter()
            .map(|(k, v)| {
                format!(
                    "{} = {}",
                    Value::String(k.clone()),
                    Value::String(v.clone())
                )
            })
            .collect();
        out.push("-c".to_owned());
        out.push(format!("{key}.env={{{}}}", table.join(", ")));
    }
    Ok(out)
}

/// Why an [`InjectedFile`] could not be written.
#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum InjectError {
    /// Reading or writing the file failed.
    #[error("could not write {path}: {source}")]
    Io {
        /// The file.
        path: PathBuf,
        /// The error.
        source: std::io::Error,
    },
    /// A file is already there and is not a JSON object, so merging would
    /// destroy it.
    #[error("{0} exists and is not a JSON object; not overwriting it")]
    NotAnObject(PathBuf),
    /// The path leaves the working directory.
    #[error("{0} is not a plain relative path")]
    Outside(PathBuf),
}

/// Files written for a run, restored on [`restore`](Self::restore) or drop.
#[derive(Debug, Default)]
#[must_use = "dropping it restores the files at once"]
pub struct WrittenFiles {
    /// Each path and the bytes it held before, if any.
    written: Vec<(PathBuf, Option<Vec<u8>>)>,
}

impl WrittenFiles {
    /// Whether nothing was written.
    pub fn is_empty(&self) -> bool {
        self.written.is_empty()
    }

    /// The absolute paths written.
    pub fn paths(&self) -> Vec<&Path> {
        self.written.iter().map(|(p, _)| p.as_path()).collect()
    }

    /// Puts every file back as it was, in reverse order. Errors are
    /// ignored: there is nobody left to report them to.
    pub fn restore(&mut self) {
        while let Some((path, original)) = self.written.pop() {
            let _ = match original {
                Some(bytes) => std::fs::write(&path, bytes),
                None => std::fs::remove_file(&path),
            };
        }
    }
}

impl Drop for WrittenFiles {
    fn drop(&mut self) {
        self.restore();
    }
}

/// Writes `files` under `cwd`, merging into files already there. On an
/// error, the files written so far are restored before returning.
///
/// # Errors
///
/// See [`InjectError`].
pub fn write_files(cwd: &Path, files: &[InjectedFile]) -> Result<WrittenFiles, InjectError> {
    let mut done = WrittenFiles::default();
    for f in files {
        if f.path.is_absolute()
            || f.path
                .components()
                .any(|c| !matches!(c, std::path::Component::Normal(_)))
        {
            return Err(InjectError::Outside(f.path.clone()));
        }
        let path = cwd.join(&f.path);
        let io = |source| InjectError::Io {
            path: path.clone(),
            source,
        };
        let original = match std::fs::read(&path) {
            Ok(bytes) => Some(bytes),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => None,
            Err(e) => return Err(io(e)),
        };
        let merged = match &original {
            None => f.contents.clone(),
            Some(bytes) => {
                let existing: Value = serde_json::from_slice(bytes)
                    .map_err(|_| InjectError::NotAnObject(path.clone()))?;
                merge(existing, &f.contents)
                    .ok_or_else(|| InjectError::NotAnObject(path.clone()))?
            }
        };
        let mut text = serde_json::to_string_pretty(&merged).unwrap_or_default();
        text.push('\n');
        std::fs::write(&path, text).map_err(io)?;
        done.written.push((path, original));
    }
    Ok(done)
}

/// Merges `ours` into `existing` one level deep; `None` when either is not
/// an object.
fn merge(existing: Value, ours: &Value) -> Option<Value> {
    let (Value::Object(mut base), Value::Object(add)) = (existing, ours) else {
        return None;
    };
    for (k, v) in add {
        match (base.get_mut(k), v) {
            (Some(Value::Object(have)), Value::Object(more)) => {
                for (k2, v2) in more {
                    have.insert(k2.clone(), v2.clone());
                }
            }
            _ => {
                base.insert(k.clone(), v.clone());
            }
        }
    }
    Some(Value::Object(base))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn bundle() -> ToolBundle {
        ToolBundle::new()
            .server(
                McpServerSpec::stdio("cosmos", "/bin/relay")
                    .arg("--x")
                    .env("TOKEN", "t\"1"),
            )
            .server(McpServerSpec::http("docs", "http://127.0.0.1:9/mcp").env("A", "b"))
    }

    #[test]
    fn claude_gets_an_mcp_json() {
        let l = lower(&bundle(), McpInjection::ClaudeMcpJson).unwrap();
        assert!(l.env.is_empty() && l.args.is_empty());
        assert_eq!(
            l.files[0].contents,
            json!({"mcpServers": {
                "cosmos": {"type": "stdio", "command": "/bin/relay", "args": ["--x"], "env": {"TOKEN": "t\"1"}},
                "docs": {"type": "http", "url": "http://127.0.0.1:9/mcp", "headers": {"A": "b"}}
            }})
        );
    }

    #[test]
    fn acp_gets_session_fields() {
        let l = lower(&bundle(), McpInjection::AcpMerge).unwrap();
        assert_eq!(
            l.protocol_fields["mcpServers"],
            json!([
                {"name": "cosmos", "command": "/bin/relay", "args": ["--x"],
                 "env": [{"name": "TOKEN", "value": "t\"1"}]},
                {"type": "http", "name": "docs", "url": "http://127.0.0.1:9/mcp",
                 "headers": [{"name": "A", "value": "b"}]}
            ])
        );
    }

    #[test]
    fn opencode_gets_config_content() {
        let l = lower(&bundle(), McpInjection::OpencodeEnvContent).unwrap();
        let v: Value = serde_json::from_str(&l.env[OPENCODE_CONFIG_ENV]).unwrap();
        assert_eq!(
            v["mcp"]["cosmos"],
            json!({"type": "local", "command": ["/bin/relay", "--x"],
                   "environment": {"TOKEN": "t\"1"}, "enabled": true})
        );
        assert_eq!(v["mcp"]["docs"]["type"], "remote");
    }

    #[test]
    fn codex_gets_config_overrides_for_stdio_only() {
        let err = lower(&bundle(), McpInjection::CodexConfigArgs).unwrap_err();
        assert_eq!(
            err,
            McpError::Transport {
                server: "docs".into(),
                transport: "http"
            }
        );
        let only = ToolBundle::new().server(bundle().mcp_servers[0].clone());
        let l = lower(&only, McpInjection::CodexConfigArgs).unwrap();
        assert_eq!(
            l.args,
            [
                "-c",
                "mcp_servers.cosmos.command=\"/bin/relay\"",
                "-c",
                "mcp_servers.cosmos.args=[\"--x\"]",
                "-c",
                "mcp_servers.cosmos.env={\"TOKEN\" = \"t\\\"1\"}",
            ]
        );
    }

    #[test]
    fn empty_bundles_lower_to_nothing_and_unsupported_backends_refuse() {
        assert!(lower(&ToolBundle::new(), McpInjection::None)
            .unwrap()
            .is_empty());
        assert_eq!(
            lower(&bundle(), McpInjection::None),
            Err(McpError::Unsupported)
        );
    }

    #[test]
    fn files_merge_into_existing_ones_and_are_put_back() {
        let dir = tempfile::tempdir().unwrap();
        let l = lower(&bundle(), McpInjection::ClaudeMcpJson).unwrap();
        let path = dir.path().join(CLAUDE_MCP_FILE);

        // A new file is removed afterwards.
        let mut w = write_files(dir.path(), &l.files).unwrap();
        assert!(path.exists());
        w.restore();
        assert!(!path.exists());

        // An existing one is merged, then restored byte for byte.
        let original = "{\"mcpServers\": {\"mine\": {\"command\": \"x\"}}, \"other\": 1}\n";
        std::fs::write(&path, original).unwrap();
        let w = write_files(dir.path(), &l.files).unwrap();
        let during: Value = serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
        assert_eq!(during["mcpServers"]["mine"]["command"], "x");
        assert_eq!(during["mcpServers"]["cosmos"]["command"], "/bin/relay");
        assert_eq!(during["other"], 1);
        drop(w);
        assert_eq!(std::fs::read_to_string(&path).unwrap(), original);

        // Something that is not an object is left alone.
        std::fs::write(&path, "not json").unwrap();
        assert!(matches!(
            write_files(dir.path(), &l.files),
            Err(InjectError::NotAnObject(_))
        ));
        assert_eq!(std::fs::read_to_string(&path).unwrap(), "not json");

        let escape = [InjectedFile {
            path: PathBuf::from("../x.json"),
            contents: json!({}),
        }];
        assert!(matches!(
            write_files(dir.path(), &escape),
            Err(InjectError::Outside(_))
        ));
    }
}
