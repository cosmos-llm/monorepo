//! Turning a spec, a detection result and a turn into a command line.
//!
//! [`plan`] is pure: it returns an [`Invocation`], which is data, and does
//! not spawn anything. That keeps argument building testable and lets a
//! caller show or log exactly what would run.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use serde_json::json;

use crate::detect::Detected;
use crate::mcp::{lower, InjectedFile, McpError, McpLowering, ToolBundle};
use crate::policy::{PolicyError, PolicyLowered, ToolPolicy};
use crate::spec::{ApprovalRouting, BackendSpec, Condition, PromptMethod, StdinFormat};
use crate::steer::Steering;

/// Whether the backend may act without asking.
///
/// Supervised is the default. A headless CLI has no TTY to show an approval
/// prompt on, so the "don't ask" flags are what make most of them usable;
/// they are only passed when the caller says so explicitly.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum Posture {
    /// No "don't ask" flags. A backend that cannot route approvals back
    /// ([`ApprovalRouting::Routed`]) is refused for a turn that uses tools,
    /// and one that may act or hang without its flags
    /// ([`ApprovalRouting::None`]) is refused outright.
    #[default]
    Supervised,
    /// Pass the CLI's "don't ask" flags. The caller accepts that the agent
    /// runs tools with the CLI's own authority.
    Unattended,
}

/// One turn to hand to a backend.
///
/// # Examples
///
/// ```
/// use cosmos_llm_backend::{Posture, Turn};
///
/// let t = Turn::new("fix the failing test", "/tmp/repo")
///     .model("sonnet")
///     .posture(Posture::Unattended);
/// assert!(t.uses_tools);
/// ```
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Turn {
    /// The prompt.
    pub prompt: String,
    /// The working directory.
    pub cwd: PathBuf,
    /// The model, or `None` for the CLI's default.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    /// Images to attach.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub images: Vec<PathBuf>,
    /// More directories the agent may use.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub extra_dirs: Vec<PathBuf>,
    /// A stored session to continue.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resume_session_id: Option<String>,
    /// A new session id, for backends whose [`ResumeMode`] is `specify`.
    ///
    /// [`ResumeMode`]: crate::ResumeMode
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub new_session_id: Option<String>,
    /// Whether the agent may call tools this turn.
    #[serde(default = "yes")]
    pub uses_tools: bool,
    /// Supervised or unattended.
    #[serde(default)]
    pub posture: Posture,
    /// Keep an input channel open for mid-turn messages, when the spec has
    /// one ([`BackendSpec::steering`]). [`crate::run()`] sets it when
    /// [`RunOptions::steer`](crate::RunOptions::steer) is given.
    #[serde(default, skip_serializing_if = "is_false")]
    pub steer: bool,
    /// MCP servers to hand the backend for this turn (`-1132`), lowered by
    /// its spec's [`McpInjection`](crate::McpInjection). A bundle for a
    /// backend with none is refused.
    #[serde(default, skip_serializing_if = "ToolBundle::is_empty")]
    pub tools: ToolBundle,
    /// What the agent may use (`-1031`): the grants and nothing else,
    /// lowered by the spec's [`tool_policy`](BackendSpec::tool_policy).
    /// A supervised tool-using turn with a policy is accepted by a backend
    /// that [denies](ApprovalRouting::Denies) on its own. [`plan`] refuses
    /// a policy until a canary has passed for it
    /// ([`Detected::verified_policies`]).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tool_policy: Option<ToolPolicy>,
    /// Run as a model call, not in the user's agent setup (`-1032`): no user
    /// settings, global instructions, hooks or MCP servers, and no saved
    /// session, as far as the spec's [`Condition::Isolated`] rules can
    /// say. With an empty [`cwd`](Self::cwd) the turn runs in a fresh
    /// empty directory, removed afterwards.
    #[serde(default, skip_serializing_if = "is_false")]
    pub isolated: bool,
    /// A system prompt, through the spec's `{system_prompt}` rule when it
    /// has one and the text fits on the command line, and otherwise at the
    /// top of the prompt.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub system_prompt: Option<String>,
    /// Reasoning effort (`low`, `high`, ...), through the spec's
    /// `{effort}` rule. Ignored by a spec without one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effort: Option<String>,
}

fn yes() -> bool {
    true
}

impl Turn {
    /// A supervised, tool-using turn with no model, images or session.
    pub fn new(prompt: impl Into<String>, cwd: impl Into<PathBuf>) -> Self {
        Self {
            prompt: prompt.into(),
            cwd: cwd.into(),
            model: None,
            images: Vec::new(),
            extra_dirs: Vec::new(),
            resume_session_id: None,
            new_session_id: None,
            uses_tools: true,
            posture: Posture::Supervised,
            steer: false,
            tools: ToolBundle::default(),
            tool_policy: None,
            isolated: false,
            system_prompt: None,
            effort: None,
        }
    }

    /// Restricts the agent to `policy` (`-1031`).
    #[must_use]
    pub fn tool_policy(mut self, policy: ToolPolicy) -> Self {
        self.tool_policy = Some(policy);
        self
    }

    /// Runs the turn isolated from the user's setup (`-1032`).
    #[must_use]
    pub fn isolated(mut self, on: bool) -> Self {
        self.isolated = on;
        self
    }

    /// Sets the system prompt.
    #[must_use]
    pub fn system_prompt(mut self, s: impl Into<String>) -> Self {
        self.system_prompt = Some(s.into());
        self
    }

    /// Sets the reasoning effort.
    #[must_use]
    pub fn effort(mut self, e: impl Into<String>) -> Self {
        self.effort = Some(e.into());
        self
    }

    /// Sets the MCP servers to hand the backend.
    #[must_use]
    pub fn tools(mut self, bundle: ToolBundle) -> Self {
        self.tools = bundle;
        self
    }

    /// Keeps an input channel open for steering.
    #[must_use]
    pub fn steer(mut self, on: bool) -> Self {
        self.steer = on;
        self
    }

    /// Sets the model.
    #[must_use]
    pub fn model(mut self, m: impl Into<String>) -> Self {
        self.model = Some(m.into());
        self
    }

    /// Sets the posture.
    #[must_use]
    pub fn posture(mut self, p: Posture) -> Self {
        self.posture = p;
        self
    }

    /// Sets whether the turn uses tools.
    #[must_use]
    pub fn uses_tools(mut self, on: bool) -> Self {
        self.uses_tools = on;
        self
    }

    /// Adds an extra directory.
    #[must_use]
    pub fn extra_dir(mut self, d: impl Into<PathBuf>) -> Self {
        self.extra_dirs.push(d.into());
        self
    }

    /// Adds an image.
    #[must_use]
    pub fn image(mut self, p: impl Into<PathBuf>) -> Self {
        self.images.push(p.into());
        self
    }

    /// Continues a stored session.
    #[must_use]
    pub fn resume(mut self, id: impl Into<String>) -> Self {
        self.resume_session_id = Some(id.into());
        self
    }

    /// Starts a session with this id.
    #[must_use]
    pub fn new_session(mut self, id: impl Into<String>) -> Self {
        self.new_session_id = Some(id.into());
        self
    }
}

/// A command ready to spawn.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Invocation {
    /// The backend's id.
    pub backend: String,
    /// The executable.
    pub program: PathBuf,
    /// Its arguments.
    pub args: Vec<String>,
    /// The working directory.
    pub cwd: PathBuf,
    /// Extra environment.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub env: BTreeMap<String, String>,
    /// How the prompt is delivered.
    pub prompt_method: PromptMethod,
    /// Written to stdin before it is closed. With no payload, stdin is
    /// closed at once.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stdin: Option<String>,
    /// For [`PromptMethod::File`]: where to write the prompt before spawning.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub prompt_file: Option<PromptFile>,
    /// For [`PromptMethod::Protocol`]: what to send once the protocol is up.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub protocol: Option<ProtocolTurn>,
    /// The turn continues a stored session, so a resume rejection is
    /// possible (see [`crate::resume::ResumeFailure`]).
    #[serde(default, skip_serializing_if = "is_false")]
    pub resuming: bool,
    /// The input channel kept open for steering. With
    /// [`Steering::StdinJsonl`] stdin stays open after the prompt line.
    #[serde(default, skip_serializing_if = "Steering::is_none")]
    pub steering: Steering,
    /// Files to write into the working directory before spawning and put
    /// back afterwards: the MCP lowering's (`.mcp.json`). See
    /// [`write_files`](crate::mcp::write_files).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub files: Vec<InjectedFile>,
    /// Files written at absolute paths before spawning and removed
    /// afterwards: the Gemini policy file.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub scratch_files: Vec<PromptFile>,
    /// [`cwd`](Self::cwd) is a fresh directory made for this run (an
    /// isolated turn with no working directory): created empty before
    /// spawning, refusing one that exists, and removed with its contents
    /// afterwards.
    #[serde(default, skip_serializing_if = "is_false")]
    pub temp_cwd: bool,
    /// The digest of the tool policy applied, if any.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub policy: Option<String>,
}

#[allow(clippy::trivially_copy_pass_by_ref)]
fn is_false(b: &bool) -> bool {
    !*b
}

/// The parts of a [`Turn`] a protocol backend (ACP) receives over its
/// protocol rather than on the command line.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct ProtocolTurn {
    /// The prompt.
    pub prompt: String,
    /// The model to select, or `None` for the agent's default.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    /// Images, sent as `resource_link` blocks.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub images: Vec<PathBuf>,
    /// A stored session to load.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resume_session_id: Option<String>,
    /// Who answers the agent's permission requests when no approver is set.
    #[serde(default)]
    pub posture: Posture,
    /// Sent instead of `prompt` when the session to resume cannot be loaded
    /// and a new one is made: the prompt with the full transcript (`-1130`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fallback_prompt: Option<String>,
    /// The ACP `mcpServers` for `session/new` and `session/load`, already
    /// in wire form (from [`McpLowering::protocol_fields`]).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub mcp_servers: Vec<serde_json::Value>,
}

/// A prompt file to write before spawning, and remove afterwards.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct PromptFile {
    /// Where.
    pub path: PathBuf,
    /// What.
    pub contents: String,
}

/// Why a turn cannot be launched.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[non_exhaustive]
pub enum LaunchError {
    /// Detection did not find a working executable.
    #[error("backend {0:?} is not available")]
    Unavailable(String),
    /// The posture rules refuse this backend for this turn.
    #[error("backend {id:?} refused under supervised posture: {reason}")]
    Refused {
        /// The backend.
        id: String,
        /// Why.
        reason: String,
    },
    /// No delivery method the spec allows can carry a prompt this size.
    #[error("prompt of {bytes} bytes does not fit any delivery method of {id:?}")]
    PromptTooLarge {
        /// The backend.
        id: String,
        /// The prompt's size.
        bytes: usize,
    },
    /// The turn has images and the spec has no `{image}` rule.
    #[error("backend {0:?} cannot take images")]
    ImagesUnsupported(String),
    /// [`PromptMethod::File`] was chosen but no directory was given for it.
    #[error("backend {0:?} needs a prompt file directory")]
    NoPromptDir(String),
    /// The turn's [`ToolBundle`] cannot be handed to this backend.
    #[error("backend {id:?}: {error}")]
    Mcp {
        /// The backend.
        id: String,
        /// Why.
        error: McpError,
    },
    /// The turn's [`ToolPolicy`] cannot be applied to this backend.
    #[error("backend {id:?} refused the tool policy: {error}")]
    Policy {
        /// The backend.
        id: String,
        /// Why.
        error: PolicyError,
    },
    /// No canary has shown that the policy holds on this executable
    /// ([`crate::verify`]). Run one, or set
    /// [`PlanOptions::allow_unverified_policy`] to take the CLI's word.
    #[error("backend {id:?}: tool policy {digest} has not been verified on this executable")]
    PolicyUnverified {
        /// The backend.
        id: String,
        /// The policy's [digest](ToolPolicy::digest).
        digest: String,
    },
    /// The turn asks for something that does not make sense.
    #[error("backend {id:?}: {reason}")]
    Invalid {
        /// The backend.
        id: String,
        /// Why.
        reason: String,
    },
}

/// Extra settings for [`plan`].
#[derive(Debug, Clone, Default)]
#[non_exhaustive]
pub struct PlanOptions {
    /// Where to put prompt files. Required for [`PromptMethod::File`].
    /// Policy files go here too, or in the system temp directory.
    pub prompt_dir: Option<PathBuf>,
    /// Apply a tool policy without a passed canary. The CLI's word is
    /// taken that its flags still mean what the spec says. For tests, and
    /// for the canary itself.
    pub allow_unverified_policy: bool,
}

impl PlanOptions {
    /// Applies tool policies without a passed canary.
    #[must_use]
    pub fn allow_unverified_policy(mut self, on: bool) -> Self {
        self.allow_unverified_policy = on;
        self
    }

    /// Sets the prompt-file directory.
    #[must_use]
    pub fn prompt_dir(mut self, d: impl Into<PathBuf>) -> Self {
        self.prompt_dir = Some(d.into());
        self
    }
}

/// Checks the posture rules without building anything.
///
/// # Errors
///
/// [`LaunchError::Refused`] when a supervised turn may not use this backend.
pub fn check_posture(spec: &BackendSpec, turn: &Turn) -> Result<(), LaunchError> {
    if turn.tool_policy.is_some() {
        let error = if turn.posture == Posture::Unattended {
            PolicyError::Invalid(
                "unattended posture passes the CLI's don't-ask flags, which would override \
                 the policy"
                    .to_owned(),
            )
        } else if spec.tool_policy.is_none() {
            PolicyError::Unsupported
        } else {
            // The CLI denies anything not granted, on its own.
            return Ok(());
        };
        return Err(LaunchError::Policy {
            id: spec.id.clone(),
            error,
        });
    }
    if turn.posture == Posture::Unattended {
        return Ok(());
    }
    let reason = match spec.approvals {
        ApprovalRouting::Routed => return Ok(()),
        ApprovalRouting::None => {
            "it may act without asking, or wait on a prompt, unless run unattended"
        }
        ApprovalRouting::Denies if turn.uses_tools => {
            "it cannot route tool approvals back; pass Posture::Unattended or a turn without tools"
        }
        ApprovalRouting::Denies => return Ok(()),
    };
    Err(LaunchError::Refused {
        id: spec.id.clone(),
        reason: reason.to_owned(),
    })
}

/// Builds the command for a turn.
///
/// # Errors
///
/// See [`LaunchError`].
///
/// # Examples
///
/// ```
/// use cosmos_llm_backend::{plan, Detected, PlanOptions, Posture, Registry, Turn};
///
/// let reg = Registry::builtin();
/// let spec = reg.get("claude").unwrap();
/// let detected = Detected::assume("claude", "/usr/bin/claude")
///     .with_capability("partial_messages", true);
/// let turn = Turn::new("hello", "/tmp").model("sonnet").posture(Posture::Unattended);
///
/// let inv = plan(spec, &detected, &turn, &PlanOptions::default()).unwrap();
/// assert_eq!(inv.args, [
///     "-p", "--output-format", "stream-json", "--verbose",
///     "--include-partial-messages", "--model", "sonnet",
///     "--permission-mode", "bypassPermissions",
/// ]);
/// assert_eq!(inv.stdin.as_deref(), Some("hello"));
/// ```
pub fn plan(
    spec: &BackendSpec,
    detected: &Detected,
    turn: &Turn,
    options: &PlanOptions,
) -> Result<Invocation, LaunchError> {
    let program = match (&detected.path, detected.available) {
        (Some(p), true) => p.clone(),
        _ => return Err(LaunchError::Unavailable(spec.id.clone())),
    };
    check_posture(spec, turn)?;
    let invalid = |reason: &str| LaunchError::Invalid {
        id: spec.id.clone(),
        reason: reason.to_owned(),
    };
    if turn.isolated && turn.resume_session_id.is_some() {
        return Err(invalid(
            "an isolated turn keeps no session, so it cannot resume one",
        ));
    }
    if let Some(e) = &turn.effort {
        if e.is_empty()
            || !e
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-')
        {
            return Err(invalid("effort must be a plain word such as `high`"));
        }
    }
    let mcp = lower(&turn.tools, spec.mcp_injection).map_err(|error| LaunchError::Mcp {
        id: spec.id.clone(),
        error,
    })?;
    let (policy, policy_digest) = lower_policy(spec, detected, turn, options)?;

    let max_arg = spec
        .prompt_delivery
        .max_arg_bytes
        .unwrap_or_else(default_max_arg_bytes);
    // The turn as the command line sees it: the system prompt folded into
    // the prompt when it cannot go on its own, and a fresh directory for an
    // isolated turn with none.
    let mut t = turn.clone();
    let system_arg = match turn.system_prompt.as_deref() {
        Some(sys) if spec.args.iter().any(|r| uses(r, "system_prompt")) && sys.len() <= max_arg => {
            Some(sys.to_owned())
        }
        Some(sys) if !sys.trim().is_empty() => {
            t.prompt = format!("{}\n\n{}", sys.trim_end(), turn.prompt);
            None
        }
        _ => None,
    };
    let temp_cwd = turn.isolated && turn.cwd.as_os_str().is_empty();
    if temp_cwd {
        t.cwd = scratch_path(None, &spec.id, "turn", "");
    }
    let extras = Extras {
        mcp_args: &mcp.args,
        policy_args: &policy.args,
        system_prompt: system_arg.as_deref(),
    };
    let turn = &t;
    let protocol_images = spec
        .prompt_delivery
        .methods
        .contains(&PromptMethod::Protocol);
    if !turn.images.is_empty() && !protocol_images && !spec.args.iter().any(|r| uses(r, "image")) {
        return Err(LaunchError::ImagesUnsupported(spec.id.clone()));
    }

    let steering = steering_of(spec, turn);
    // Steering by stdin sends the prompt the same way, as the first line.
    let stdin_only = [PromptMethod::Stdin];
    let methods: &[PromptMethod] = if steering == Steering::StdinJsonl {
        &stdin_only
    } else {
        &spec.prompt_delivery.methods
    };
    for method in methods {
        let inv = match method {
            PromptMethod::Protocol => {
                let mut inv = build(
                    spec, detected, turn, &extras, &program, *method, None, None, None,
                );
                let servers = match mcp.protocol_fields.get("mcpServers") {
                    Some(serde_json::Value::Array(list)) => list.clone(),
                    _ => Vec::new(),
                };
                inv.protocol = Some(ProtocolTurn {
                    prompt: turn.prompt.clone(),
                    model: model_of(turn).map(str::to_owned),
                    images: turn.images.clone(),
                    resume_session_id: turn.resume_session_id.clone(),
                    posture: turn.posture,
                    fallback_prompt: None,
                    mcp_servers: servers,
                });
                inv
            }
            PromptMethod::Stdin => {
                let payload = match spec.prompt_delivery.stdin_format {
                    _ if steering == Steering::StdinJsonl => stream_json_user_message(&turn.prompt),
                    StdinFormat::Text => turn.prompt.clone(),
                    StdinFormat::StreamJson => stream_json_user_message(&turn.prompt),
                };
                build(
                    spec,
                    detected,
                    turn,
                    &extras,
                    &program,
                    *method,
                    None,
                    Some(payload),
                    None,
                )
            }
            PromptMethod::Arg => {
                if turn.prompt.len() > max_arg {
                    continue;
                }
                let inv = build(
                    spec,
                    detected,
                    turn,
                    &extras,
                    &program,
                    *method,
                    Some(&turn.prompt),
                    None,
                    None,
                );
                if !fits_command_line(&inv.program, &inv.args) {
                    continue;
                }
                inv
            }
            PromptMethod::File => {
                let dir = options
                    .prompt_dir
                    .as_ref()
                    .ok_or_else(|| LaunchError::NoPromptDir(spec.id.clone()))?;
                let file = PromptFile {
                    path: dir.join(prompt_file_name(&spec.id)),
                    contents: turn.prompt.clone(),
                };
                build(
                    spec,
                    detected,
                    turn,
                    &extras,
                    &program,
                    *method,
                    None,
                    None,
                    Some(file),
                )
            }
        };
        let mut inv = inv;
        inv.steering = steering;
        apply_mcp(&mut inv, &mcp);
        for (key, value) in &policy.env_json {
            crate::policy::merge_env_json(&mut inv.env, key, value);
        }
        inv.scratch_files.extend(policy.files.iter().cloned());
        inv.policy = policy_digest;
        inv.temp_cwd = temp_cwd;
        return Ok(inv);
    }
    Err(LaunchError::PromptTooLarge {
        id: spec.id.clone(),
        bytes: turn.prompt.len(),
    })
}

/// The policy a turn runs under, lowered, and its digest.
///
/// An explicit [`Turn::tool_policy`] must lower exactly and, unless
/// [`PlanOptions::allow_unverified_policy`], have passed a canary. A
/// supervised turn without tools and without a policy gets an empty one
/// when the spec can express it, so "no tools" removes the CLI's
/// built-in tools rather than only refusing the turn's approvals; a spec
/// that cannot express it runs the turn as before.
fn lower_policy(
    spec: &BackendSpec,
    detected: &Detected,
    turn: &Turn,
    options: &PlanOptions,
) -> Result<(PolicyLowered, Option<String>), LaunchError> {
    let Some(policy_spec) = &spec.tool_policy else {
        return Ok((PolicyLowered::default(), None));
    };
    let scratch = scratch_path(options.prompt_dir.as_deref(), &spec.id, "policy", ".toml");
    match &turn.tool_policy {
        Some(policy) => {
            let lowered = crate::policy::lower(policy, policy_spec, &turn.tools, &scratch)
                .map_err(|error| LaunchError::Policy {
                    id: spec.id.clone(),
                    error,
                })?;
            let digest = policy.digest();
            if !options.allow_unverified_policy && !detected.policy_verified(&digest) {
                return Err(LaunchError::PolicyUnverified {
                    id: spec.id.clone(),
                    digest,
                });
            }
            Ok((lowered, Some(digest)))
        }
        None if !turn.uses_tools && turn.posture == Posture::Supervised => {
            let none = ToolPolicy::new();
            match crate::policy::lower(&none, policy_spec, &turn.tools, &scratch) {
                Ok(lowered) => Ok((lowered, Some(none.digest()))),
                Err(_) => Ok((PolicyLowered::default(), None)),
            }
        }
        None => Ok((PolicyLowered::default(), None)),
    }
}

/// A path for a file or directory made for one run: under `dir`, or the
/// system temp directory.
fn scratch_path(dir: Option<&Path>, id: &str, what: &str, ext: &str) -> PathBuf {
    use std::sync::atomic::{AtomicU64, Ordering};
    static N: AtomicU64 = AtomicU64::new(0);
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.subsec_nanos());
    let name = format!(
        "cosmos-{what}-{id}-{}-{}-{nanos:x}{ext}",
        std::process::id(),
        N.fetch_add(1, Ordering::Relaxed)
    );
    dir.map_or_else(std::env::temp_dir, Path::to_path_buf)
        .join(name)
}

/// What [`build`] substitutes besides the turn's own fields.
struct Extras<'a> {
    mcp_args: &'a [String],
    policy_args: &'a [String],
    system_prompt: Option<&'a str>,
}

/// Folds the lowering's environment and files into `inv`. Its arguments
/// went through `{mcp_arg}` in [`build`], and its protocol fields onto the
/// [`ProtocolTurn`].
fn apply_mcp(inv: &mut Invocation, mcp: &McpLowering) {
    inv.env
        .extend(mcp.env.iter().map(|(k, v)| (k.clone(), v.clone())));
    inv.files.extend(mcp.files.iter().cloned());
}

#[allow(clippy::too_many_arguments)]
fn build(
    spec: &BackendSpec,
    detected: &Detected,
    turn: &Turn,
    extras: &Extras<'_>,
    program: &Path,
    method: PromptMethod,
    prompt_arg: Option<&str>,
    stdin: Option<String>,
    prompt_file: Option<PromptFile>,
) -> Invocation {
    let file_path = prompt_file
        .as_ref()
        .map(|f| f.path.to_string_lossy().into_owned());
    let model = model_of(turn);
    let cwd = turn.cwd.to_string_lossy().into_owned();
    let dirs: Vec<String> = turn
        .extra_dirs
        .iter()
        .map(|d| d.to_string_lossy().into_owned())
        .collect();
    let images: Vec<String> = turn
        .images
        .iter()
        .map(|d| d.to_string_lossy().into_owned())
        .collect();
    let resuming = turn.resume_session_id.is_some();
    let steering = !steering_of(spec, turn).is_none();

    let scalar = |name: &str| -> Option<&str> {
        match name {
            "model" => model,
            "prompt" => prompt_arg,
            "prompt_file" => file_path.as_deref(),
            "resume_id" => turn.resume_session_id.as_deref(),
            "session_id" => turn.new_session_id.as_deref(),
            "cwd" => Some(cwd.as_str()),
            "system_prompt" => extras.system_prompt,
            "effort" => turn.effort.as_deref(),
            _ => None,
        }
    };

    let mut args = Vec::new();
    for rule in &spec.args {
        let holds = rule.when.iter().all(|c| match c {
            Condition::Capability { name } => detected.has(name),
            Condition::NotCapability { name } => !detected.has(name),
            Condition::Unattended => turn.posture == Posture::Unattended,
            Condition::Supervised => turn.posture == Posture::Supervised,
            Condition::Resuming => resuming,
            Condition::Fresh => !resuming,
            Condition::Steering => steering,
            Condition::Isolated => turn.isolated,
            Condition::NoToolBundle => turn.tools.is_empty(),
        });
        if !holds {
            continue;
        }
        let names = rule.placeholders();
        let repeat: Option<&[String]> = if names.iter().any(|n| n == "dir") {
            Some(&dirs)
        } else if names.iter().any(|n| n == "image") {
            Some(&images)
        } else if names.iter().any(|n| n == "mcp_arg") {
            Some(extras.mcp_args)
        } else if names.iter().any(|n| n == "policy_arg") {
            Some(extras.policy_args)
        } else {
            None
        };
        if names
            .iter()
            .filter(|n| !crate::spec::REPEATING.contains(&n.as_str()))
            .any(|n| scalar(n).is_none())
        {
            continue;
        }
        match repeat {
            Some(values) => {
                for v in values {
                    for a in &rule.args {
                        args.push(substitute(a, |n| {
                            if crate::spec::REPEATING.contains(&n) {
                                Some(v.as_str())
                            } else {
                                scalar(n)
                            }
                        }));
                    }
                }
            }
            None => args.extend(rule.args.iter().map(|a| substitute(a, scalar))),
        }
    }

    Invocation {
        backend: spec.id.clone(),
        program: program.to_path_buf(),
        args,
        cwd: turn.cwd.clone(),
        env: spec.env.clone(),
        prompt_method: method,
        stdin,
        prompt_file,
        protocol: None,
        resuming,
        steering: Steering::None,
        files: Vec::new(),
        scratch_files: Vec::new(),
        temp_cwd: false,
        policy: None,
    }
}

/// The input channel a turn gets: the spec's, when the turn asks for one.
fn steering_of(spec: &BackendSpec, turn: &Turn) -> Steering {
    if turn.steer {
        spec.steering.clone()
    } else {
        Steering::None
    }
}

/// The turn's model, unless absent or `default`.
fn model_of(turn: &Turn) -> Option<&str> {
    turn.model
        .as_deref()
        .filter(|m| !m.is_empty() && *m != "default")
}

fn uses(rule: &crate::spec::ArgRule, name: &str) -> bool {
    rule.placeholders().iter().any(|n| n == name)
}

/// One left-to-right pass: replaced text is never rescanned.
fn substitute<'a>(arg: &str, value: impl Fn(&str) -> Option<&'a str>) -> String {
    let mut out = String::with_capacity(arg.len());
    let mut rest = arg;
    while let Some(start) = rest.find('{') {
        out.push_str(&rest[..start]);
        let after = &rest[start + 1..];
        match after.find('}') {
            Some(end) => {
                let name = &after[..end];
                match value(name) {
                    Some(v) => out.push_str(v),
                    None => {
                        out.push('{');
                        out.push_str(name);
                        out.push('}');
                    }
                }
                rest = &after[end + 1..];
            }
            None => {
                out.push_str(&rest[start..]);
                rest = "";
            }
        }
    }
    out.push_str(rest);
    out
}

fn prompt_file_name(id: &str) -> String {
    use std::sync::atomic::{AtomicU64, Ordering};
    static N: AtomicU64 = AtomicU64::new(0);
    format!(
        "cosmos-prompt-{id}-{}-{}.txt",
        std::process::id(),
        N.fetch_add(1, Ordering::Relaxed)
    )
}

/// One line of `--input-format stream-json`: an Anthropic user message.
pub fn stream_json_user_message(prompt: &str) -> String {
    let mut line = json!({
        "type": "user",
        "message": {"role": "user", "content": [{"type": "text", "text": prompt}]}
    })
    .to_string();
    line.push('\n');
    line
}

/// The largest prompt put on the command line when the spec gives no
/// `max_arg_bytes`.
///
/// Linux caps one argument at 128 KiB (`MAX_ARG_STRLEN`, which `E2BIG`
/// reports); Windows caps the whole command line at 32 767 UTF-16 units,
/// and 8 191 through a `.cmd` shim. These defaults stay well inside both;
/// [`fits_command_line`] then checks the whole line.
pub fn default_max_arg_bytes() -> usize {
    if cfg!(windows) {
        30_000
    } else {
        100_000
    }
}

/// Whether `program args` fits the platform's command-line limits.
///
/// On Windows the arguments are measured after quoting them the way
/// `CommandLineToArgvW` (and a `.cmd` shim) needs.
pub fn fits_command_line(program: &Path, args: &[String]) -> bool {
    if cfg!(windows) {
        let shim = program
            .extension()
            .and_then(|e| e.to_str())
            .is_some_and(|e| e.eq_ignore_ascii_case("cmd") || e.eq_ignore_ascii_case("bat"));
        let limit = if shim { 8_191 } else { 32_767 };
        let mut len = windows_quoted_len(&program.to_string_lossy());
        for a in args {
            len += 1 + windows_quoted_len(a);
        }
        len < limit
    } else {
        const MAX_ARG_STRLEN: usize = 128 * 1024;
        // Linux's ARG_MAX is usually 2 MiB including the environment; keep
        // the arguments to half of it.
        const MAX_TOTAL: usize = 1024 * 1024;
        let mut total = program.as_os_str().len() + 1;
        for a in args {
            if a.len() >= MAX_ARG_STRLEN {
                return false;
            }
            total += a.len() + 1;
        }
        total <= MAX_TOTAL
    }
}

/// Length of `arg` once quoted for `CommandLineToArgvW`: wrapped in quotes
/// when it has spaces, tabs or quotes, with backslashes before a quote
/// doubled and each quote escaped.
pub fn windows_quoted_len(arg: &str) -> usize {
    if !arg.is_empty() && !arg.contains([' ', '\t', '"', '\n']) {
        return arg.encode_utf16().count();
    }
    let mut len = 2;
    let mut backslashes = 0;
    for c in arg.chars() {
        match c {
            '\\' => backslashes += 1,
            '"' => {
                len += backslashes * 2 + 2;
                backslashes = 0;
            }
            _ => {
                len += backslashes + c.len_utf16();
                backslashes = 0;
            }
        }
    }
    len + backslashes * 2
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::Registry;

    fn detected(id: &str) -> Detected {
        Detected::assume(id, format!("/bin/{id}"))
    }

    fn acp_spec() -> BackendSpec {
        serde_json::from_value(json!({
            "id": "acp",
            "bins": ["acp-agent"],
            "args": [{"args": ["--acp"]}, {"args": ["--model", "{model}"]}],
            "prompt_delivery": {"methods": ["protocol"]},
            "stream_format": "acp_json_rpc",
            "approvals": "routed"
        }))
        .unwrap()
    }

    #[test]
    fn a_protocol_prompt_rides_on_the_invocation() {
        let spec = acp_spec();
        spec.validate().unwrap();
        let turn = Turn::new("hi", "/tmp")
            .model("m")
            .image("a.png")
            .resume("s1");
        // Supervised and tool-using is fine: approvals are routed.
        let inv = plan(&spec, &detected("acp"), &turn, &PlanOptions::default()).unwrap();
        assert_eq!(inv.args, ["--acp", "--model", "m"]);
        assert_eq!(inv.prompt_method, PromptMethod::Protocol);
        assert!(inv.stdin.is_none() && inv.prompt_file.is_none());
        let p = inv.protocol.unwrap();
        assert_eq!(p.prompt, "hi");
        assert_eq!(p.model.as_deref(), Some("m"));
        assert_eq!(p.images, [PathBuf::from("a.png")]);
        assert_eq!(p.resume_session_id.as_deref(), Some("s1"));
        assert_eq!(p.posture, Posture::Supervised);
    }

    #[test]
    fn protocol_delivery_and_the_acp_format_go_together() {
        let mut spec = acp_spec();
        spec.prompt_delivery.methods = vec![PromptMethod::Stdin];
        assert!(spec.validate().is_err());
        let mut plain = acp_spec();
        plain.stream_format = crate::spec::StreamFormat::Plain;
        assert!(plain.validate().is_err());
    }

    #[test]
    fn a_steered_claude_turn_keeps_its_prompt_on_stdin_as_stream_json() {
        let reg = Registry::builtin();
        let turn = Turn::new("hi", "/w")
            .posture(Posture::Unattended)
            .steer(true);
        let inv = plan(
            reg.get("claude").unwrap(),
            &detected("claude"),
            &turn,
            &PlanOptions::default(),
        )
        .unwrap();
        assert_eq!(inv.steering, Steering::StdinJsonl);
        assert_eq!(inv.prompt_method, PromptMethod::Stdin);
        assert!(inv
            .args
            .windows(2)
            .any(|w| w == ["--input-format", "stream-json"]));
        assert_eq!(
            inv.stdin.as_deref(),
            Some(stream_json_user_message("hi").as_str())
        );
        // Codex has no channel: the flag changes nothing.
        let inv = plan(
            reg.get("codex").unwrap(),
            &detected("codex"),
            &turn,
            &PlanOptions::default(),
        )
        .unwrap();
        assert_eq!(inv.steering, Steering::None);
        assert_eq!(inv.stdin.as_deref(), Some("hi"));
    }

    #[test]
    fn steering_must_fit_the_spec() {
        let mut spec = acp_spec();
        spec.steering = Steering::StdinJsonl;
        assert!(spec.validate().is_err());
        spec.steering = Steering::Rpc {
            method: "session/steer".into(),
        };
        spec.validate().unwrap();
        let mut claude = Registry::builtin().get("claude").unwrap().clone();
        claude.steering = Steering::None;
        assert!(
            claude.validate().is_err(),
            "a steering rule with no steering"
        );
    }

    #[test]
    fn substitution_is_one_pass() {
        let s = substitute("{prompt}", |n| (n == "prompt").then_some("use {model}"));
        assert_eq!(s, "use {model}");
        assert_eq!(substitute("--x={a}{", |_| Some("1")), "--x=1{");
    }

    #[test]
    fn supervised_tool_turns_are_refused_without_routing() {
        let reg = Registry::builtin();
        let turn = Turn::new("hi", "/tmp");
        let err = plan(
            reg.get("codex").unwrap(),
            &detected("codex"),
            &turn,
            &PlanOptions::default(),
        )
        .unwrap_err();
        assert!(matches!(err, LaunchError::Refused { .. }), "{err}");
        // A text-only turn is fine for a CLI that denies on its own.
        let ok = plan(
            reg.get("codex").unwrap(),
            &detected("codex"),
            &turn.clone().uses_tools(false),
            &PlanOptions::default(),
        )
        .unwrap();
        assert!(!ok
            .args
            .contains(&"--dangerously-bypass-approvals-and-sandbox".to_owned()));
    }

    #[test]
    fn codex_resume_puts_the_id_after_the_flags() {
        let reg = Registry::builtin();
        let turn = Turn::new("next", "/w")
            .posture(Posture::Unattended)
            .resume("thr_1")
            .extra_dir("/a")
            .extra_dir("/b")
            .image("/i.png");
        let inv = plan(
            reg.get("codex").unwrap(),
            &detected("codex").with_capability("add_dir", true),
            &turn,
            &PlanOptions::default(),
        )
        .unwrap();
        assert_eq!(
            inv.args,
            [
                "exec",
                "resume",
                "--json",
                "--skip-git-repo-check",
                "--add-dir",
                "/a",
                "--add-dir",
                "/b",
                "--image",
                "/i.png",
                "--dangerously-bypass-approvals-and-sandbox",
                "thr_1"
            ]
        );
    }

    #[test]
    fn images_need_an_image_rule() {
        let reg = Registry::builtin();
        let turn = Turn::new("x", "/w")
            .posture(Posture::Unattended)
            .image("/a.png");
        let err = plan(
            reg.get("claude").unwrap(),
            &detected("claude"),
            &turn,
            &PlanOptions::default(),
        )
        .unwrap_err();
        assert_eq!(err, LaunchError::ImagesUnsupported("claude".into()));
    }

    #[test]
    fn windows_quoting_lengths() {
        assert_eq!(windows_quoted_len("abc"), 3);
        assert_eq!(windows_quoted_len(""), 2);
        assert_eq!(windows_quoted_len("a b"), 5);
        // a"b -> "a\"b"
        assert_eq!(windows_quoted_len("a\"b"), 6);
        // trailing backslash before the closing quote is doubled: "a b\\"
        assert_eq!(windows_quoted_len("a b\\"), 7);
    }

    #[test]
    fn a_bundle_is_lowered_per_backend_or_refused() {
        use crate::mcp::{McpServerSpec, ToolBundle};
        let reg = Registry::builtin();
        let bundle =
            ToolBundle::new().server(McpServerSpec::stdio("crm", "/bin/crm").env("K", "v"));
        let turn = Turn::new("x", "/w")
            .posture(Posture::Unattended)
            .resume("thr_1")
            .tools(bundle.clone());

        let codex = plan(
            reg.get("codex").unwrap(),
            &detected("codex"),
            &turn,
            &PlanOptions::default(),
        )
        .unwrap();
        let n = codex.args.len();
        // The overrides come before the session id.
        assert_eq!(codex.args[n - 1], "thr_1");
        assert_eq!(
            codex.args[n - 7..n - 1],
            [
                "-c",
                "mcp_servers.crm.command=\"/bin/crm\"",
                "-c",
                "mcp_servers.crm.args=[]",
                "-c",
                "mcp_servers.crm.env={\"K\" = \"v\"}",
            ]
        );

        let claude = plan(
            reg.get("claude").unwrap(),
            &detected("claude"),
            &turn,
            &PlanOptions::default(),
        )
        .unwrap();
        assert_eq!(claude.files.len(), 1);
        assert_eq!(claude.files[0].path, PathBuf::from(".mcp.json"));

        let opencode = plan(
            reg.get("opencode").unwrap(),
            &detected("opencode"),
            &turn,
            &PlanOptions::default(),
        )
        .unwrap();
        assert!(opencode.env.contains_key("OPENCODE_CONFIG_CONTENT"));

        let mut acp = acp_spec();
        acp.mcp_injection = crate::McpInjection::AcpMerge;
        let inv = plan(&acp, &detected("acp"), &turn, &PlanOptions::default()).unwrap();
        assert_eq!(inv.protocol.unwrap().mcp_servers[0]["name"], "crm");

        let err = plan(
            reg.get("gemini").unwrap(),
            &detected("gemini"),
            &turn,
            &PlanOptions::default(),
        )
        .unwrap_err();
        assert_eq!(
            err,
            LaunchError::Mcp {
                id: "gemini".into(),
                error: McpError::Unsupported
            }
        );
        // A codex spec without the `{mcp_arg}` rule is caught early.
        let mut bad = reg.get("codex").unwrap().clone();
        bad.args.retain(|r| !uses(r, "mcp_arg"));
        assert!(bad.validate().is_err());
    }

    fn research() -> ToolPolicy {
        use crate::policy::ToolGrant;
        ToolPolicy::new()
            .grant(ToolGrant::WebSearch)
            .grant(ToolGrant::WebFetch)
            .grant(ToolGrant::shell("djb-exa *"))
    }

    fn trusting() -> PlanOptions {
        PlanOptions::default().allow_unverified_policy(true)
    }

    #[test]
    fn a_policy_lets_a_supervised_tool_turn_through() {
        let reg = Registry::builtin();
        let claude = reg.get("claude").unwrap();
        let turn = Turn::new("research", "/w").tool_policy(research());
        let inv = plan(claude, &detected("claude"), &turn, &trusting()).unwrap();
        let n = inv.args.len();
        assert_eq!(
            inv.args[n - 6..],
            [
                "--tools",
                "WebSearch,WebFetch,Bash",
                "--allowedTools",
                "WebSearch,WebFetch,Bash(djb-exa *)",
                "--permission-mode",
                "dontAsk"
            ]
        );
        assert!(!inv.args.contains(&"bypassPermissions".to_owned()));
        assert_eq!(inv.policy.as_deref(), Some(research().digest().as_str()));
        // Without a policy the same turn is still refused.
        let err = plan(
            claude,
            &detected("claude"),
            &Turn::new("x", "/w"),
            &trusting(),
        )
        .unwrap_err();
        assert!(matches!(err, LaunchError::Refused { .. }), "{err}");
        // A policy never rides along with the don't-ask flags.
        let err = plan(
            claude,
            &detected("claude"),
            &turn.clone().posture(Posture::Unattended),
            &trusting(),
        )
        .unwrap_err();
        assert!(matches!(err, LaunchError::Policy { .. }), "{err}");
    }

    #[test]
    fn a_policy_needs_a_passed_canary() {
        let reg = Registry::builtin();
        let claude = reg.get("claude").unwrap();
        let turn = Turn::new("research", "/w").tool_policy(research());
        let err = plan(claude, &detected("claude"), &turn, &PlanOptions::default()).unwrap_err();
        assert_eq!(
            err,
            LaunchError::PolicyUnverified {
                id: "claude".into(),
                digest: research().digest()
            }
        );
        let verified = detected("claude").with_verified_policy(&research());
        plan(claude, &verified, &turn, &PlanOptions::default()).unwrap();
        // An inexpressible grant is reported first, verified or not.
        let err = plan(
            reg.get("codex").unwrap(),
            &detected("codex"),
            &Turn::new("x", "/w").tool_policy(research()),
            &PlanOptions::default(),
        )
        .unwrap_err();
        assert!(matches!(err, LaunchError::Policy { .. }), "{err}");
    }

    #[test]
    fn codex_refuses_a_shell_pattern_naming_it() {
        use crate::policy::ToolGrant;
        let reg = Registry::builtin();
        let p = ToolPolicy::new()
            .grant(ToolGrant::Read)
            .grant(ToolGrant::shell("djb-exa *"));
        let err = plan(
            reg.get("codex").unwrap(),
            &detected("codex"),
            &Turn::new("x", "/w").tool_policy(p),
            &trusting(),
        )
        .unwrap_err();
        assert!(err.to_string().contains("djb-exa *"), "{err}");
    }

    #[test]
    fn opencode_takes_a_policy_in_its_config_env() {
        use crate::mcp::{McpServerSpec, ToolBundle};
        use crate::policy::ToolGrant;
        let reg = Registry::builtin();
        let opencode = reg.get("opencode").unwrap();
        let p = ToolPolicy::new().grant(ToolGrant::WebFetch);
        let bundle = ToolBundle::new().server(McpServerSpec::stdio("crm", "/bin/crm"));
        let turn = Turn::new("x", "/w").tool_policy(p).tools(bundle);
        let inv = plan(opencode, &detected("opencode"), &turn, &trusting()).unwrap();
        let cfg: serde_json::Value =
            serde_json::from_str(&inv.env[crate::mcp::OPENCODE_CONFIG_ENV]).unwrap();
        // The MCP lowering and the policy share the one variable.
        assert_eq!(cfg["mcp"]["crm"]["type"], "local");
        assert_eq!(cfg["permission"]["webfetch"], "allow");
        assert_eq!(cfg["permission"]["bash"], "deny");
        assert_eq!(cfg["tools"]["read"], false);
        // Without a policy a tool turn is refused, as for any `denies` CLI.
        let err = plan(
            opencode,
            &detected("opencode"),
            &Turn::new("x", "/w"),
            &trusting(),
        )
        .unwrap_err();
        assert!(matches!(err, LaunchError::Refused { .. }), "{err}");
    }

    #[test]
    fn a_turn_without_tools_loses_the_builtins_where_the_cli_can_say_so() {
        let reg = Registry::builtin();
        let turn = Turn::new("x", "/w").uses_tools(false);
        let inv = plan(
            reg.get("claude").unwrap(),
            &detected("claude"),
            &turn,
            &PlanOptions::default(),
        )
        .unwrap();
        assert!(inv.args.windows(2).any(|w| w == ["--tools", ""]));
        let inv = plan(
            reg.get("opencode").unwrap(),
            &detected("opencode"),
            &turn,
            &PlanOptions::default(),
        )
        .unwrap();
        assert!(inv.env[crate::mcp::OPENCODE_CONFIG_ENV].contains("\"bash\":false"));
        // Codex cannot drop its read-only shell: the turn runs as before.
        let inv = plan(
            reg.get("codex").unwrap(),
            &detected("codex"),
            &turn,
            &PlanOptions::default(),
        )
        .unwrap();
        assert!(inv.policy.is_none());
        assert!(!inv.args.contains(&"--sandbox".to_owned()));
    }

    #[test]
    fn gemini_writes_its_policy_beside_the_prompt_files() {
        let reg = Registry::builtin();
        let turn = Turn::new("x", "/w").tool_policy(research());
        let inv = plan(
            reg.get("gemini").unwrap(),
            &detected("gemini"),
            &turn,
            &trusting().prompt_dir("/prompts"),
        )
        .unwrap();
        assert_eq!(inv.scratch_files.len(), 1);
        let path = &inv.scratch_files[0].path;
        assert!(path.starts_with("/prompts"), "{path:?}");
        let i = inv.args.iter().position(|a| a == "--policy").unwrap();
        assert_eq!(inv.args[i + 1], path.to_string_lossy());
    }

    #[test]
    fn isolated_turns_drop_the_users_setup() {
        let reg = Registry::builtin();
        let turn = Turn::new("x", "").isolated(true).uses_tools(false);
        let claude = plan(
            reg.get("claude").unwrap(),
            &detected("claude"),
            &turn,
            &PlanOptions::default(),
        )
        .unwrap();
        for flag in [
            "--setting-sources",
            "--no-session-persistence",
            "--strict-mcp-config",
        ] {
            assert!(
                claude.args.contains(&flag.to_owned()),
                "{flag}: {:?}",
                claude.args
            );
        }
        assert!(claude.temp_cwd);
        assert!(claude.cwd.starts_with(std::env::temp_dir()));
        let codex = plan(
            reg.get("codex").unwrap(),
            &detected("codex"),
            &turn,
            &PlanOptions::default(),
        )
        .unwrap();
        assert!(codex.args.contains(&"--ignore-user-config".to_owned()));
        assert!(codex.args.contains(&"--ephemeral".to_owned()));
        // A caller's own directory is kept.
        let kept = plan(
            reg.get("claude").unwrap(),
            &detected("claude"),
            &Turn::new("x", "/w").isolated(true).uses_tools(false),
            &PlanOptions::default(),
        )
        .unwrap();
        assert!(!kept.temp_cwd);
        assert_eq!(kept.cwd, PathBuf::from("/w"));
        // A bundle keeps its servers reachable.
        let with_bundle = turn.clone().tools(
            crate::mcp::ToolBundle::new()
                .server(crate::mcp::McpServerSpec::stdio("crm", "/bin/crm")),
        );
        let inv = plan(
            reg.get("claude").unwrap(),
            &detected("claude"),
            &with_bundle,
            &PlanOptions::default(),
        )
        .unwrap();
        assert!(!inv.args.contains(&"--strict-mcp-config".to_owned()));
        // Isolated and resuming contradict each other.
        let err = plan(
            reg.get("claude").unwrap(),
            &detected("claude"),
            &turn.clone().resume("s"),
            &PlanOptions::default(),
        )
        .unwrap_err();
        assert!(matches!(err, LaunchError::Invalid { .. }));
    }

    #[test]
    fn system_prompt_and_effort() {
        let reg = Registry::builtin();
        let turn = Turn::new("task", "/w")
            .uses_tools(false)
            .system_prompt("be brief")
            .effort("high");
        let claude = plan(
            reg.get("claude").unwrap(),
            &detected("claude").with_capability("effort", true),
            &turn,
            &PlanOptions::default(),
        )
        .unwrap();
        assert!(claude
            .args
            .windows(2)
            .any(|w| w == ["--system-prompt", "be brief"]));
        assert!(claude.args.windows(2).any(|w| w == ["--effort", "high"]));
        assert_eq!(claude.stdin.as_deref(), Some("task"));
        // Gemini has no system-prompt flag: it goes at the top.
        let gemini = plan(
            reg.get("gemini").unwrap(),
            &detected("gemini"),
            &turn,
            &PlanOptions::default(),
        )
        .unwrap();
        assert_eq!(gemini.stdin.as_deref(), Some("be brief\n\ntask"));
        let codex = plan(
            reg.get("codex").unwrap(),
            &detected("codex"),
            &turn,
            &PlanOptions::default(),
        )
        .unwrap();
        assert!(codex
            .args
            .contains(&"model_reasoning_effort=\"high\"".to_owned()));
        let err = plan(
            reg.get("codex").unwrap(),
            &detected("codex"),
            &turn.clone().effort("high\" x=\"1"),
            &PlanOptions::default(),
        )
        .unwrap_err();
        assert!(matches!(err, LaunchError::Invalid { .. }));
    }

    #[test]
    fn unavailable_backends_are_refused() {
        let reg = Registry::builtin();
        let err = plan(
            reg.get("gemini").unwrap(),
            &Detected::unavailable("gemini"),
            &Turn::new("x", "/w"),
            &PlanOptions::default(),
        )
        .unwrap_err();
        assert_eq!(err, LaunchError::Unavailable("gemini".into()));
    }
}
