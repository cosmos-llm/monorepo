//! Memory from connected tools, read under a budget.
//!
//! A connector is a set of tools a user has hooked up, usually an MCP
//! server (a tracker, a chat workspace, a drive). Reading a little from each
//! tells an assistant what the user works on before they say it. This
//! module decides what to read and reads it, in three pure steps and one
//! that calls out:
//!
//! 1. [`ConnectorTool`] is a tool as data, lowered from an MCP `tools/list`
//!    entry by [`ConnectorTool::from_mcp`]. Only tools with MCP's
//!    `readOnlyHint: true` are ever called; a tool without the hint is
//!    skipped, not trusted.
//! 2. [`ToolArgSynth::from_schema`] fills a tool's arguments from its JSON
//!    Schema and the caller's [`ArgHints`], or skips the tool when a
//!    required field (an id, say) cannot be guessed.
//! 3. [`plan`] ranks the eligible tools by keywords ([`score`]; −25 for each
//!    required id-like field) and lays out the calls under an
//!    [`ExploreBudget`]: servers, reads per server, reads per tool.
//! 4. [`Explore::run`] makes the calls through [`Connector`]s, drops meta
//!    lines ("found 12 items") and off-domain sources, cuts each source to
//!    `chars_per_source`, stops at `chars_total`, and returns an
//!    [`ExploreReport`] that says which tools it did not reach and why.
//!
//! With the `extract` feature, `ConnectorMemory` hands the report's sources
//! to an extraction signature and proposes (or writes) entries with source
//! `connector`.
//!
//! The text tools return is untrusted. The report keeps it verbatim; the
//! extraction prompt fences it and says to treat it as data.

mod explore;
#[cfg(feature = "extract")]
mod memory;
mod synth;

pub use explore::{
    call_result_text, is_meta_line, plan, score, BoxFuture, Connector, ConnectorTool, Explore,
    ExploreBudget, ExplorePlan, ExploreReport, ExploreSource, FailedCall, PlannedCall, SkipCause,
    SkippedTool, Unreached, UnreachedReason, DEFAULT_KEYWORDS, EXPLORE_REPORT_V, ID_PENALTY,
};
#[cfg(feature = "extract")]
pub use memory::{
    signature as memory_signature, ConnectorAttempt, ConnectorMemory, CONNECTOR_INSTRUCTIONS,
    DEFAULT_CONNECTOR_KINDS,
};
pub use synth::{ArgHints, Synthesized, ToolArgSynth, DEFAULT_LIMIT};
