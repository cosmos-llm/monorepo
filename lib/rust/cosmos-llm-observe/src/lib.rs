//! # cosmos-llm-observe
//!
//! Redaction for anything that leaves the process as a log, trace or export:
//!
//! - [`Redactor`] replaces secrets and PII in text with `[REDACTED:<kind>]`
//!   placeholders, using ordered rules from a data file ([`RuleSet`]). It
//!   reports per-kind counts for audit, and redacting twice changes nothing.
//! - [`PayloadPolicy`] decides, per tool name, whether a tool's input and
//!   output pass, are masked, or are dropped. The default is to drop, and
//!   dropped payloads never echo the tool's name.
//! - With the `agent` feature, [`events::EventRedactor`] applies both to
//!   `cosmos_llm_tool::AgentEvent`s.
//! - [`export`] sends redacted batches to [`Exporter`]s ([`JsonlExporter`],
//!   [`MemoryExporter`], a network-free Langfuse mapping) with stable event
//!   ids, and migrates between mappings with [`Shadow`]. [`Feedback`] turns
//!   a user rating into a score. With `agent`, `trace::TraceBuilder` builds
//!   batches from a run's events and `transcript` writes a readable JSONL
//!   transcript.
//! - [`record`] turns a finished run into an [`EvalRecord`](record::EvalRecord)
//!   for a devset: masked inputs and outputs, bodies as content-addressed
//!   [`ObjectRef`](objects::ObjectRef)s frozen in an
//!   [`ObjectStore`](objects::ObjectStore), and a list of what is missing.
//!   With `agent`, `recorder::EvalRecorder` builds one from a run's events.
//! - [`crystallize`] compresses a successful run into a capped, masked
//!   [`SourcePacket`](crystallize::SourcePacket) for a proposal pipeline.
//!
//! ## Redacting text
//!
//! ```
//! use cosmos_llm_observe::Redactor;
//!
//! let r = Redactor::builtin();
//! let (text, counts) = r.redact(
//!     "token=ghp_0123456789abcdefghijklmnopqrstuvwxyzAB; card 4111 1111 1111 1111",
//! );
//! assert_eq!(text, "token=[REDACTED:github]; card [REDACTED:card]");
//! assert_eq!(counts["github"], 1);
//! assert_eq!(counts["card"], 1);
//! ```
//!
//! Rules run in file order, so specific shapes come first: a Langfuse key
//! (`sk-lf-...`) is reported as `langfuse`, not as a generic `sk-` key.
//! Card numbers must pass a Luhn check. The rules are lexical; they find
//! well-shaped tokens, not names, addresses or secrets with no fixed form.
//!
//! ## The rules file
//!
//! The built-in rules are `data/redaction_rules.json` (and an equivalent
//! `data/redaction_rules.trongo`), compiled in with `include_str!`. The file
//! is plain data meant to be shared with the Ruby gem, and
//! `tests/fixtures/redaction.json` holds sample inputs and expected outputs
//! that both implementations can run. Load your own rules with
//! [`Redactor::new`].
//!
//! ## Tool payloads
//!
//! ```
//! use cosmos_llm_observe::{Direction, PayloadAction, PayloadPolicy, Redactor};
//! use serde_json::json;
//!
//! let policy = PayloadPolicy::builtin().with_tool("calculator", PayloadAction::Pass);
//! let r = Redactor::builtin();
//!
//! let (v, _) = policy.redact_value(&r, "mcp__crm__find", Direction::Input, &json!({"q": "x"}));
//! assert_eq!(v, json!("[REDACTED:tool_input:mcp]"));
//! ```

pub mod crystallize;
pub mod export;
pub mod feedback;
pub mod objects;
pub mod payload;
pub mod record;
pub mod redactor;
pub mod rules;
#[cfg(feature = "trongo")]
pub mod trongo;

#[cfg(feature = "agent")]
pub mod events;
#[cfg(feature = "agent")]
pub mod recorder;
#[cfg(feature = "agent")]
pub mod trace;
#[cfg(feature = "agent")]
pub mod transcript;

pub use export::{
    event_id, Delivery, DeliveryState, DropReason, ExportBatch, ExportHub, Exporter, JsonlExporter,
    MemoryExporter, ObservationKind, Shadow, ShadowMode, ShadowOutcome, TraceEvent,
};
pub use feedback::{Feedback, FeedbackLabel, Verdict};

pub use payload::{
    tool_family, tool_placeholder, Direction, PayloadAction, PayloadPolicy, TOOL_FAMILIES,
};
pub use redactor::{placeholder, RedactionCounts, Redactor, Rule, RuleError, PLACEHOLDER_PREFIX};
pub use rules::{Boundary, RuleSet, RuleSpec, Validator, RULE_SET_V};
