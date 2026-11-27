//! Prompt-plan digests, cache-drift attribution and section token blame.
//!
//! [`PromptPlan::digest`] hashes each section's rendered text and the whole
//! rendered prompt. Comparing two digests with [`PlanDigest::diff`] says
//! whether the cached prefix still matches and, when it does not, which
//! sections changed. The whole hash decides hit or miss; section hashes are
//! attribution only.
//!
//! [`PlanDigest::attribute`] splits token counts across sections in
//! proportion to their rendered bytes. It is for diagnosis, not billing.
//!
//! Digest the plan as it is sent, after [`PromptPlan::prepare`].

use std::collections::HashMap;

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::plan::{PromptPlan, PromptSection, SectionKind};

/// Hex digits kept from each sha256.
const HASH_HEX: usize = 16;

fn short_hash(text: &str) -> String {
    let digest = Sha256::digest(text.as_bytes());
    let mut out = String::with_capacity(HASH_HEX);
    for b in digest.iter().take(HASH_HEX / 2) {
        out.push_str(&format!("{b:02x}"));
    }
    out
}

/// The digest of one section.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct SectionDigest {
    /// The section's kind.
    pub kind: SectionKind,
    /// Its label, else its source path.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    /// sha256 of the rendered text, first 16 hex digits.
    pub hash: String,
    /// Rendered size in bytes.
    pub bytes: usize,
}

/// Hashes of a rendered plan: the whole prompt, and each non-empty section in
/// order.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct PlanDigest {
    /// sha256 of [`PromptPlan::render`], first 16 hex digits.
    pub whole: String,
    /// One entry per section that renders to non-empty text. An empty
    /// section is left out rather than hashed as empty, so it appearing or
    /// disappearing counts as a change.
    pub sections: Vec<SectionDigest>,
}

/// Whether the cached prefix still matches the previous prompt.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(tag = "status", rename_all = "snake_case")]
pub enum CacheDrift {
    /// The whole prompt is unchanged.
    Hit,
    /// The prompt differs, or there is nothing to compare with.
    Miss {
        /// Why.
        reason: DriftReason,
        /// The sections that differ, for [`DriftReason::Changed`].
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        changed: Vec<SectionChange>,
    },
}

impl CacheDrift {
    /// A miss on the first prompt of a new session.
    pub fn new_session() -> Self {
        Self::Miss {
            reason: DriftReason::NewSession,
            changed: Vec::new(),
        }
    }

    /// A miss for a resumed session with no stored digest.
    pub fn no_previous() -> Self {
        Self::Miss {
            reason: DriftReason::NoPrevious,
            changed: Vec::new(),
        }
    }

    /// [`PlanDigest::diff`] against `previous`, or [`CacheDrift::no_previous`]
    /// when there is none.
    pub fn between(current: &PlanDigest, previous: Option<&PlanDigest>) -> Self {
        previous.map_or_else(Self::no_previous, |p| current.diff(p))
    }

    /// Whether this is a hit.
    pub fn is_hit(&self) -> bool {
        matches!(self, Self::Hit)
    }
}

/// Why a [`CacheDrift::Miss`] happened.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum DriftReason {
    /// A fresh session: nothing has been cached yet.
    NewSession,
    /// A resumed session whose log holds no digest.
    NoPrevious,
    /// One or more sections were added, removed or changed.
    Changed,
    /// The same sections, in a different order.
    Reordered,
    /// The whole hash changed but no section did. Hashing rendered text makes
    /// this unreachable for digests made by the same code; seeing it means
    /// the digests came from different renderers, or were edited.
    Unattributed,
}

/// A section that differs between two digests.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct SectionChange {
    /// The section's kind.
    pub kind: SectionKind,
    /// Its label, if any.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    /// Its index in the current digest, or in the previous one when removed.
    pub index: usize,
    /// What happened to it.
    pub change: ChangeKind,
}

/// What happened to a section.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum ChangeKind {
    /// New in the current prompt.
    Added,
    /// Gone from the current prompt.
    Removed,
    /// Present in both with different text.
    Changed,
}

type Key<'a> = (SectionKind, Option<&'a str>);

fn key(s: &SectionDigest) -> Key<'_> {
    (s.kind, s.label.as_deref())
}

impl PromptPlan {
    /// Hashes the plan as it will render, in stored order.
    ///
    /// # Examples
    ///
    /// ```rust
    /// use cosmos_llm_context::{PromptPlan, PromptSection, SectionKind};
    ///
    /// let plan = PromptPlan::new()
    ///     .with_section(PromptSection::text(SectionKind::Base, "Base."))
    ///     .with_section(PromptSection::text(SectionKind::Reminder, ""));
    /// let d = plan.digest();
    /// assert_eq!(d.sections.len(), 1);
    /// assert_eq!(d.whole.len(), 16);
    /// assert!(d.diff(&plan.digest()).is_hit());
    /// ```
    pub fn digest(&self) -> PlanDigest {
        PlanDigest {
            whole: short_hash(&self.render()),
            sections: self
                .sections
                .iter()
                .filter_map(|s| {
                    let text = s.rendered();
                    (!text.is_empty()).then(|| SectionDigest {
                        kind: s.kind,
                        label: digest_label(s),
                        hash: short_hash(&text),
                        bytes: text.len(),
                    })
                })
                .collect(),
        }
    }
}

fn digest_label(s: &PromptSection) -> Option<String> {
    s.label
        .clone()
        .or_else(|| s.source.as_ref().map(|p| p.display().to_string()))
}

impl PlanDigest {
    /// Compares this digest with the previous prompt's.
    ///
    /// Sections are matched by kind and label. Within a group of the same
    /// kind and label, sections with an identical hash on both sides are
    /// unchanged; the rest pair up in order as changed, and any left over are
    /// added or removed.
    ///
    /// # Examples
    ///
    /// ```rust
    /// use cosmos_llm_context::{
    ///     CacheDrift, ChangeKind, DriftReason, PromptPlan, PromptSection, SectionKind,
    /// };
    ///
    /// let before = PromptPlan::new()
    ///     .with_section(PromptSection::text(SectionKind::Base, "Base."))
    ///     .with_section(PromptSection::text(SectionKind::Memory, "Likes tabs."));
    /// let after = PromptPlan::new()
    ///     .with_section(PromptSection::text(SectionKind::Base, "Base."))
    ///     .with_section(PromptSection::text(SectionKind::Memory, "Likes spaces."));
    /// let CacheDrift::Miss { reason, changed } = after.digest().diff(&before.digest()) else {
    ///     panic!("expected a miss");
    /// };
    /// assert_eq!(reason, DriftReason::Changed);
    /// assert_eq!(changed.len(), 1);
    /// assert_eq!(changed[0].kind, SectionKind::Memory);
    /// assert_eq!(changed[0].change, ChangeKind::Changed);
    /// ```
    pub fn diff(&self, previous: &PlanDigest) -> CacheDrift {
        if self.whole == previous.whole {
            return CacheDrift::Hit;
        }
        let changed = section_changes(&previous.sections, &self.sections);
        if !changed.is_empty() {
            return CacheDrift::Miss {
                reason: DriftReason::Changed,
                changed,
            };
        }
        let reason = if self.sections == previous.sections {
            DriftReason::Unattributed
        } else {
            DriftReason::Reordered
        };
        CacheDrift::Miss {
            reason,
            changed: Vec::new(),
        }
    }

    /// Splits token counts across the sections in proportion to their bytes.
    ///
    /// Each share is floored, and the remainder goes to the largest section
    /// (the first, on a tie), so each column sums exactly to its total. With
    /// no sections, nothing is attributed. Pass the counts that belong to
    /// the system prompt; the split knows nothing about the messages after
    /// it.
    ///
    /// # Examples
    ///
    /// ```rust
    /// use cosmos_llm_context::{PromptPlan, PromptSection, SectionKind, TokenCounts};
    ///
    /// let plan = PromptPlan::new()
    ///     .with_section(PromptSection::text(SectionKind::Base, "aaaa"))
    ///     .with_section(PromptSection::text(SectionKind::Memory, "bb"));
    /// let blame = plan.digest().attribute(&TokenCounts::input(10));
    /// assert_eq!(blame.sections[0].input, 7); // 6 + the remainder
    /// assert_eq!(blame.sections[1].input, 3);
    /// ```
    pub fn attribute(&self, counts: &TokenCounts) -> TokenBlame {
        let bytes: Vec<u64> = self.sections.iter().map(|s| s.bytes as u64).collect();
        let input = split(counts.input, &bytes);
        let cache_write = split(counts.cache_write, &bytes);
        let cache_read = split(counts.cache_read, &bytes);
        TokenBlame {
            method: BlameMethod::ProportionalBySectionBytes,
            sections: self
                .sections
                .iter()
                .enumerate()
                .map(|(i, s)| SectionTokens {
                    kind: s.kind,
                    label: s.label.clone(),
                    bytes: s.bytes,
                    input: input[i],
                    cache_write: cache_write[i],
                    cache_read: cache_read[i],
                })
                .collect(),
        }
    }
}

fn section_changes(previous: &[SectionDigest], current: &[SectionDigest]) -> Vec<SectionChange> {
    // Group indices by (kind, label), keeping first-appearance order.
    let mut order: Vec<Key<'_>> = Vec::new();
    let mut groups: HashMap<Key<'_>, (Vec<usize>, Vec<usize>)> = HashMap::new();
    for (i, s) in previous.iter().enumerate() {
        let k = key(s);
        groups
            .entry(k)
            .or_insert_with(|| {
                order.push(k);
                Default::default()
            })
            .0
            .push(i);
    }
    for (i, s) in current.iter().enumerate() {
        let k = key(s);
        groups
            .entry(k)
            .or_insert_with(|| {
                order.push(k);
                Default::default()
            })
            .1
            .push(i);
    }

    let mut out = Vec::new();
    for k in order {
        let (mut prev, cur) = groups.remove(&k).unwrap_or_default();
        // Drop sections whose hash is on both sides.
        let mut cur_left = Vec::new();
        for c in cur {
            match prev
                .iter()
                .position(|&p| previous[p].hash == current[c].hash)
            {
                Some(at) => {
                    prev.remove(at);
                }
                None => cur_left.push(c),
            }
        }
        let change = |index: usize, change: ChangeKind| SectionChange {
            kind: k.0,
            label: k.1.map(str::to_owned),
            index,
            change,
        };
        let paired = prev.len().min(cur_left.len());
        out.extend(
            cur_left[..paired]
                .iter()
                .map(|&c| change(c, ChangeKind::Changed)),
        );
        out.extend(
            cur_left[paired..]
                .iter()
                .map(|&c| change(c, ChangeKind::Added)),
        );
        out.extend(
            prev[paired..]
                .iter()
                .map(|&p| change(p, ChangeKind::Removed)),
        );
    }
    out.sort_by_key(|c| (c.change == ChangeKind::Removed, c.index));
    out
}

/// Floors `total * w / sum` for each weight; the remainder goes to the
/// largest weight (the first, on a tie).
fn split(total: u64, weights: &[u64]) -> Vec<u64> {
    let sum: u128 = weights.iter().map(|&w| u128::from(w)).sum();
    if weights.is_empty() {
        return Vec::new();
    }
    let mut out: Vec<u64> = if sum == 0 {
        vec![0; weights.len()]
    } else {
        weights
            .iter()
            .map(|&w| (u128::from(total) * u128::from(w) / sum) as u64)
            .collect()
    };
    let given: u64 = out.iter().sum();
    let largest = weights
        .iter()
        .enumerate()
        .fold(0, |best, (i, &w)| if w > weights[best] { i } else { best });
    out[largest] += total - given;
    out
}

/// Token counts to attribute to prompt sections.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct TokenCounts {
    /// Input (prompt) tokens.
    #[serde(default)]
    pub input: u64,
    /// Tokens written to the provider's cache.
    #[serde(default)]
    pub cache_write: u64,
    /// Tokens read from the provider's cache.
    #[serde(default)]
    pub cache_read: u64,
}

impl TokenCounts {
    /// Input tokens only.
    pub fn input(input: u64) -> Self {
        Self {
            input,
            ..Self::default()
        }
    }

    /// All three counts.
    pub fn new(input: u64, cache_write: u64, cache_read: u64) -> Self {
        Self {
            input,
            cache_write,
            cache_read,
        }
    }
}

/// How a [`TokenBlame`] was computed.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum BlameMethod {
    /// Split in proportion to each section's rendered bytes. An estimate for
    /// diagnosis, not billing truth.
    ProportionalBySectionBytes,
}

/// Token counts split across prompt sections.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct TokenBlame {
    /// How the split was made. Every value is an estimate.
    pub method: BlameMethod,
    /// One entry per section of the digest, in order.
    pub sections: Vec<SectionTokens>,
}

/// One section's share of the tokens.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct SectionTokens {
    /// The section's kind.
    pub kind: SectionKind,
    /// Its label, if any.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    /// Its rendered bytes, the weight of the split.
    pub bytes: usize,
    /// Its share of input tokens.
    pub input: u64,
    /// Its share of cache-write tokens.
    pub cache_write: u64,
    /// Its share of cache-read tokens.
    pub cache_read: u64,
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::plan::{PromptSection, Stability};

    fn plan(texts: &[(SectionKind, &str)]) -> PromptPlan {
        texts.iter().fold(PromptPlan::new(), |p, (k, t)| {
            p.with_section(PromptSection::text(*k, *t))
        })
    }

    fn miss(drift: CacheDrift) -> (DriftReason, Vec<SectionChange>) {
        match drift {
            CacheDrift::Miss { reason, changed } => (reason, changed),
            CacheDrift::Hit => panic!("expected a miss"),
        }
    }

    #[test]
    fn hashes_are_sixteen_hex_and_skip_empty_sections() {
        let p = plan(&[
            (SectionKind::Base, "a"),
            (SectionKind::Reminder, ""),
            (SectionKind::Memory, "b"),
        ]);
        let d = p.digest();
        assert_eq!(d.sections.len(), 2);
        for h in std::iter::once(&d.whole).chain(d.sections.iter().map(|s| &s.hash)) {
            assert_eq!(h.len(), 16);
            assert!(h.chars().all(|c| c.is_ascii_hexdigit()));
        }
        // sha256("a") starts with ca978112ca1bbdca.
        assert_eq!(d.sections[0].hash, "ca978112ca1bbdca");
        assert_eq!(d.sections[0].bytes, 1);
    }

    #[test]
    fn changing_one_section_names_exactly_that_section() {
        let before = plan(&[
            (SectionKind::Base, "base"),
            (SectionKind::Instructions, "run tests"),
            (SectionKind::Environment, "cwd: /a"),
        ]);
        let after = plan(&[
            (SectionKind::Base, "base"),
            (SectionKind::Instructions, "run tests"),
            (SectionKind::Environment, "cwd: /b"),
        ]);
        let (b, a) = (before.digest(), after.digest());
        assert_ne!(a.whole, b.whole);
        assert_eq!(a.sections[0].hash, b.sections[0].hash);
        assert_eq!(a.sections[1].hash, b.sections[1].hash);
        assert_ne!(a.sections[2].hash, b.sections[2].hash);
        let (reason, changed) = miss(a.diff(&b));
        assert_eq!(reason, DriftReason::Changed);
        assert_eq!(
            changed,
            [SectionChange {
                kind: SectionKind::Environment,
                label: None,
                index: 2,
                change: ChangeKind::Changed,
            }]
        );
    }

    #[test]
    fn reordering_within_a_tier_is_reordered_not_changed() {
        let before = plan(&[
            (SectionKind::Memory, "likes tabs"),
            (SectionKind::Skill, "review skill"),
        ]);
        let after = plan(&[
            (SectionKind::Skill, "review skill"),
            (SectionKind::Memory, "likes tabs"),
        ]);
        let (b, a) = (before.digest(), after.digest());
        assert_ne!(a.whole, b.whole);
        let mut hb: Vec<_> = b.sections.iter().map(|s| &s.hash).collect();
        let mut ha: Vec<_> = a.sections.iter().map(|s| &s.hash).collect();
        hb.sort();
        ha.sort();
        assert_eq!(ha, hb);
        assert_eq!(miss(a.diff(&b)), (DriftReason::Reordered, Vec::new()));
    }

    #[test]
    fn added_and_removed_sections_are_named() {
        let before = plan(&[
            (SectionKind::Base, "base"),
            (SectionKind::Memory, "one"),
            (SectionKind::Reminder, "note"),
        ]);
        let after = plan(&[
            (SectionKind::Base, "base"),
            (SectionKind::Memory, "zero"),
            (SectionKind::Memory, "one"),
        ]);
        let (reason, changed) = miss(after.digest().diff(&before.digest()));
        assert_eq!(reason, DriftReason::Changed);
        let summary: Vec<_> = changed
            .iter()
            .map(|c| (c.kind, c.index, c.change))
            .collect();
        assert_eq!(
            summary,
            [
                (SectionKind::Memory, 1, ChangeKind::Added),
                (SectionKind::Reminder, 2, ChangeKind::Removed),
            ]
        );
    }

    #[test]
    fn labels_and_sources_identify_sections() {
        let before = PromptPlan::new()
            .with_section(PromptSection::text(SectionKind::Instructions, "a").with_source("/x"))
            .with_section(PromptSection::text(SectionKind::Instructions, "b").with_source("/y"));
        let after = PromptPlan::new()
            .with_section(PromptSection::text(SectionKind::Instructions, "a").with_source("/x"))
            .with_section(
                PromptSection::text(SectionKind::Instructions, "c")
                    .with_source("/y")
                    .with_label("project"),
            );
        let (_, changed) = miss(after.digest().diff(&before.digest()));
        let summary: Vec<_> = changed
            .iter()
            .map(|c| (c.label.as_deref(), c.change))
            .collect();
        assert_eq!(
            summary,
            [
                (Some("project"), ChangeKind::Added),
                (Some("/y"), ChangeKind::Removed),
            ]
        );
    }

    #[test]
    fn hit_and_missing_previous() {
        let p = plan(&[(SectionKind::Base, "base")]);
        let d = p.digest();
        assert_eq!(d.diff(&d.clone()), CacheDrift::Hit);
        assert_eq!(CacheDrift::between(&d, Some(&d)), CacheDrift::Hit);
        assert_eq!(CacheDrift::between(&d, None), CacheDrift::no_previous());
        let v = serde_json::to_value(CacheDrift::new_session()).unwrap();
        assert_eq!(
            v,
            serde_json::json!({"status": "miss", "reason": "new_session"})
        );
        assert_eq!(
            serde_json::to_value(CacheDrift::Hit).unwrap(),
            serde_json::json!({"status": "hit"})
        );
    }

    #[test]
    fn same_sections_with_a_different_whole_is_unattributed() {
        let d = plan(&[(SectionKind::Base, "base")]).digest();
        let mut forged = d.clone();
        forged.whole = "0000000000000000".into();
        assert_eq!(
            miss(d.diff(&forged)),
            (DriftReason::Unattributed, Vec::new())
        );
    }

    #[test]
    fn precedence_and_stability_count_as_rendered_text() {
        let a = PromptSection::text(SectionKind::Skill, "x");
        let b = a.clone().with_precedence("This wins.");
        let c = a.clone().with_stability(Stability::Turn);
        let h = |s: PromptSection| PromptPlan::new().with_section(s).digest().whole;
        assert_ne!(h(a.clone()), h(b));
        // Stability is metadata, not text: it does not change the hash.
        assert_eq!(h(a), h(c));
    }

    #[test]
    fn blame_sums_exactly_and_the_remainder_goes_to_the_largest() {
        let p = plan(&[
            (SectionKind::Base, "aaa"),
            (SectionKind::Instructions, "bbbbbbb"),
            (SectionKind::Memory, "c"),
        ]);
        let counts = TokenCounts::new(1001, 13, 7);
        let blame = p.digest().attribute(&counts);
        assert_eq!(blame.method, BlameMethod::ProportionalBySectionBytes);
        let col = |f: fn(&SectionTokens) -> u64| blame.sections.iter().map(f).collect::<Vec<_>>();
        // 1001 * 3/11 = 273.0, * 7/11 = 637.0, * 1/11 = 91.0: no remainder.
        assert_eq!(col(|s| s.input), [273, 637, 91]);
        // 13 * 3/11 = 3, * 7/11 = 8, * 1/11 = 1; remainder 1 to the largest.
        assert_eq!(col(|s| s.cache_write), [3, 9, 1]);
        // 7 * 3/11 = 1, * 7/11 = 4, * 1/11 = 0; remainder 2 to the largest.
        assert_eq!(col(|s| s.cache_read), [1, 6, 0]);
        assert_eq!(col(|s| s.input).iter().sum::<u64>(), 1001);
        assert_eq!(col(|s| s.cache_write).iter().sum::<u64>(), 13);
        assert_eq!(col(|s| s.cache_read).iter().sum::<u64>(), 7);
    }

    #[test]
    fn blame_ties_go_to_the_first_and_empty_plans_attribute_nothing() {
        let p = plan(&[(SectionKind::Base, "aa"), (SectionKind::Memory, "bb")]);
        let blame = p.digest().attribute(&TokenCounts::input(5));
        assert_eq!(
            blame.sections.iter().map(|s| s.input).collect::<Vec<_>>(),
            [3, 2]
        );
        assert!(PromptPlan::new()
            .digest()
            .attribute(&TokenCounts::input(5))
            .sections
            .is_empty());
    }
}
