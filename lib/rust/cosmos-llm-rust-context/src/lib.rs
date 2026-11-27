//! # cosmos-llm-context
//!
//! A builder-pattern DSL for constructing structured LLM prompt contexts.
//!
//! Mirrors the Ruby `cosmos-llm-ruby-context` gem. Assemble ordered
//! [`Block`]s and an optional virtual filesystem, then render them for
//! different providers.
//!
//! ## Quick start
//!
//! ```rust
//! use cosmos_llm_context::{ContextBuilder, RenderFormat};
//!
//! let ctx = ContextBuilder::new()
//!     .block("system", "You are a helpful assistant", Default::default())
//!     .block("user", "What is Rust?", Default::default())
//!     .render(RenderFormat::Default);
//!
//! assert!(ctx.contains("You are a helpful assistant"));
//! ```

pub mod block;
pub mod builder;
pub mod catalog;
pub mod digest;
pub mod environment;
pub mod error;
pub mod instructions;
pub mod plan;
pub mod renderers;
pub mod rule_pack;
pub mod signal;
#[cfg(feature = "trongo")]
pub mod trongo;

pub use block::Block;
pub use builder::ContextBuilder;
pub use catalog::{
    BodyRef, BodySource, Catalog, CatalogEntry, CatalogError, CatalogLowering, InlineBodies,
    CATALOG_FETCH_TOOL, DEFAULT_INLINE_CAP_BYTES,
};
pub use digest::{
    BlameMethod, CacheDrift, ChangeKind, DriftReason, PlanDigest, SectionChange, SectionDigest,
    SectionTokens, TokenBlame, TokenCounts,
};
pub use environment::{probe_environment, EnvironmentFacts, GitFacts, ProbeOptions};
pub use error::ContextError;
pub use instructions::{
    find_git_root, load_dir_instructions, load_instructions, FileOrigin, InstructionOptions,
    Instructions, LoadedFile,
};
pub use plan::{
    CacheHint, PlanError, Position, ProfilePredicate, PromptBlock, PromptPlan, PromptSection,
    RunProfile, SectionKind, Stability,
};
pub use renderers::RenderFormat;
pub use rule_pack::{
    is_valid_slug, CheckRef, ResolvedRules, RuleError, RuleMode, RulePack, RuleRequest, RuleSet,
    DEFAULT_RULE_PRECEDENCE, RULE_PACK_LABEL,
};
pub use signal::{
    user_authored_text, Detector, IntentSignal, LatchUpdate, SectionKey, SignalError, SignalLatch,
    Speaker, Utterance,
};
