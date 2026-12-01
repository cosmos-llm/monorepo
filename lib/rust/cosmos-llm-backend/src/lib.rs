//! # cosmos-llm-backend
//!
//! Drive the coding-agent CLI a user already has (Claude Code, Codex,
//! OpenCode, Gemini CLI) instead of running our own loop.
//!
//! Each CLI is a [`BackendSpec`]: plain data with no `run()` method. One
//! engine reads every spec the same way:
//!
//! - [`Registry`] holds specs by id, refuses duplicates, and loads user specs
//!   from JSON or `.trongo` next to the built-ins (`data/backends.json`).
//! - [`Detector`] finds each executable and probes its version, login state,
//!   optional flags and models, in parallel, with a timeout per probe. One
//!   hanging CLI never holds up the others.
//! - [`plan`] turns a spec, a [`Detected`] and a [`Turn`] into an
//!   [`Invocation`]: the exact command line, with the prompt on stdin when
//!   it is too big for the arguments.
//! - [`spawn`] starts it.
//! - [`run`] does all of that and turns the CLI's stream into our
//!   `AgentEvent`s through a per-format [`Normalizer`] and a data-driven
//!   [`ToolNameMap`].
//! - With the `acp` feature, `acp` is a client for any Agent Client
//!   Protocol agent, whose permission requests go to our approver.
//! - [`codex_app`] drives `codex app-server` (JSON-RPC threads and turns,
//!   approvals routed to our approver) and [`pi_rpc`] drives `pi --mode rpc`
//!   (its dialogs answered through a `HumanInputGate`), each with explicit
//!   process-lifetime rules ([`driver`]).
//! - [`run_resumable`] continues a stored session only while
//!   [`ResumeGuard`] says it matches the conversation, and reseeds a new
//!   one with the transcript when it does not or the backend rejects it
//!   ([`resume`]).
//! - [`Turn::tools`] hands the backend MCP servers, lowered per backend
//!   ([`mcp`]); with the `mcp` feature, [`mcp::ToolServer`] serves our own
//!   tools to it, each call approved by our approver.
//! - A [`SteerHandle`] pushes more user messages into a running turn on a
//!   backend that keeps an input channel open ([`steer`]).
//!
//! ## Posture
//!
//! There is no TTY, so an interactive approval prompt would hang. Most CLIs
//! have a "don't ask" flag for that, and specs list them under
//! [`Condition::Unattended`]. They are **off by default**: a [`Turn`] is
//! [`Posture::Supervised`] unless the caller says otherwise, and a supervised
//! turn that uses tools is refused for a backend that cannot route approvals
//! back to us.
//!
//! ```
//! use cosmos_llm_backend::{plan, Detected, LaunchError, PlanOptions, Posture, Registry, Turn};
//!
//! let reg = Registry::builtin();
//! let codex = reg.get("codex").unwrap();
//! let found = Detected::assume("codex", "/usr/local/bin/codex");
//!
//! let turn = Turn::new("make the tests pass", "/src/app");
//! let refused = plan(codex, &found, &turn, &PlanOptions::default());
//! assert!(matches!(refused, Err(LaunchError::Refused { .. })));
//!
//! let inv = plan(codex, &found, &turn.posture(Posture::Unattended), &PlanOptions::default()).unwrap();
//! assert!(inv.args.contains(&"--dangerously-bypass-approvals-and-sandbox".to_owned()));
//! ```

#[cfg(feature = "acp")]
pub mod acp;
pub mod codex_app;
pub mod detect;
pub mod driver;
mod exec;
pub mod framer;
#[cfg(feature = "predict")]
pub mod harness;
pub mod jsonrpc;
pub mod launch;
pub mod mcp;
pub mod normalize;
pub mod pi_rpc;
pub mod policy;
pub mod process;
pub mod registry;
pub mod resume;
pub mod run;
pub mod spec;
pub mod steer;
pub mod tool_names;
#[cfg(feature = "trongo")]
pub mod trongo;
pub mod verify;

pub use detect::{
    AuthStatus, DetectOptions, Detected, Detector, Diagnostic, DiagnosticCode, ModelsSource,
};
pub use driver::DriverSettings;
pub use launch::{
    check_posture, plan, Invocation, LaunchError, PlanOptions, Posture, PromptFile, ProtocolTurn,
    Turn,
};
pub use normalize::{for_format, NormalizeOptions, Normalizer};
pub use policy::{GrantKind, PolicyError, ToolGrant, ToolPolicy, ToolPolicySpec};
pub use process::{spawn, BackendProcess, ExitInfo, SpawnError};
pub use registry::{LoadReport, Registry, RegistryError};
pub use resume::{
    run_resumable, Conversation, Invalidation, ResumeGuard, ResumeRecord, ResumeReport, ResumeRun,
    ResumeState, ResumeVerdict,
};
pub use run::{run, run_invocation, BackendError, RunOptions, RunOutcome};
pub use spec::{
    ApprovalRouting, ArgRule, AuthProbe, BackendSet, BackendSpec, CapabilityProbe, Condition,
    McpInjection, ModelListFormat, ModelOption, ModelSource, ProbeMethod, PromptDelivery,
    PromptMethod, ResumeMode, ResumeSpec, StdinFormat, StreamFormat, BACKEND_SET_V,
};
pub use steer::{SteerHandle, SteerRefused, Steering};
pub use tool_names::{ToolNameMap, ToolNameRule};
pub use verify::{PolicyCheck, PolicyVerdict, VerifyOptions};
