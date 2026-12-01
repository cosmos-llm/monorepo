//! The backend-spec IR: one coding-agent CLI described as data.
//!
//! A [`BackendSpec`] has no behaviour of its own. One engine (detection in
//! [`crate::detect`], argument building in [`crate::launch`]) reads every
//! spec the same way, so adding a CLI means adding data, not code. The
//! built-in specs live in `data/backends.json` (with a TrongoScript twin),
//! and users load more with [`crate::Registry::load_json`] or `load_trongo`.
//!
//! # Argument templates
//!
//! [`BackendSpec::args`] is a list of [`ArgRule`]s, rendered in order. A rule
//! is emitted when all of its [`Condition`]s hold and every placeholder it
//! names has a value:
//!
//! | Placeholder | Value |
//! |---|---|
//! | `{model}` | [`Turn::model`](crate::Turn::model), unless absent or `"default"` |
//! | `{prompt}` | the prompt, only when it is delivered as an argument |
//! | `{prompt_file}` | the prompt file's path, only when delivered by file |
//! | `{resume_id}` | the stored session to continue |
//! | `{session_id}` | a new session id the caller chose |
//! | `{cwd}` | the working directory |
//! | `{dir}` | each extra directory; the rule repeats once per directory |
//! | `{image}` | each image path; the rule repeats once per image |
//! | `{mcp_arg}` | each argument the MCP lowering produced ([`McpInjection::CodexConfigArgs`]); the rule repeats once per argument |
//! | `{policy_arg}` | each argument the tool-policy lowering produced ([`crate::policy`]); the rule repeats once per argument |
//! | `{system_prompt}` | [`Turn::system_prompt`](crate::Turn::system_prompt); without a rule for it, the system prompt goes at the top of the prompt |
//! | `{effort}` | [`Turn::effort`](crate::Turn::effort); without a rule for it, the effort is not sent |
//!
//! Substitution is a single pass, so a prompt that contains `{model}` is
//! passed through untouched.

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};

use crate::policy::ToolPolicySpec;
use crate::steer::Steering;

/// Version of the backend-file envelope ([`BackendSet`]) this crate reads.
pub const BACKEND_SET_V: u32 = 1;

/// The placeholders an [`ArgRule`] may use.
pub const PLACEHOLDERS: &[&str] = &[
    "model",
    "prompt",
    "prompt_file",
    "resume_id",
    "session_id",
    "cwd",
    "dir",
    "image",
    "mcp_arg",
    "policy_arg",
    "system_prompt",
    "effort",
];

/// The placeholders that repeat the rule once per value.
pub const REPEATING: &[&str] = &["dir", "image", "mcp_arg", "policy_arg"];

/// A file of backend specs: the top-level shape of `data/backends.json` and
/// of user config.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct BackendSet {
    /// Envelope version, [`BACKEND_SET_V`].
    pub v: u32,
    /// The specs, in preference order.
    pub backends: Vec<BackendSpec>,
}

impl BackendSet {
    /// A set at the current envelope version.
    pub fn new(backends: Vec<BackendSpec>) -> Self {
        Self {
            v: BACKEND_SET_V,
            backends,
        }
    }
}

/// One coding-agent CLI.
///
/// # Examples
///
/// ```
/// use cosmos_llm_backend::{BackendSpec, StreamFormat};
///
/// let spec: BackendSpec = serde_json::from_value(serde_json::json!({
///     "id": "echo",
///     "bins": ["echo-agent"],
///     "args": [{"args": ["--json"]}, {"args": ["{prompt}"]}],
///     "prompt_delivery": {"methods": ["arg"]},
///     "stream_format": "plain"
/// })).unwrap();
/// assert_eq!(spec.stream_format, StreamFormat::Plain);
/// assert!(spec.validate().is_ok());
/// ```
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct BackendSpec {
    /// Unique id (`claude`, `codex`, ...). The registry refuses duplicates.
    pub id: String,
    /// Display name. Defaults to the id.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub name: String,
    /// Executables to look for, in order: the main one, then drop-in forks.
    /// A name with a path separator is used as a path; anything else is
    /// searched on `PATH`.
    pub bins: Vec<String>,
    /// Arguments that print the version. Detection requires this probe to
    /// succeed before it reports a backend as available.
    #[serde(default = "default_version_args")]
    pub version_args: Vec<String>,
    /// A cheap, side-effect-free command that says whether the CLI is logged
    /// in. Without one, auth is reported as unknown rather than guessed.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub auth_probe: Option<AuthProbe>,
    /// Where the model list comes from.
    #[serde(default, skip_serializing_if = "ModelSource::is_empty")]
    pub models: ModelSource,
    /// Arguments that print the help text the [`ProbeMethod::Help`] probes
    /// scan.
    #[serde(default = "default_help_args")]
    pub help_args: Vec<String>,
    /// Prepended to each [`ProbeMethod::RejectCheck`] probe, for flags that
    /// only exist under a subcommand (`-p` for Claude Code).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub probe_args_prefix: Vec<String>,
    /// Optional flags to detect before using them.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub capabilities_probe: Vec<CapabilityProbe>,
    /// The argument template. See the [module docs](self).
    pub args: Vec<ArgRule>,
    /// How the prompt reaches the CLI.
    #[serde(default)]
    pub prompt_delivery: PromptDelivery,
    /// What the CLI prints on stdout, which picks the normalizer.
    pub stream_format: StreamFormat,
    /// Whether the CLI can be run without its "don't ask" flags, and whether
    /// it can route approvals back to us. See [`crate::Posture`].
    #[serde(default)]
    pub approvals: ApprovalRouting,
    /// How external MCP servers are handed to the CLI.
    #[serde(default, skip_serializing_if = "McpInjection::is_none")]
    pub mcp_injection: McpInjection,
    /// How the CLI expresses a [`ToolPolicy`](crate::policy::ToolPolicy)
    /// (`-1031`). Without one, a policy is refused.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tool_policy: Option<ToolPolicySpec>,
    /// How the CLI continues an earlier session.
    #[serde(default, skip_serializing_if = "ResumeSpec::is_none")]
    pub resume: ResumeSpec,
    /// How the CLI takes more input while a turn runs (`-1131`).
    #[serde(default, skip_serializing_if = "Steering::is_none")]
    pub steering: Steering,
    /// Extra environment variables for every spawn.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub env: BTreeMap<String, String>,
}

fn default_version_args() -> Vec<String> {
    vec!["--version".into()]
}

fn default_help_args() -> Vec<String> {
    vec!["--help".into()]
}

impl BackendSpec {
    /// The display name, falling back to the id.
    pub fn display_name(&self) -> &str {
        if self.name.is_empty() {
            &self.id
        } else {
            &self.name
        }
    }

    /// The arguments added only under [`crate::Posture::Unattended`]: the
    /// CLI's "don't ask" flags. Empty when the spec has none.
    pub fn headless_args(&self) -> Vec<&str> {
        self.args
            .iter()
            .filter(|r| r.when.contains(&Condition::Unattended))
            .flat_map(|r| r.args.iter().map(String::as_str))
            .collect()
    }

    /// Checks the spec for mistakes the engine would otherwise only find at
    /// launch time.
    ///
    /// # Errors
    ///
    /// Every problem found, one message each.
    pub fn validate(&self) -> Result<(), Vec<String>> {
        let mut errors = Vec::new();
        if self.id.trim().is_empty() {
            errors.push("id is empty".to_owned());
        }
        if self.bins.iter().all(|b| b.trim().is_empty()) {
            errors.push("bins names no executable".to_owned());
        }
        let mut used = Vec::new();
        for (i, rule) in self.args.iter().enumerate() {
            let names = rule.placeholders();
            for name in &names {
                if !PLACEHOLDERS.contains(&name.as_str()) {
                    errors.push(format!("args[{i}]: unknown placeholder {{{name}}}"));
                }
            }
            let repeating: Vec<&str> = REPEATING
                .iter()
                .copied()
                .filter(|r| names.iter().any(|n| n == r))
                .collect();
            if repeating.len() > 1 {
                errors.push(format!(
                    "args[{i}]: more than one repeating placeholder ({})",
                    repeating.join(", ")
                ));
            }
            for c in &rule.when {
                if let Condition::Capability { name } | Condition::NotCapability { name } = c {
                    if !self
                        .capabilities_probe
                        .iter()
                        .any(|p| &p.capability == name)
                    {
                        errors.push(format!("args[{i}]: capability {name:?} is never probed"));
                    }
                }
            }
            used.extend(names);
        }
        if self.mcp_injection == McpInjection::CodexConfigArgs
            && !used.iter().any(|u| u == "mcp_arg")
        {
            errors.push("mcp_injection codex_config_args but no rule uses {mcp_arg}".to_owned());
        }
        if let Some(policy) = &self.tool_policy {
            errors.extend(policy.problems());
            if policy.uses_args() && !used.iter().any(|u| u == "policy_arg") {
                errors
                    .push("tool_policy renders arguments but no rule uses {policy_arg}".to_owned());
            }
        } else if used.iter().any(|u| u == "policy_arg") {
            errors.push("a rule uses {policy_arg} but there is no tool_policy".to_owned());
        }
        if self.prompt_delivery.methods.is_empty() {
            errors.push("prompt_delivery.methods is empty".to_owned());
        }
        for (method, placeholder) in [
            (PromptMethod::Arg, "prompt"),
            (PromptMethod::File, "prompt_file"),
        ] {
            if self.prompt_delivery.methods.contains(&method)
                && !used.iter().any(|u| u == placeholder)
            {
                errors.push(format!(
                    "prompt_delivery allows {method:?} but no rule uses {{{placeholder}}}"
                ));
            }
        }
        let protocol = self
            .prompt_delivery
            .methods
            .contains(&PromptMethod::Protocol);
        let format = self.stream_format;
        if format.is_protocol() && self.prompt_delivery.methods != [PromptMethod::Protocol] {
            errors.push(format!(
                "stream_format {} needs prompt_delivery.methods [protocol]",
                format.name()
            ));
        } else if protocol && !format.is_protocol() {
            errors.push(format!(
                "prompt_delivery allows Protocol but stream_format {:?} has no protocol",
                self.stream_format
            ));
        }
        let rpc_steering = matches!(format, StreamFormat::AcpJsonRpc | StreamFormat::PiRpc);
        match &self.steering {
            Steering::StdinJsonl
                if format.is_protocol()
                    || !self.prompt_delivery.methods.contains(&PromptMethod::Stdin) =>
            {
                errors.push(
                    "steering stdin_jsonl needs prompt_delivery.methods to allow stdin".to_owned(),
                );
            }
            Steering::Rpc { .. } if !rpc_steering => {
                errors.push("steering rpc needs stream_format acp_json_rpc or pi_rpc".to_owned());
            }
            Steering::Rpc { method } if method.trim().is_empty() => {
                errors.push("steering rpc has no method".to_owned());
            }
            _ => {}
        }
        if self.steering.is_none()
            && self
                .args
                .iter()
                .any(|r| r.when.contains(&Condition::Steering))
        {
            errors.push("a rule uses the steering condition but steering is none".to_owned());
        }
        if errors.is_empty() {
            Ok(())
        } else {
            Err(errors)
        }
    }
}

/// One step of the argument template.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct ArgRule {
    /// The arguments, with placeholders.
    pub args: Vec<String>,
    /// All must hold for the rule to be emitted.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub when: Vec<Condition>,
}

impl ArgRule {
    /// A rule with no conditions.
    pub fn new<I, S>(args: I) -> Self
    where
        I: IntoIterator<Item = S>,
        S: Into<String>,
    {
        Self {
            args: args.into_iter().map(Into::into).collect(),
            when: Vec::new(),
        }
    }

    /// Adds a condition.
    #[must_use]
    pub fn when(mut self, condition: Condition) -> Self {
        self.when.push(condition);
        self
    }

    /// The placeholder names the rule uses, in order, with repeats.
    pub fn placeholders(&self) -> Vec<String> {
        let mut out = Vec::new();
        for arg in &self.args {
            let mut rest = arg.as_str();
            while let Some(start) = rest.find('{') {
                let after = &rest[start + 1..];
                match after.find('}') {
                    Some(end) => {
                        out.push(after[..end].to_owned());
                        rest = &after[end + 1..];
                    }
                    None => break,
                }
            }
        }
        out
    }
}

/// When an [`ArgRule`] applies.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Condition {
    /// The named capability was detected.
    Capability {
        /// A [`CapabilityProbe::capability`].
        name: String,
    },
    /// The named capability was not detected.
    NotCapability {
        /// A [`CapabilityProbe::capability`].
        name: String,
    },
    /// The caller asked for [`crate::Posture::Unattended`]. Rules with this
    /// condition hold the CLI's "don't ask" flags.
    Unattended,
    /// The caller asked for [`crate::Posture::Supervised`].
    Supervised,
    /// The turn continues a stored session.
    Resuming,
    /// The turn starts a new session.
    Fresh,
    /// The turn keeps an input channel open for steering (`-1131`): the
    /// caller passed a [`SteerHandle`](crate::SteerHandle) and the spec
    /// has [`Steering`].
    Steering,
    /// The turn is [isolated](crate::Turn::isolated) (`-1032`): no user
    /// settings, instructions, hooks or saved session.
    Isolated,
    /// The turn hands the backend no MCP servers ([`crate::Turn::tools`]
    /// is empty), so a flag that drops every other server is safe.
    NoToolBundle,
}

/// The `auth_probe` of a [`BackendSpec`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct AuthProbe {
    /// Arguments, e.g. `["auth", "status"]`.
    pub args: Vec<String>,
    /// Output fragments (case-insensitive) that mean "not logged in" even
    /// when the command exits 0.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub missing_patterns: Vec<String>,
}

/// Where a backend's model list comes from.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ModelSource {
    /// A fixed list.
    Static {
        /// The models.
        #[serde(default)]
        models: Vec<ModelOption>,
    },
    /// Ask the CLI, and fall back to a fixed list when that fails.
    Command {
        /// Arguments, e.g. `["debug", "models"]`.
        args: Vec<String>,
        /// How to read the output.
        format: ModelListFormat,
        /// Used when the command fails or prints nothing usable.
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        fallback: Vec<ModelOption>,
    },
}

impl Default for ModelSource {
    fn default() -> Self {
        Self::Static { models: Vec::new() }
    }
}

impl ModelSource {
    fn is_empty(&self) -> bool {
        matches!(self, Self::Static { models } if models.is_empty())
    }
}

/// The output shape of a [`ModelSource::Command`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum ModelListFormat {
    /// One model per line; the first whitespace-separated word is the id.
    Lines,
    /// A JSON array (or an object with a `models` array) of strings or of
    /// objects with `id`/`slug` and an optional `name`/`display_name`.
    Json,
}

/// A model a backend accepts.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct ModelOption {
    /// What to pass as `{model}`.
    pub id: String,
    /// Display label, when it differs from the id.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
}

impl ModelOption {
    /// A model with no separate label.
    pub fn new(id: impl Into<String>) -> Self {
        Self {
            id: id.into(),
            label: None,
        }
    }
}

/// An optional flag to detect.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct CapabilityProbe {
    /// The key conditions refer to (`partial_messages`).
    pub capability: String,
    /// The flag (`--include-partial-messages`).
    pub flag: String,
    /// How to look for it.
    pub method: ProbeMethod,
}

/// How a [`CapabilityProbe`] decides.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum ProbeMethod {
    /// The flag appears in the help output.
    Help,
    /// For flags left out of `--help`: pass the flag with a value nothing
    /// accepts. A CLI that knows the flag rejects the value and names the
    /// flag; one that does not says "unknown option". Only the first counts
    /// as support, and both fail before any model call.
    RejectCheck,
}

/// How the prompt reaches the CLI.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct PromptDelivery {
    /// Methods the CLI supports, most preferred first. The first one that
    /// fits is used, so a prompt too big for the command line falls through
    /// to stdin or a file.
    pub methods: Vec<PromptMethod>,
    /// What to write on stdin when the method is [`PromptMethod::Stdin`].
    #[serde(default)]
    pub stdin_format: StdinFormat,
    /// Largest prompt, in bytes, to put on the command line. Defaults to a
    /// platform limit (see [`crate::launch::default_max_arg_bytes`]).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_arg_bytes: Option<usize>,
}

impl Default for PromptDelivery {
    fn default() -> Self {
        Self {
            methods: vec![PromptMethod::Stdin],
            stdin_format: StdinFormat::Text,
            max_arg_bytes: None,
        }
    }
}

/// One way to deliver the prompt.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum PromptMethod {
    /// Written to stdin, which is then closed. No length limit.
    Stdin,
    /// Substituted for `{prompt}`. Subject to the command-line limits.
    Arg,
    /// Written to a temporary file substituted for `{prompt_file}`.
    File,
    /// Sent over the stream protocol once the process is up (ACP
    /// `session/prompt`, Codex `turn/start`, pi `prompt`). Stdin stays open
    /// as the protocol channel. Only valid, and required, for the formats
    /// where [`StreamFormat::is_protocol`] holds.
    Protocol,
}

/// What goes on stdin.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum StdinFormat {
    /// The prompt as is.
    #[default]
    Text,
    /// One JSON line holding an Anthropic-style user message, for CLIs run
    /// with `--input-format stream-json`.
    StreamJson,
}

/// What a backend prints on stdout.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum StreamFormat {
    /// Claude Code `--output-format stream-json`.
    ClaudeStreamJson,
    /// Codex `exec --json`.
    CodexJson,
    /// OpenCode `run --format json`.
    OpencodeJson,
    /// Gemini CLI `--output-format stream-json`.
    GeminiStreamJson,
    /// ACP JSON-RPC over stdio (`-1128`).
    AcpJsonRpc,
    /// `codex app-server`: Codex's JSON-RPC thread/turn protocol over stdio
    /// (`-1129`, [`crate::codex_app`]).
    CodexAppServer,
    /// `pi --mode rpc`: pi's JSON-lines command/event protocol (`-1129`,
    /// [`crate::pi_rpc`]).
    PiRpc,
    /// Plain text.
    Plain,
}

impl StreamFormat {
    /// Whether the prompt goes over a protocol the engine speaks with the
    /// process ([`PromptMethod::Protocol`]) rather than on the command line.
    ///
    /// ```
    /// use cosmos_llm_backend::StreamFormat;
    ///
    /// assert!(StreamFormat::PiRpc.is_protocol());
    /// assert!(!StreamFormat::CodexJson.is_protocol());
    /// ```
    pub fn is_protocol(self) -> bool {
        matches!(self, Self::AcpJsonRpc | Self::CodexAppServer | Self::PiRpc)
    }

    /// The snake_case name, as in a spec file.
    pub fn name(self) -> &'static str {
        match self {
            Self::ClaudeStreamJson => "claude_stream_json",
            Self::CodexJson => "codex_json",
            Self::OpencodeJson => "opencode_json",
            Self::GeminiStreamJson => "gemini_stream_json",
            Self::AcpJsonRpc => "acp_json_rpc",
            Self::CodexAppServer => "codex_app_server",
            Self::PiRpc => "pi_rpc",
            Self::Plain => "plain",
        }
    }
}

/// Whether a backend can run without its "don't ask" flags.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum ApprovalRouting {
    /// Without the flags the CLI may still act without asking, or may wait
    /// on an interactive prompt that never comes. Only unattended runs are
    /// honest.
    #[default]
    None,
    /// Without the flags the CLI's non-interactive mode refuses calls that
    /// need approval. It never hangs, but nobody is asked either.
    Denies,
    /// The CLI sends approval requests to us (ACP, `-1128`; the Codex
    /// app-server, `-1129`).
    Routed,
}

/// How external MCP servers reach the CLI (`-1132`).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum McpInjection {
    /// Not supported.
    #[default]
    None,
    /// Write `.mcp.json` into the working directory.
    ClaudeMcpJson,
    /// Merge into the ACP `session/new` `mcpServers`.
    AcpMerge,
    /// Serialize into `OPENCODE_CONFIG_CONTENT`.
    OpencodeEnvContent,
    /// `-c mcp_servers.<name>.<key>=<value>` config overrides (Codex),
    /// through a rule that uses `{mcp_arg}`. Stdio servers only.
    CodexConfigArgs,
}

impl McpInjection {
    fn is_none(&self) -> bool {
        *self == Self::None
    }
}

/// How a backend continues a session (`-1130`).
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
#[non_exhaustive]
pub struct ResumeSpec {
    /// Who chooses the session id.
    #[serde(default)]
    pub mode: ResumeMode,
    /// Error-text fragments (case-insensitive) that mean the session asked
    /// for no longer exists. A fallback for CLIs without a structured
    /// signal; see [`crate::resume::ResumeFailure`]. Matched only against
    /// `Error` events of a turn that tried to resume and produced nothing.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub rejected_patterns: Vec<String>,
}

impl ResumeSpec {
    fn is_none(&self) -> bool {
        self.mode == ResumeMode::None
    }
}

/// Who chooses a backend's session id.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum ResumeMode {
    /// The CLI keeps no session we can continue.
    #[default]
    None,
    /// We choose the id (`{session_id}`) and pass it back (`{resume_id}`).
    Specify,
    /// The CLI reports its own id on the stream; we pass it back.
    Capture,
}
