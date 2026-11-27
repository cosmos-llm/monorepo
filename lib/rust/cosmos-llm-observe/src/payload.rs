//! Fail-closed policy for tool inputs and outputs.
//!
//! A tool's arguments and results can carry anything: file contents, command
//! output, a third-party MCP server's private data. Lexical redaction catches
//! well-shaped secrets but not the rest, so the default is to drop a payload
//! entirely and keep only a placeholder. Tools whose payloads are worth seeing
//! opt in to `mask` (lexical redaction plus home-path masking) or, rarely,
//! `pass`.
//!
//! Tool names are untrusted too: a custom or MCP tool name can contain a path
//! or an id. Placeholders therefore never echo the name. They carry a
//! [`tool_family`] from a fixed list instead.

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::redactor::{merge_counts, RedactionCounts, Redactor};

/// What happens to one tool's payloads.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum PayloadAction {
    /// Keep the payload unchanged.
    Pass,
    /// Apply lexical redaction and home-path masking
    /// ([`Redactor::mask`]).
    Mask,
    /// Replace the payload with `[REDACTED:tool_<direction>:<family>]`.
    #[default]
    Drop,
}

/// Which side of a tool call a payload is.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum Direction {
    /// The arguments the model sent.
    Input,
    /// What the tool returned.
    Output,
}

impl Direction {
    fn as_str(self) -> &'static str {
        match self {
            Self::Input => "input",
            Self::Output => "output",
        }
    }
}

/// The bounded set of labels [`tool_family`] returns.
pub const TOOL_FAMILIES: &[&str] = &[
    "shell",
    "file_read",
    "file_write",
    "search",
    "web",
    "think",
    "mcp",
    "unknown_tool",
];

/// Maps a tool name onto a label from [`TOOL_FAMILIES`].
///
/// Matching ignores case and surrounding whitespace. Names starting with
/// `mcp__` (or `mcp.`, `mcp:`, `mcp/`) are `mcp`; anything unrecognised is
/// `unknown_tool`. The raw name is never part of the result.
///
/// # Examples
///
/// ```
/// use cosmos_llm_observe::tool_family;
///
/// assert_eq!(tool_family("Bash"), "shell");
/// assert_eq!(tool_family("multi_edit"), "file_write");
/// assert_eq!(tool_family("mcp__acme__fetch_customer"), "mcp");
/// assert_eq!(tool_family("/home/alice/bin/thing"), "unknown_tool");
/// ```
pub fn tool_family(name: &str) -> &'static str {
    let n = name.trim().to_ascii_lowercase();
    if ["mcp__", "mcp.", "mcp:", "mcp/"]
        .iter()
        .any(|p| n.starts_with(p))
    {
        return "mcp";
    }
    match n.as_str() {
        "bash" | "shell" | "sh" | "execute" | "exec" | "terminal" | "run_command"
        | "job_output" | "job_kill" => "shell",
        "read" | "read_file" | "view" | "cat" | "ls" | "list" | "list_dir" => "file_read",
        "write" | "write_file" | "create_file" | "edit" | "edit_file" | "multi_edit"
        | "multiedit" | "str_replace_edit" | "apply_patch" | "notebook_edit" | "notebookedit" => {
            "file_write"
        }
        "grep" | "glob" | "search" | "find" => "search",
        "webfetch" | "web_fetch" | "fetch" | "web_search" | "websearch" => "web",
        "think" | "thinking" => "think",
        _ => "unknown_tool",
    }
}

/// The placeholder for a dropped payload:
/// `[REDACTED:tool_<direction>:<family>]`.
///
/// # Examples
///
/// ```
/// use cosmos_llm_observe::{tool_placeholder, Direction};
///
/// assert_eq!(
///     tool_placeholder("mcp__x__y", Direction::Input),
///     "[REDACTED:tool_input:mcp]",
/// );
/// ```
pub fn tool_placeholder(tool: &str, direction: Direction) -> String {
    format!(
        "[REDACTED:tool_{}:{}]",
        direction.as_str(),
        tool_family(tool)
    )
}

/// Per-tool payload actions. Tools not listed get `default`, which is
/// [`PayloadAction::Drop`] unless changed.
///
/// [`PayloadPolicy::default`] lists nothing, so every payload is dropped.
/// [`PayloadPolicy::builtin`] lets the shell and file tools of
/// `cosmos-llm-coding-tools` through with masking.
///
/// Serde shape:
///
/// ```json
/// {"default": "drop", "tools": {"bash": "mask", "my_tool": "pass"}}
/// ```
///
/// # Examples
///
/// ```
/// use cosmos_llm_observe::{Direction, PayloadPolicy, Redactor};
///
/// let policy = PayloadPolicy::builtin();
/// let r = Redactor::builtin();
///
/// let (shell, _) = policy.redact_text(&r, "bash", Direction::Input, "cat /home/alice/.env");
/// assert_eq!(shell, "cat [REDACTED:local_path]");
///
/// let (mcp, _) = policy.redact_text(&r, "mcp__crm__lookup", Direction::Input, "{\"id\": 42}");
/// assert_eq!(mcp, "[REDACTED:tool_input:mcp]");
/// ```
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct PayloadPolicy {
    /// The action for tools not in `tools`.
    #[serde(default)]
    pub default: PayloadAction,
    /// Actions by tool name. Looked up case-insensitively.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub tools: BTreeMap<String, PayloadAction>,
}

impl PayloadPolicy {
    /// Drops every payload. Same as [`PayloadPolicy::default`].
    pub fn new() -> Self {
        Self::default()
    }

    /// Masks the built-in shell and file tools (`bash`, `job_output`,
    /// `read`, `write`, `edit`, `multi_edit`, `list`, `glob`, `grep`) and
    /// drops everything else.
    pub fn builtin() -> Self {
        [
            "bash",
            "job_output",
            "job_kill",
            "read",
            "write",
            "edit",
            "multi_edit",
            "list",
            "glob",
            "grep",
        ]
        .into_iter()
        .fold(Self::new(), |p, t| p.with_tool(t, PayloadAction::Mask))
    }

    /// Sets the action for one tool (builder pattern).
    #[must_use]
    pub fn with_tool(mut self, tool: impl Into<String>, action: PayloadAction) -> Self {
        self.tools.insert(tool.into(), action);
        self
    }

    /// Sets the action for unlisted tools (builder pattern).
    #[must_use]
    pub fn with_default(mut self, action: PayloadAction) -> Self {
        self.default = action;
        self
    }

    /// Whether `tool` is listed explicitly.
    pub fn lists(&self, tool: &str) -> bool {
        self.lookup(tool).is_some()
    }

    /// The action for `tool`.
    pub fn action(&self, tool: &str) -> PayloadAction {
        self.lookup(tool).unwrap_or(self.default)
    }

    fn lookup(&self, tool: &str) -> Option<PayloadAction> {
        let tool = tool.trim();
        self.tools.get(tool).copied().or_else(|| {
            self.tools
                .iter()
                .find(|(k, _)| k.trim().eq_ignore_ascii_case(tool))
                .map(|(_, a)| *a)
        })
    }

    /// A tool name that is safe to export: the name itself when the policy
    /// lists it, else its [`tool_family`].
    pub fn safe_tool_name(&self, tool: &str) -> String {
        if self.lists(tool) {
            tool.trim().to_owned()
        } else {
            tool_family(tool).to_owned()
        }
    }

    /// Applies the policy to a text payload.
    pub fn redact_text(
        &self,
        redactor: &Redactor,
        tool: &str,
        direction: Direction,
        text: &str,
    ) -> (String, RedactionCounts) {
        match self.action(tool) {
            PayloadAction::Pass => (text.to_owned(), RedactionCounts::new()),
            PayloadAction::Mask => redactor.mask(text),
            PayloadAction::Drop => (tool_placeholder(tool, direction), dropped(direction)),
        }
    }

    /// Applies the policy to a JSON payload.
    ///
    /// `mask` redacts every string in the value (object keys are kept);
    /// `drop` replaces the whole value with the placeholder string.
    pub fn redact_value(
        &self,
        redactor: &Redactor,
        tool: &str,
        direction: Direction,
        value: &Value,
    ) -> (Value, RedactionCounts) {
        match self.action(tool) {
            PayloadAction::Pass => (value.clone(), RedactionCounts::new()),
            PayloadAction::Mask => {
                let mut counts = RedactionCounts::new();
                let v = mask_value(redactor, value, &mut counts);
                (v, counts)
            }
            PayloadAction::Drop => (
                Value::String(tool_placeholder(tool, direction)),
                dropped(direction),
            ),
        }
    }
}

fn dropped(direction: Direction) -> RedactionCounts {
    RedactionCounts::from([(format!("tool_{}", direction.as_str()), 1)])
}

/// Masks every string inside `value`.
pub fn mask_value(redactor: &Redactor, value: &Value, counts: &mut RedactionCounts) -> Value {
    match value {
        Value::String(s) => {
            let (t, c) = redactor.mask(s);
            merge_counts(counts, c);
            Value::String(t)
        }
        Value::Array(items) => Value::Array(
            items
                .iter()
                .map(|v| mask_value(redactor, v, counts))
                .collect(),
        ),
        Value::Object(map) => Value::Object(
            map.iter()
                .map(|(k, v)| (k.clone(), mask_value(redactor, v, counts)))
                .collect(),
        ),
        other => other.clone(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn unknown_mcp_tool_input_is_replaced() {
        let policy = PayloadPolicy::builtin();
        let (v, counts) = policy.redact_value(
            &Redactor::builtin(),
            "mcp__acme__lookup_customer",
            Direction::Input,
            &json!({"customer_id": "c_123", "note": "VIP"}),
        );
        assert_eq!(v, json!("[REDACTED:tool_input:mcp]"));
        assert_eq!(counts["tool_input"], 1);
    }

    #[test]
    fn unknown_names_never_leak() {
        let p = tool_placeholder("/home/alice/secret-tool --token abc", Direction::Output);
        assert_eq!(p, "[REDACTED:tool_output:unknown_tool]");
        for name in ["x", "Bash", "mcp__a__b", "README", ""] {
            assert!(TOOL_FAMILIES.contains(&tool_family(name)));
        }
        let policy = PayloadPolicy::builtin();
        assert_eq!(policy.safe_tool_name("bash"), "bash");
        assert_eq!(policy.safe_tool_name("mcp__corp__hr"), "mcp");
    }

    #[test]
    fn default_policy_drops_everything() {
        let policy = PayloadPolicy::default();
        assert_eq!(policy.action("bash"), PayloadAction::Drop);
        let from_empty: PayloadPolicy = serde_json::from_str("{}").unwrap();
        assert_eq!(from_empty, policy);
    }

    #[test]
    fn mask_and_pass() {
        let r = Redactor::builtin();
        let policy = PayloadPolicy::builtin().with_tool("echo", PayloadAction::Pass);
        let (v, _) = policy.redact_value(
            &r,
            "BASH",
            Direction::Input,
            &json!({"command": "curl -H 'x-api-key: abcdef123456' https://h", "timeout": 5}),
        );
        assert_eq!(
            v,
            json!({"command": "curl -H 'x-api-key: [REDACTED:api_key_header]' https://h", "timeout": 5})
        );
        let (t, c) = policy.redact_text(&r, "echo", Direction::Output, "bob@example.com");
        assert_eq!(t, "bob@example.com");
        assert!(c.is_empty());
    }
}
