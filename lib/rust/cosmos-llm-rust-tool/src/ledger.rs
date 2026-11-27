//! Per-request usage, kept next to the run's aggregate.
//!
//! A run's [`TokenUsage`] is one number. That hides two things a caller often
//! needs: what the *first* request of a turn cost (later requests are
//! saturated by within-turn prefix caching, which masks a resume win), and
//! whether the per-request figures actually add up to the total. The
//! [`UsageLedger`] keeps every request's [`Usage`], with its provenance, and
//! says whether the sum reconciles.
//!
//! # Inherited usage
//!
//! A subagent's requests can be folded into its parent's ledger with
//! [`UsageLedger::inherit`]. They are marked `inherited: true` and left out
//! of [`UsageLedger::total`], so the parent's own total never double counts a
//! child. [`UsageLedger::total_with_inherited`] gives the combined figure.

use cosmos_llm::Usage;
use serde::{Deserialize, Serialize};

use crate::agent::TokenUsage;

/// One provider request and what it reported.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct LedgerEntry {
    /// The provider's response id when the client exposes one, otherwise the
    /// turn number as a string. Inherited entries are prefixed with the
    /// subagent they came from.
    pub request_id: String,
    /// The loop turn the request was made in (1-based).
    pub turn: u32,
    /// The usage the provider reported, provenance included. `None` when the
    /// response carried no usage block at all.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub usage: Option<Usage>,
    /// Rolled up from a subagent: shown, but not part of the owner's total.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub inherited: bool,
}

impl LedgerEntry {
    /// An entry the owner made itself.
    pub fn new(request_id: impl Into<String>, turn: u32, usage: Option<Usage>) -> Self {
        Self {
            request_id: request_id.into(),
            turn,
            usage,
            inherited: false,
        }
    }

    /// This entry's usage as a one-step [`TokenUsage`]; zero counts when the
    /// provider reported none.
    pub fn token_usage(&self) -> TokenUsage {
        let mut usage = self
            .usage
            .as_ref()
            .map(TokenUsage::from_usage)
            .unwrap_or_default();
        usage.steps = 1;
        usage
    }
}

/// Every request of a run, the aggregate the run reported, and whether they
/// agree.
///
/// # Examples
///
/// ```rust
/// use cosmos_llm::Usage;
/// use cosmos_llm_tool::UsageLedger;
///
/// let mut ledger = UsageLedger::new();
/// ledger.record(None, 1, Some(Usage::from_tokens(100, 10)));
/// ledger.record(Some("resp_2".into()), 2, Some(Usage::from_tokens(120, 5)));
/// let aggregate = ledger.total();
/// ledger.close(aggregate);
///
/// assert_eq!(ledger.first().unwrap().request_id, "1");
/// assert_eq!(ledger.total().prompt_tokens, 220);
/// assert_eq!(ledger.reconciles, Some(true));
/// ```
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
#[non_exhaustive]
pub struct UsageLedger {
    /// Requests in the order they were made; inherited ones where they were
    /// folded in.
    pub requests: Vec<LedgerEntry>,
    /// The total the run reported for its own requests, when it has one.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub aggregate: Option<TokenUsage>,
    /// Whether the own requests sum to `aggregate`: `Some(false)` is a
    /// mismatch, `None` means it cannot be known (no aggregate, or a request
    /// without a usage block).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reconciles: Option<bool>,
}

impl UsageLedger {
    /// An empty ledger.
    pub fn new() -> Self {
        Self::default()
    }

    /// Records one request. Without a response id, the turn number stands in.
    pub fn record(&mut self, request_id: Option<String>, turn: u32, usage: Option<Usage>) {
        let id = request_id.unwrap_or_else(|| turn.to_string());
        self.requests.push(LedgerEntry::new(id, turn, usage));
    }

    /// The owner's first request, which within-turn caching has not yet
    /// warmed.
    pub fn first(&self) -> Option<&LedgerEntry> {
        self.own().next()
    }

    /// The owner's own requests, summed. Inherited entries are excluded.
    pub fn total(&self) -> TokenUsage {
        sum(self.own())
    }

    /// What subagents used, summed.
    pub fn inherited(&self) -> TokenUsage {
        sum(self.requests.iter().filter(|e| e.inherited))
    }

    /// Own and inherited requests together.
    pub fn total_with_inherited(&self) -> TokenUsage {
        sum(self.requests.iter())
    }

    /// Folds a subagent's ledger in. Every one of its entries, its own and
    /// those it inherited, is marked inherited here and its id prefixed with
    /// `prefix`.
    pub fn inherit(&mut self, prefix: &str, child: &UsageLedger) {
        for entry in &child.requests {
            let mut entry = entry.clone();
            entry.request_id = format!("{prefix}{}", entry.request_id);
            entry.inherited = true;
            self.requests.push(entry);
        }
    }

    /// Appends the requests of a later run by the same owner. The aggregate
    /// is cleared: [`UsageLedger::close`] it again with the new total.
    pub fn append(&mut self, other: UsageLedger) {
        self.requests.extend(other.requests);
        self.aggregate = None;
        self.reconciles = None;
    }

    /// Sets the aggregate the owner reported and checks it against the sum.
    pub fn close(&mut self, aggregate: TokenUsage) {
        self.aggregate = Some(aggregate);
        self.reconciles = self.reconcile();
    }

    /// Whether the own requests sum to the aggregate. See
    /// [`UsageLedger::reconciles`].
    pub fn reconcile(&self) -> Option<bool> {
        let aggregate = self.aggregate.as_ref()?;
        if self.own().any(|e| e.usage.is_none()) {
            return None;
        }
        Some(same_counts(&self.total(), aggregate))
    }

    fn own(&self) -> impl Iterator<Item = &LedgerEntry> {
        self.requests.iter().filter(|e| !e.inherited)
    }
}

fn sum<'a>(entries: impl Iterator<Item = &'a LedgerEntry>) -> TokenUsage {
    let mut total = TokenUsage::default();
    for e in entries {
        total.add(&e.token_usage());
    }
    total
}

/// Token counts and cost agree. Steps are not compared: a step that reported
/// no usage still counts as one.
fn same_counts(a: &TokenUsage, b: &TokenUsage) -> bool {
    let cost = match (a.cost, b.cost) {
        (None, None) => true,
        (Some(x), Some(y)) => (x - y).abs() <= 1e-9 * x.abs().max(y.abs()).max(1.0),
        _ => false,
    };
    cost && a.prompt_tokens == b.prompt_tokens
        && a.completion_tokens == b.completion_tokens
        && a.total_tokens == b.total_tokens
        && a.cache_read_tokens == b.cache_read_tokens
        && a.cache_write_tokens == b.cache_write_tokens
        && a.reasoning_tokens == b.reasoning_tokens
}

#[cfg(test)]
mod tests {
    use super::*;
    use cosmos_llm::{CostStatus, UnpricedReason};

    fn two_requests() -> UsageLedger {
        let mut ledger = UsageLedger::new();
        ledger.record(Some("a".into()), 1, Some(Usage::from_tokens(100, 10)));
        ledger.record(Some("b".into()), 2, Some(Usage::from_tokens(150, 5)));
        ledger
    }

    #[test]
    fn a_matching_aggregate_reconciles() {
        let mut ledger = two_requests();
        let total = ledger.total();
        ledger.close(total);
        assert_eq!(ledger.reconciles, Some(true));
        assert_eq!(ledger.first().unwrap().request_id, "a");
        assert_eq!(ledger.total().prompt_tokens, 250);
        assert_eq!(ledger.total().steps, 2);
    }

    #[test]
    fn a_sum_that_differs_from_the_aggregate_does_not_reconcile() {
        let mut ledger = two_requests();
        let mut aggregate = ledger.total();
        aggregate.prompt_tokens += 1;
        ledger.close(aggregate);
        assert_eq!(ledger.reconciles, Some(false));
    }

    #[test]
    fn a_request_without_usage_makes_reconciliation_unknown() {
        let mut ledger = two_requests();
        ledger.record(None, 3, None);
        assert_eq!(ledger.requests[2].request_id, "3");
        let total = ledger.total();
        ledger.close(total);
        assert_eq!(ledger.reconciles, None);
    }

    #[test]
    fn no_aggregate_means_unknown() {
        assert_eq!(two_requests().reconcile(), None);
    }

    #[test]
    fn inherited_usage_is_shown_but_not_in_the_owners_total() {
        let mut parent = two_requests();
        let mut child = UsageLedger::new();
        child.record(None, 1, Some(Usage::from_tokens(40, 4)));
        parent.inherit("task_1/", &child);

        assert_eq!(parent.total().prompt_tokens, 250);
        assert_eq!(parent.inherited().prompt_tokens, 40);
        assert_eq!(parent.total_with_inherited().prompt_tokens, 290);
        let entry = parent.requests.last().unwrap();
        assert!(entry.inherited);
        assert_eq!(entry.request_id, "task_1/1");

        // Reconciliation is against the owner's own aggregate only.
        parent.close(two_requests().total());
        assert_eq!(parent.reconciles, Some(true));
    }

    #[test]
    fn an_unpriced_request_makes_the_total_partial() {
        let mut ledger = UsageLedger::new();
        ledger.record(None, 1, Some(Usage::from_tokens(1, 1).with_cost(0.1)));
        ledger.record(None, 2, Some(Usage::from_tokens(1, 1)));
        let total = ledger.total();
        assert_eq!(total.cost, Some(0.1));
        assert_eq!(
            total.cost_status,
            Some(CostStatus::Unpriced {
                reason: UnpricedReason::Partial
            })
        );
    }
}
