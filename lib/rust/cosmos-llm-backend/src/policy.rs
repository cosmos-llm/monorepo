//! Tool policies (`-1031`): "you may search the web and run these two
//! commands, nothing else", lowered into each CLI's own flags or config.
//!
//! A [`ToolPolicy`] is portable data: a list of [`ToolGrant`]s, and
//! everything else denied. A spec's [`ToolPolicySpec`] says how its CLI
//! expresses one, and [`lower`] renders it. A grant the CLI cannot express
//! *exactly* is an error at plan time; a policy is never rounded up to a
//! broader one.
//!
//! Every restriction here is a flag or a config key the CLI is trusted to
//! honor, and a renamed key fails open. [`plan`](crate::plan) therefore
//! refuses a policy until a live canary ([`crate::verify`]) has shown that
//! it holds on the installed executable.
//!
//! | Lowering | How |
//! |---|---|
//! | [`ClaudeFlags`](PolicyLowering::ClaudeFlags) | `--tools` (the built-ins offered), `--allowedTools` (pre-approved, with `Bash(pattern)`), plus the spec's `args` (`--permission-mode dontAsk`) |
//! | [`Args`](PolicyLowering::Args) | each grant's arguments, plus the spec's `args` (Codex: `--search`, `--sandbox read-only`) |
//! | [`OpencodeConfig`](PolicyLowering::OpencodeConfig) | `tools` and `permission` in `OPENCODE_CONFIG_CONTENT` |
//! | [`GeminiPolicyFile`](PolicyLowering::GeminiPolicyFile) | a policy-engine TOML file passed with `--policy` |

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};

use crate::mcp::ToolBundle;

/// A portable kind of tool.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum GrantKind {
    /// Searching the web.
    WebSearch,
    /// Fetching a URL.
    WebFetch,
    /// Reading, listing and searching files.
    Read,
    /// Writing and editing files.
    Edit,
    /// Running shell commands.
    Shell,
}

impl GrantKind {
    /// Every kind, in a fixed order.
    pub const ALL: [GrantKind; 5] = [
        Self::WebSearch,
        Self::WebFetch,
        Self::Read,
        Self::Edit,
        Self::Shell,
    ];

    /// The snake_case name, as in a spec file.
    pub fn name(self) -> &'static str {
        match self {
            Self::WebSearch => "web_search",
            Self::WebFetch => "web_fetch",
            Self::Read => "read",
            Self::Edit => "edit",
            Self::Shell => "shell",
        }
    }

    /// The kind named `name`.
    pub fn from_name(name: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|k| k.name() == name)
    }

    /// The kind of a tool by its canonical name (after the
    /// [`ToolNameMap`](crate::ToolNameMap)), for reading an event stream.
    pub fn of_canonical_tool(name: &str) -> Option<Self> {
        Some(match name {
            "bash" => Self::Shell,
            "edit" | "write" | "multi_edit" => Self::Edit,
            "read" | "grep" | "glob" | "ls" => Self::Read,
            "web_fetch" => Self::WebFetch,
            "web_search" => Self::WebSearch,
            _ => return None,
        })
    }
}

/// One thing a [`ToolPolicy`] allows.
///
/// ```
/// use cosmos_llm_backend::policy::ToolGrant;
///
/// let g: ToolGrant = serde_json::from_str(r#"{"tool": "shell", "pattern": "djb-exa *"}"#).unwrap();
/// assert_eq!(g, ToolGrant::shell("djb-exa *"));
/// ```
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(tag = "tool", rename_all = "snake_case")]
pub enum ToolGrant {
    /// Web search.
    WebSearch,
    /// Fetching URLs.
    WebFetch,
    /// Reading, listing and searching files.
    Read,
    /// Writing and editing files.
    Edit,
    /// Shell commands: any, or only those matching `pattern`, a glob over
    /// the command line where `*` matches anything (`djb-exa *`).
    Shell {
        /// The commands allowed; `None` for any command.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        pattern: Option<String>,
    },
}

impl ToolGrant {
    /// Shell commands matching `pattern`.
    pub fn shell(pattern: impl Into<String>) -> Self {
        Self::Shell {
            pattern: Some(pattern.into()),
        }
    }

    /// Any shell command.
    pub fn any_shell() -> Self {
        Self::Shell { pattern: None }
    }

    /// The grant's kind.
    pub fn kind(&self) -> GrantKind {
        match self {
            Self::WebSearch => GrantKind::WebSearch,
            Self::WebFetch => GrantKind::WebFetch,
            Self::Read => GrantKind::Read,
            Self::Edit => GrantKind::Edit,
            Self::Shell { .. } => GrantKind::Shell,
        }
    }
}

/// What a turn's agent may use: the grants, and nothing else.
///
/// # Examples
///
/// ```
/// use cosmos_llm_backend::policy::{GrantKind, ToolGrant, ToolPolicy};
///
/// let p = ToolPolicy::new()
///     .grant(ToolGrant::WebSearch)
///     .grant(ToolGrant::WebFetch)
///     .grant(ToolGrant::shell("djb-exa *"));
/// assert!(p.allows(GrantKind::WebSearch));
/// assert!(!p.allows(GrantKind::Edit));
/// assert_eq!(p.shell_patterns(), Some(vec!["djb-exa *"]));
/// ```
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct ToolPolicy {
    /// What is allowed.
    #[serde(default)]
    pub allow: Vec<ToolGrant>,
    /// Everything not granted is denied. Must be `true`: it is spelled out
    /// so that a policy file says what it means.
    #[serde(default = "yes")]
    pub deny_rest: bool,
}

fn yes() -> bool {
    true
}

impl Default for ToolPolicy {
    fn default() -> Self {
        Self::new()
    }
}

impl ToolPolicy {
    /// A policy that allows nothing.
    pub fn new() -> Self {
        Self {
            allow: Vec::new(),
            deny_rest: true,
        }
    }

    /// Adds a grant.
    #[must_use]
    pub fn grant(mut self, g: ToolGrant) -> Self {
        self.allow.push(g);
        self
    }

    /// Whether any grant has this kind.
    pub fn allows(&self, kind: GrantKind) -> bool {
        self.allow.iter().any(|g| g.kind() == kind)
    }

    /// The kinds granted, in [`GrantKind::ALL`] order.
    pub fn kinds(&self) -> Vec<GrantKind> {
        GrantKind::ALL
            .into_iter()
            .filter(|k| self.allows(*k))
            .collect()
    }

    /// The shell patterns granted, sorted and without repeats: `None` when
    /// shell is not granted or any command is, `Some` when only matching
    /// commands are.
    pub fn shell_patterns(&self) -> Option<Vec<&str>> {
        let mut out = BTreeSet::new();
        for g in &self.allow {
            if let ToolGrant::Shell { pattern } = g {
                // Any command granted: no pattern list.
                out.insert(pattern.as_deref()?);
            }
        }
        if out.is_empty() {
            None
        } else {
            Some(out.into_iter().collect())
        }
    }

    /// Whether shell is granted for every command.
    pub fn any_shell(&self) -> bool {
        self.allow
            .iter()
            .any(|g| matches!(g, ToolGrant::Shell { pattern: None }))
    }

    /// The same policy with grants sorted and repeats removed, and a
    /// patterned shell grant dropped when any command is granted.
    #[must_use]
    pub fn normalized(&self) -> Self {
        let any_shell = self.any_shell();
        let set: BTreeSet<ToolGrant> = self
            .allow
            .iter()
            .filter(|g| !(any_shell && matches!(g, ToolGrant::Shell { pattern: Some(_) })))
            .cloned()
            .collect();
        Self {
            allow: set.into_iter().collect(),
            deny_rest: self.deny_rest,
        }
    }

    /// A stable digest of the normalized policy: `sha256:<hex>`. Two
    /// policies that allow the same things have the same digest, which
    /// keys [canary results](crate::verify).
    pub fn digest(&self) -> String {
        let canonical = serde_json::to_string(&self.normalized()).unwrap_or_default();
        let hash = Sha256::digest(canonical.as_bytes());
        let hex: String = hash.iter().map(|b| format!("{b:02x}")).collect();
        format!("sha256:{hex}")
    }

    /// Checks what a policy must be anywhere.
    ///
    /// # Errors
    ///
    /// A message for the first problem.
    pub fn check(&self) -> Result<(), String> {
        if !self.deny_rest {
            return Err("deny_rest must be true: only allowlists are supported".to_owned());
        }
        for g in &self.allow {
            if let ToolGrant::Shell { pattern: Some(p) } = g {
                if p.trim().is_empty() {
                    return Err("an empty shell pattern".to_owned());
                }
                if p.contains(['\n', '\r', '\0']) {
                    return Err(format!("shell pattern {p:?} has a control character"));
                }
            }
        }
        Ok(())
    }
}

/// How a CLI's spec expresses a [`ToolPolicy`]: the `tool_policy` block of
/// a [`BackendSpec`](crate::BackendSpec).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct ToolPolicySpec {
    /// The rendering.
    pub lowering: PolicyLowering,
    /// For each [`GrantKind`] name the CLI can express, its native tool
    /// names ([`ClaudeFlags`](PolicyLowering::ClaudeFlags),
    /// [`OpencodeConfig`](PolicyLowering::OpencodeConfig),
    /// [`GeminiPolicyFile`](PolicyLowering::GeminiPolicyFile)) or its
    /// arguments ([`Args`](PolicyLowering::Args)). A kind missing here is
    /// refused.
    #[serde(default)]
    pub grants: BTreeMap<String, Vec<String>>,
    /// Which shell patterns the CLI can express.
    #[serde(default, skip_serializing_if = "ShellPatterns::is_none")]
    pub shell_patterns: ShellPatterns,
    /// Kinds the CLI keeps even when restricted (Codex always runs
    /// read-only shell commands). A policy must grant them, or it is
    /// refused: the CLI would allow more than it says.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub always: Vec<GrantKind>,
    /// Added whenever a policy is applied (`--permission-mode dontAsk`,
    /// `--sandbox read-only`).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub args: Vec<String>,
    /// [`OpencodeConfig`](PolicyLowering::OpencodeConfig): every built-in
    /// tool, so that those not granted are switched off by name.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub native_tools: Vec<String>,
}

impl ToolPolicySpec {
    /// Checks the block for mistakes; used by
    /// [`BackendSpec::validate`](crate::BackendSpec::validate).
    pub fn problems(&self) -> Vec<String> {
        let mut out = Vec::new();
        for key in self.grants.keys() {
            if GrantKind::from_name(key).is_none() {
                out.push(format!("tool_policy.grants: unknown kind {key:?}"));
            }
        }
        for kind in &self.always {
            if self.grants.contains_key(kind.name()) {
                out.push(format!(
                    "tool_policy: {} is in both always and grants",
                    kind.name()
                ));
            }
        }
        if self.lowering == PolicyLowering::OpencodeConfig {
            for (kind, names) in &self.grants {
                for n in names {
                    if !self.native_tools.contains(n) {
                        out.push(format!(
                            "tool_policy.grants.{kind}: {n:?} is not in native_tools"
                        ));
                    }
                }
            }
            if self.native_tools.is_empty() {
                out.push("tool_policy: opencode_config needs native_tools".to_owned());
            }
        }
        out
    }

    /// Whether the lowering puts anything on the command line, so that the
    /// spec needs a rule using `{policy_arg}`.
    pub fn uses_args(&self) -> bool {
        self.lowering != PolicyLowering::OpencodeConfig || !self.args.is_empty()
    }
}

/// How a [`ToolPolicySpec`] renders.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum PolicyLowering {
    /// Claude Code: `--tools` and `--allowedTools`.
    ClaudeFlags,
    /// Each grant's arguments, as listed.
    Args,
    /// OpenCode: `tools` and `permission` in `OPENCODE_CONFIG_CONTENT`.
    OpencodeConfig,
    /// Gemini CLI: a policy-engine TOML file, passed with `--policy`.
    GeminiPolicyFile,
}

/// Which shell patterns a CLI can express.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum ShellPatterns {
    /// None: a patterned shell grant is refused.
    #[default]
    None,
    /// Only `<prefix> *`, with no other wildcard.
    Prefix,
    /// Any glob.
    Glob,
}

impl ShellPatterns {
    fn is_none(&self) -> bool {
        *self == Self::None
    }
}

/// Why a policy cannot be lowered for a backend.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[non_exhaustive]
pub enum PolicyError {
    /// The spec has no `tool_policy` block.
    #[error("it cannot restrict its tools (no tool_policy in its spec)")]
    Unsupported,
    /// The policy itself is malformed.
    #[error("bad tool policy: {0}")]
    Invalid(String),
    /// A grant the CLI cannot express exactly.
    #[error("it cannot grant {grant} exactly: {reason}")]
    Grant {
        /// The grant, as JSON.
        grant: String,
        /// Why.
        reason: String,
    },
    /// The CLI keeps a kind the policy does not grant.
    #[error("it always allows {0} when restricted; grant it explicitly to use this policy")]
    Always(&'static str),
}

/// What a policy becomes for one backend: the output of [`lower`].
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct PolicyLowered {
    /// Arguments, substituted for `{policy_arg}` one per repeat.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub args: Vec<String>,
    /// JSON objects to merge into environment variables
    /// (`OPENCODE_CONFIG_CONTENT`), ours winning on a clash.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub env_json: BTreeMap<String, Value>,
    /// Files to write before spawning and remove afterwards.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub files: Vec<crate::PromptFile>,
}

/// Lowers `policy` for a backend whose spec says `spec`. Pure.
///
/// `bundle` is the turn's MCP servers: they were handed over on purpose,
/// so where the CLI would otherwise deny them ([`ClaudeFlags`],
/// [`GeminiPolicyFile`]) they are allowed by server name. `scratch` names
/// the policy file for lowerings that need one.
///
/// [`ClaudeFlags`]: PolicyLowering::ClaudeFlags
/// [`GeminiPolicyFile`]: PolicyLowering::GeminiPolicyFile
///
/// # Errors
///
/// [`PolicyError`] for a grant the CLI cannot express exactly.
///
/// # Examples
///
/// ```
/// use cosmos_llm_backend::policy::{lower, ToolGrant, ToolPolicy};
/// use cosmos_llm_backend::Registry;
///
/// let reg = Registry::builtin();
/// let spec = reg.get("claude").unwrap().tool_policy.as_ref().unwrap();
/// let policy = ToolPolicy::new().grant(ToolGrant::WebSearch).grant(ToolGrant::shell("djb-exa *"));
/// let l = lower(&policy, spec, &Default::default(), std::path::Path::new("/tmp/p.toml")).unwrap();
/// assert_eq!(l.args, [
///     "--tools", "WebSearch,Bash",
///     "--allowedTools", "WebSearch,Bash(djb-exa *)",
///     "--permission-mode", "dontAsk",
/// ]);
/// ```
pub fn lower(
    policy: &ToolPolicy,
    spec: &ToolPolicySpec,
    bundle: &ToolBundle,
    scratch: &Path,
) -> Result<PolicyLowered, PolicyError> {
    policy.check().map_err(PolicyError::Invalid)?;
    let policy = policy.normalized();
    for kind in &spec.always {
        if !policy.allows(*kind) {
            return Err(PolicyError::Always(kind.name()));
        }
    }
    // Every grant must be expressible before anything is rendered.
    for g in &policy.allow {
        let kind = g.kind();
        if spec.always.contains(&kind) {
            if let ToolGrant::Shell { pattern: Some(_) } = g {
                return Err(grant_error(g, "its shell cannot be limited to patterns"));
            }
            continue;
        }
        if !spec.grants.contains_key(kind.name()) {
            return Err(grant_error(
                g,
                "the CLI has no such tool, or cannot switch it on alone",
            ));
        }
        if let ToolGrant::Shell { pattern: Some(p) } = g {
            check_pattern(g, p, spec)?;
        }
    }
    let natives = |kind: GrantKind| -> &[String] {
        spec.grants.get(kind.name()).map_or(&[][..], Vec::as_slice)
    };
    let mut out = PolicyLowered::default();
    match spec.lowering {
        PolicyLowering::Args => {
            for kind in policy.kinds() {
                out.args.extend(natives(kind).iter().cloned());
            }
        }
        PolicyLowering::ClaudeFlags => {
            let mut offered = Vec::new();
            let mut allowed = Vec::new();
            for kind in policy.kinds() {
                for name in natives(kind) {
                    push_unique(&mut offered, name.clone());
                    match (kind, policy.shell_patterns()) {
                        (GrantKind::Shell, Some(patterns)) => {
                            for p in patterns {
                                push_unique(&mut allowed, format!("{name}({p})"));
                            }
                        }
                        _ => push_unique(&mut allowed, name.clone()),
                    }
                }
            }
            for server in &bundle.mcp_servers {
                push_unique(&mut allowed, format!("mcp__{}", server.name));
            }
            out.args.push("--tools".to_owned());
            out.args.push(offered.join(","));
            if !allowed.is_empty() {
                out.args.push("--allowedTools".to_owned());
                out.args.push(allowed.join(","));
            }
        }
        PolicyLowering::OpencodeConfig => {
            out.env_json.insert(
                crate::mcp::OPENCODE_CONFIG_ENV.to_owned(),
                opencode_config(&policy, spec),
            );
        }
        PolicyLowering::GeminiPolicyFile => {
            out.files.push(crate::PromptFile {
                path: scratch.to_path_buf(),
                contents: gemini_policy(&policy, spec, bundle),
            });
            out.args.push("--policy".to_owned());
            out.args.push(scratch.to_string_lossy().into_owned());
        }
    }
    out.args.extend(spec.args.iter().cloned());
    Ok(out)
}

fn push_unique(v: &mut Vec<String>, s: String) {
    if !v.contains(&s) {
        v.push(s);
    }
}

fn grant_error(g: &ToolGrant, reason: &str) -> PolicyError {
    PolicyError::Grant {
        grant: serde_json::to_string(g).unwrap_or_default(),
        reason: reason.to_owned(),
    }
}

fn check_pattern(g: &ToolGrant, p: &str, spec: &ToolPolicySpec) -> Result<(), PolicyError> {
    match spec.shell_patterns {
        ShellPatterns::None => Err(grant_error(g, "it cannot limit shell to patterns")),
        ShellPatterns::Prefix => match p.strip_suffix(" *") {
            Some(prefix) if !prefix.contains('*') && !prefix.trim().is_empty() => Ok(()),
            _ => Err(grant_error(
                g,
                "it only matches command prefixes; write the pattern as `<prefix> *`",
            )),
        },
        ShellPatterns::Glob => {
            if spec.lowering == PolicyLowering::ClaudeFlags && p.contains([',', '(', ')']) {
                return Err(grant_error(
                    g,
                    "a pattern for --allowedTools cannot hold `,`, `(` or `)`",
                ));
            }
            Ok(())
        }
    }
}

/// `{"tools": {...}, "permission": {...}}` for `OPENCODE_CONFIG_CONTENT`.
///
/// Every built-in tool is named: on when granted, off otherwise. The
/// `permission` block covers the three tools OpenCode gates
/// (`edit`, `bash`, `webfetch`) with `allow` or `deny`, never `ask`, so a
/// headless run cannot stop on a prompt.
fn opencode_config(policy: &ToolPolicy, spec: &ToolPolicySpec) -> Value {
    let mut on = BTreeSet::new();
    for kind in policy.kinds() {
        if let Some(names) = spec.grants.get(kind.name()) {
            on.extend(names.iter().map(String::as_str));
        }
    }
    let mut tools = Map::new();
    for n in &spec.native_tools {
        tools.insert(n.clone(), Value::Bool(on.contains(n.as_str())));
    }
    let verdict = |kind: GrantKind| if policy.allows(kind) { "allow" } else { "deny" };
    let bash = match policy.shell_patterns() {
        Some(patterns) => {
            let mut m = Map::new();
            m.insert("*".to_owned(), json!("deny"));
            for p in patterns {
                m.insert(p.to_owned(), json!("allow"));
            }
            Value::Object(m)
        }
        None => json!(verdict(GrantKind::Shell)),
    };
    json!({
        "tools": tools,
        "permission": {
            "edit": verdict(GrantKind::Edit),
            "bash": bash,
            "webfetch": verdict(GrantKind::WebFetch),
        }
    })
}

/// Rule priorities in the Gemini policy file. Both sit at the top of the
/// user tier (0–999), so a user's own rules rarely outrank them.
const GEMINI_DENY_PRIORITY: u32 = 998;
const GEMINI_ALLOW_PRIORITY: u32 = 999;

/// A JSON string literal is a valid TOML basic string.
fn toml_str(s: &str) -> String {
    Value::String(s.to_owned()).to_string()
}

fn toml_list(items: &[&str]) -> String {
    let parts: Vec<String> = items.iter().map(|s| toml_str(s)).collect();
    format!("[{}]", parts.join(", "))
}

/// The Gemini CLI policy file: deny every tool, then allow the grants.
fn gemini_policy(policy: &ToolPolicy, spec: &ToolPolicySpec, bundle: &ToolBundle) -> String {
    let mut out = String::from("# Written by cosmos-llm-backend for one turn.\n");
    let rule = |out: &mut String, lines: &[String]| {
        out.push_str("\n[[rule]]\n");
        for l in lines {
            out.push_str(l);
            out.push('\n');
        }
    };
    rule(
        &mut out,
        &[
            "toolName = \"*\"".to_owned(),
            "decision = \"deny\"".to_owned(),
            format!("priority = {GEMINI_DENY_PRIORITY}"),
        ],
    );
    let mut plain: Vec<&str> = Vec::new();
    for kind in policy.kinds() {
        let names = spec.grants.get(kind.name()).map_or(&[][..], Vec::as_slice);
        if kind == GrantKind::Shell {
            if let Some(patterns) = policy.shell_patterns() {
                let prefixes: Vec<&str> = patterns
                    .iter()
                    .filter_map(|p| p.strip_suffix(" *"))
                    .collect();
                for n in names {
                    rule(
                        &mut out,
                        &[
                            format!("toolName = {}", toml_str(n)),
                            format!("commandPrefix = {}", toml_list(&prefixes)),
                            "decision = \"allow\"".to_owned(),
                            format!("priority = {GEMINI_ALLOW_PRIORITY}"),
                        ],
                    );
                }
                continue;
            }
        }
        plain.extend(names.iter().map(String::as_str));
    }
    if !plain.is_empty() {
        rule(
            &mut out,
            &[
                format!("toolName = {}", toml_list(&plain)),
                "decision = \"allow\"".to_owned(),
                format!("priority = {GEMINI_ALLOW_PRIORITY}"),
            ],
        );
    }
    for server in &bundle.mcp_servers {
        rule(
            &mut out,
            &[
                format!("mcpName = {}", toml_str(&server.name)),
                "toolName = \"*\"".to_owned(),
                "decision = \"allow\"".to_owned(),
                format!("priority = {GEMINI_ALLOW_PRIORITY}"),
            ],
        );
    }
    out
}

/// Merges `extra` into the JSON object held in `env[key]` (or an empty
/// one): objects merge key by key, recursively, and `extra` wins on any
/// other clash.
pub(crate) fn merge_env_json(env: &mut BTreeMap<String, String>, key: &str, extra: &Value) {
    let mut base: Value = env
        .get(key)
        .and_then(|s| serde_json::from_str(s).ok())
        .unwrap_or_else(|| json!({}));
    merge(&mut base, extra);
    env.insert(key.to_owned(), base.to_string());
}

fn merge(base: &mut Value, extra: &Value) {
    match (base, extra) {
        (Value::Object(b), Value::Object(e)) => {
            for (k, v) in e {
                match b.get_mut(k) {
                    Some(slot) => merge(slot, v),
                    None => {
                        b.insert(k.clone(), v.clone());
                    }
                }
            }
        }
        (b, e) => *b = e.clone(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::mcp::McpServerSpec;
    use crate::Registry;

    fn spec(id: &str) -> ToolPolicySpec {
        Registry::builtin()
            .get(id)
            .unwrap()
            .tool_policy
            .clone()
            .unwrap()
    }

    fn research() -> ToolPolicy {
        ToolPolicy::new()
            .grant(ToolGrant::WebFetch)
            .grant(ToolGrant::WebSearch)
            .grant(ToolGrant::shell("djb-exa *"))
            .grant(ToolGrant::shell("djb-outscraper *"))
    }

    const SCRATCH: &str = "/tmp/cosmos-policy.toml";

    fn lowered(id: &str, p: &ToolPolicy) -> Result<PolicyLowered, PolicyError> {
        lower(p, &spec(id), &ToolBundle::default(), Path::new(SCRATCH))
    }

    #[test]
    fn digest_ignores_order_and_repeats() {
        let a = research();
        let mut b = research();
        b.allow.reverse();
        b.allow.push(ToolGrant::WebSearch);
        assert_eq!(a.digest(), b.digest());
        assert_ne!(a.digest(), ToolPolicy::new().digest());
        // Any shell swallows the patterned grants.
        let wide = research().grant(ToolGrant::any_shell());
        assert_eq!(wide.normalized().shell_patterns(), None);
        assert!(wide.normalized().any_shell());
    }

    #[test]
    fn claude_offers_and_preapproves_the_grants() {
        let l = lowered("claude", &research()).unwrap();
        assert_eq!(
            l.args,
            [
                "--tools",
                "WebSearch,WebFetch,Bash",
                "--allowedTools",
                "WebSearch,WebFetch,Bash(djb-exa *),Bash(djb-outscraper *)",
                "--permission-mode",
                "dontAsk"
            ]
        );
        let none = lowered("claude", &ToolPolicy::new()).unwrap();
        assert_eq!(none.args, ["--tools", "", "--permission-mode", "dontAsk"]);
        // Servers handed over on purpose are pre-approved.
        let bundle = ToolBundle::new().server(McpServerSpec::stdio("crm", "/bin/crm"));
        let l = lower(
            &ToolPolicy::new(),
            &spec("claude"),
            &bundle,
            Path::new(SCRATCH),
        )
        .unwrap();
        assert_eq!(l.args[2..4], ["--allowedTools", "mcp__crm"]);
        let bad = ToolPolicy::new().grant(ToolGrant::shell("a, b"));
        assert!(matches!(
            lowered("claude", &bad),
            Err(PolicyError::Grant { .. })
        ));
    }

    #[test]
    fn codex_refuses_patterns_and_needs_read() {
        let err = lowered("codex", &research()).unwrap_err();
        assert!(matches!(err, PolicyError::Always("read")), "{err}");
        let err = lowered("codex", &research().grant(ToolGrant::Read)).unwrap_err();
        match err {
            PolicyError::Grant { grant, .. } => assert!(grant.contains("web_fetch"), "{grant}"),
            other => panic!("{other}"),
        }
        let ok = lowered(
            "codex",
            &ToolPolicy::new()
                .grant(ToolGrant::Read)
                .grant(ToolGrant::WebSearch),
        )
        .unwrap();
        assert_eq!(
            ok.args,
            [
                "--search",
                "--sandbox",
                "read-only",
                "-c",
                "approval_policy=\"never\""
            ]
        );
        let err = lowered(
            "codex",
            &ToolPolicy::new()
                .grant(ToolGrant::Read)
                .grant(ToolGrant::shell("git *")),
        )
        .unwrap_err();
        match err {
            PolicyError::Grant { grant, .. } => assert!(grant.contains("git *")),
            other => panic!("{other}"),
        }
    }

    #[test]
    fn opencode_names_every_tool_and_never_asks() {
        let p = ToolPolicy::new()
            .grant(ToolGrant::WebFetch)
            .grant(ToolGrant::shell("djb-exa *"));
        let l = lowered("opencode", &p).unwrap();
        assert!(l.args.is_empty());
        let cfg = &l.env_json[crate::mcp::OPENCODE_CONFIG_ENV];
        assert_eq!(cfg["tools"]["webfetch"], true);
        assert_eq!(cfg["tools"]["bash"], true);
        assert_eq!(cfg["tools"]["write"], false);
        assert_eq!(cfg["tools"]["task"], false);
        assert_eq!(
            cfg["permission"],
            json!({"edit": "deny", "webfetch": "allow", "bash": {"*": "deny", "djb-exa *": "allow"}})
        );
        // OpenCode 1.2.16 has no web-search tool.
        assert!(matches!(
            lowered("opencode", &research()),
            Err(PolicyError::Grant { .. })
        ));
    }

    #[test]
    fn gemini_writes_a_policy_file() {
        let p = ToolPolicy::new()
            .grant(ToolGrant::WebSearch)
            .grant(ToolGrant::shell("djb-exa *"));
        let bundle = ToolBundle::new().server(McpServerSpec::stdio("crm", "/bin/crm"));
        let l = lower(&p, &spec("gemini"), &bundle, Path::new(SCRATCH)).unwrap();
        assert_eq!(l.args, ["--policy", SCRATCH]);
        let toml = &l.files[0].contents;
        assert!(toml.contains("toolName = \"*\"\ndecision = \"deny\"\npriority = 998"));
        assert!(toml.contains(
            "toolName = \"run_shell_command\"\ncommandPrefix = [\"djb-exa\"]\ndecision = \"allow\""
        ));
        assert!(toml.contains("toolName = [\"google_web_search\"]"));
        assert!(toml.contains("mcpName = \"crm\"\ntoolName = \"*\"\ndecision = \"allow\""));
        // Only prefixes.
        let glob = ToolPolicy::new().grant(ToolGrant::shell("git * --dry-run"));
        assert!(lowered("gemini", &glob).is_err());
    }

    #[test]
    fn env_json_merges_with_what_is_there() {
        let mut env = BTreeMap::new();
        env.insert(
            "K".to_owned(),
            r#"{"mcp": {"a": 1}, "tools": {"x": true}}"#.to_owned(),
        );
        merge_env_json(
            &mut env,
            "K",
            &json!({"tools": {"y": false}, "permission": {"edit": "deny"}}),
        );
        let v: Value = serde_json::from_str(&env["K"]).unwrap();
        assert_eq!(
            v,
            json!({"mcp": {"a": 1}, "tools": {"x": true, "y": false}, "permission": {"edit": "deny"}})
        );
    }

    #[test]
    fn only_allowlists() {
        let mut p = ToolPolicy::new();
        p.deny_rest = false;
        assert!(matches!(
            lowered("claude", &p),
            Err(PolicyError::Invalid(_))
        ));
    }
}
