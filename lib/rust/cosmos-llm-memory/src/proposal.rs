//! Memory entries as `cosmos_llm_evaluate::proposal::Proposal`s.
//!
//! Some writers should not write memory directly. A rule distilled from
//! feedback ends up in the self-check rubric at the tail of every prompt, so
//! a bad one costs every later reply. Such writers hand out proposals
//! instead: [`entry_proposal`] wraps a whole entry file as a `replace`
//! patch on a [`ProposalTarget::Memory`] target, a
//! `cosmos_llm_evaluate::proposal::ReviewPolicy` (a person, a trusted
//! source, or an eval delta) decides, and [`apply_proposal`] writes the
//! approved ones.

use std::time::SystemTime;

use cosmos_llm_evaluate::proposal::{Patch, Proposal, ProposalError, ProposalTarget};

use crate::entry::MemoryEntry;
use crate::error::MemoryError;
use crate::store::MemoryStore;

/// A pending proposal to write `entry`: target `memory` with the entry's
/// id, and a `replace` patch holding the entry's `<id>.md` text.
///
/// The text has no `updated_at` unless the entry has one, so the
/// content-derived proposal id is the same each time the same entry is
/// proposed.
pub fn entry_proposal(entry: &MemoryEntry, rationale: impl Into<String>) -> Proposal {
    Proposal::new(
        ProposalTarget::Memory {
            id: entry.id.clone(),
        },
        Patch::Replace {
            text: entry.to_markdown(),
        },
        rationale,
    )
}

/// Why a proposal could not be written to memory.
#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum ApplyError {
    /// The proposal targets something other than a memory entry.
    #[error("proposal {0} does not target a memory entry")]
    WrongTarget(String),
    /// The proposal was rejected, is not approved, or carries demos.
    #[error(transparent)]
    Proposal(#[from] ProposalError),
    /// The patched text is not a valid entry file.
    #[error("proposal {id}: {reason}")]
    Unreadable {
        /// The proposal.
        id: String,
        /// Why the text was refused.
        reason: String,
    },
    /// The store failed.
    #[error(transparent)]
    Store(#[from] MemoryError),
}

/// What [`apply_proposal`] did.
#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub struct Applied {
    /// The entry, as it now stands.
    pub entry: MemoryEntry,
    /// Whether anything was written. `false` when the entry already carried
    /// this proposal's `Proposal:` line.
    pub written: bool,
}

/// Writes an approved memory proposal to `store` as an active entry, and
/// marks the proposal applied.
///
/// The patch applies to the entry's current `<id>.md` text (empty when
/// there is none), through `Proposal::apply_text`, which adds the
/// provenance lines (`Source feedback: …`, `Proposal: …`) under the body.
/// Applying the same proposal again writes nothing, and in particular does
/// not turn back on an entry someone has since unlinked from the index.
///
/// # Errors
///
/// [`ApplyError`] when the proposal does not target memory, is not
/// approved, does not yield a valid entry, or the store fails.
pub fn apply_proposal<S>(store: &mut S, proposal: &mut Proposal) -> Result<Applied, ApplyError>
where
    S: MemoryStore + ?Sized,
{
    let ProposalTarget::Memory { id } = &proposal.target else {
        return Err(ApplyError::WrongTarget(proposal.id.clone()));
    };
    let id = id.clone();
    let existing = store.get(&id)?;
    let current = existing
        .as_ref()
        .map(MemoryEntry::to_markdown)
        .unwrap_or_default();
    let text = proposal.apply_text(&current)?;
    if let Some(entry) = existing.filter(|_| text == current) {
        return Ok(Applied {
            entry,
            written: false,
        });
    }
    let entry = MemoryEntry::from_markdown(&id, &text)
        .map_err(|reason| ApplyError::Unreadable {
            id: proposal.id.clone(),
            reason,
        })?
        .touched(SystemTime::now());
    store.put(&entry, true)?;
    Ok(Applied {
        entry,
        written: true,
    })
}
