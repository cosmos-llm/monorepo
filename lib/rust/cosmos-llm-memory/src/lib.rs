//! # cosmos-llm-memory
//!
//! Facts that persist across conversations, kept as markdown files a user
//! can read and edit.
//!
//! - A [`MemoryEntry`] is one fact: a name, a one-line description, a
//!   [`MemoryKind`] (`profile`, `user`, `feedback`, `project`, `reference`,
//!   `rule`), an optional [`MemorySource`], and a markdown body. On disk it is
//!   `<id>.md` with front matter.
//! - `MEMORY.md` is the index, and the index is the on/off switch: only
//!   entries linked from it (`- [Name](id.md) — description`) are rendered.
//!   Deleting the line turns a fact off and keeps its file. [`MemoryIndex`]
//!   is the parsed list of active ids.
//! - [`MemoryStore`] is the storage trait. [`MarkdownStore`] implements it
//!   over a directory ([`DirStore`]) or the virtual filesystem
//!   ([`VfsStore`]), in the same layout Claude Code memory folders use.
//! - [`MemoryStore::render`] turns active memory into a
//!   `cosmos_llm_context::PromptSection` of kind `memory` and stability
//!   `conversation`.
//! - [`rubric_from_snapshot`] lowers the active `rule` entries into a
//!   `cosmos_llm_evaluate::rubric::Rubric`, and [`rubric_section`] renders
//!   it as a tail `rule_pack` section asking the model for a self-check
//!   scorecard, which `cosmos_llm_evaluate::rubric::check` then audits.
//! - [`MemoryConfig`] reads memory by default and does not let extractors
//!   write it unless `write` is turned on.
//! - With the default `extract` feature, `extract::Extractor` proposes (or
//!   writes) entries from a chat turn through a `cosmos-llm-predict`
//!   signature, with a cap, de-duplication, and a turn key recorded only
//!   after success.
//! - With `extract`, `distill::RuleDistiller` turns feedback notes into
//!   `rule` drafts (a heuristic pass that always runs, and a model pass that
//!   generalizes) and hands them out as
//!   `cosmos_llm_evaluate::proposal::Proposal`s, never as writes.
//!   [`apply_proposal`] writes an approved one.
//! - [`connector`] reads connected tools (MCP servers) under a budget:
//!   only read-only tools, arguments synthesized from their schemas, ranked
//!   by keywords, and a report of what it did not reach. With `extract`,
//!   `connector::ConnectorMemory` extracts entries from what it read.
//!
//! ```
//! use cosmos_llm_memory::{MemoryEntry, MemoryKind, MemoryStore, RenderOptions, VfsStore};
//!
//! let mut store = VfsStore::in_memory("memory");
//! store.merge_profile(&[("Role", "designer"), ("Domain", "fintech")]).unwrap();
//! store.merge_profile(&[("role", "engineer")]).unwrap();
//! store
//!     .put(&MemoryEntry::new(MemoryKind::Rule, "No lorem ipsum", "Check: no placeholder text."), true)
//!     .unwrap();
//!
//! let text = store.render(&RenderOptions::default()).unwrap().unwrap().rendered();
//! assert_eq!(text.lines().collect::<Vec<_>>(), [
//!     "### Profile",
//!     "- Role: engineer",
//!     "- Domain: fintech",
//!     "",
//!     "### Verified rules",
//!     "- **No lorem ipsum** — (no description)",
//!     "  Check: no placeholder text.",
//! ]);
//! ```

#![warn(missing_docs)]

pub mod connector;
#[cfg(feature = "extract")]
pub mod distill;
mod entry;
mod error;
#[cfg(feature = "extract")]
pub mod extract;
mod frontmatter;
mod index;
mod profile;
mod proposal;
mod render;
mod rubric;
mod store;
#[cfg(feature = "trongo")]
pub mod trongo;

pub use entry::{
    mint_id, valid_id, MemoryEntry, MemoryKind, MemorySource, INDEX_FILE, MAX_ID_LEN, MAX_SLUG_LEN,
};
pub use error::MemoryError;
pub use index::{MemoryIndex, DEFAULT_INDEX};
pub use profile::{empty_profile, merge_profile, profile_fields, PROFILE_ID};
pub use proposal::{apply_proposal, entry_proposal, Applied, ApplyError};
pub use render::{render_section, render_text, RenderOptions, SECTION_LABEL};
pub use rubric::{rubric_from_snapshot, rubric_section, RUBRIC_LABEL};
pub use store::{
    DirFiles, DirStore, FileSet, MarkdownStore, MemoryConfig, MemorySnapshot, MemoryStore,
    VfsFiles, VfsStore, CONFIG_FILE,
};
