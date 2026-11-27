//! Mapping each backend's tool names onto ours, as data.
//!
//! Claude Code says `Bash`, Codex `command_execution`, Gemini CLI
//! `run_shell_command`; frontends and policies want one name. A
//! [`ToolNameMap`] maps them onto the `cosmos-llm-coding-tools` names (`bash`,
//! `edit`, `write`, `read`, `grep`, ...), so a new CLI needs a data entry,
//! not code. The raw name is kept on
//! [`ToolOrigin::Backend`](cosmos_llm_tool::ToolOrigin).

use serde::{Deserialize, Serialize};

/// Version of the tool-name file envelope.
pub const TOOL_NAME_MAP_V: u32 = 1;

/// Tool-name rules: the shape of `data/tool_names.json`.
///
/// # Examples
///
/// ```
/// use cosmos_llm_backend::ToolNameMap;
///
/// let map = ToolNameMap::builtin();
/// assert_eq!(map.canonical("Bash"), "bash");
/// assert_eq!(map.canonical("run_shell_command"), "bash");
/// assert_eq!(map.canonical("MultiEdit"), "multi_edit");
/// assert_eq!(map.canonical("mcp__crm__find"), "mcp__crm__find");
/// ```
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct ToolNameMap {
    /// Envelope version, [`TOOL_NAME_MAP_V`].
    pub v: u32,
    /// Checked in order; the first rule naming the tool wins.
    pub rules: Vec<ToolNameRule>,
}

/// One canonical name and the names that map onto it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct ToolNameRule {
    /// Our name.
    pub canonical: String,
    /// Backend names, compared case-insensitively.
    pub names: Vec<String>,
}

impl ToolNameMap {
    /// The source of the built-in map.
    pub const BUILTIN_JSON: &'static str = include_str!("../data/tool_names.json");

    /// The built-in map.
    ///
    /// # Panics
    ///
    /// Never in a released build: the file is checked by this crate's tests.
    pub fn builtin() -> Self {
        serde_json::from_str(Self::BUILTIN_JSON).expect("built-in tool names parse")
    }

    /// A map with no rules: every name is kept.
    pub fn empty() -> Self {
        Self {
            v: TOOL_NAME_MAP_V,
            rules: Vec::new(),
        }
    }

    /// Our name for `name`, or `name` itself when no rule lists it.
    pub fn canonical<'a>(&'a self, name: &'a str) -> &'a str {
        self.rules
            .iter()
            .find(|r| r.names.iter().any(|n| n.eq_ignore_ascii_case(name)))
            .map_or(name, |r| r.canonical.as_str())
    }
}

impl Default for ToolNameMap {
    fn default() -> Self {
        Self::builtin()
    }
}
