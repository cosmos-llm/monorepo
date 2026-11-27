//! Rule packs (1104): reusable rule fragments any skill or profile can ask
//! for, resolved by set algebra and lowered into one prompt section.
//!
//! A [`RulePack`] is a named piece of prompt text (`typography`,
//! `accessibility`, `no-placeholder-copy`) that is independent of any one
//! skill. A [`RuleRequest`] says which packs a run wants, and
//! [`RuleSet::resolve`] computes
//!
//! ```text
//! (requires ∪ applies ∪ invariants) − exemptions
//! ```
//!
//! deduplicated in that order. Slugs match `^[a-z0-9][a-z0-9-]*$` after
//! trimming and lowercasing. Packs come from the set's in-memory list first,
//! then from `<root>/<slug>.md` in each root, in order; the first found wins.
//!
//! Two modes:
//!
//! - [`RuleMode::Lenient`] for runtime: a pack that does not exist yet, or a
//!   malformed slug, is reported in [`ResolvedRules`] and the run goes on.
//! - [`RuleMode::Strict`] for a repository lint (`cargo xtask`, CI): any
//!   missing slug not listed in [`RuleSet::future`], or any malformed slug,
//!   is a [`RuleError`] naming every one of them.
//!
//! These are prompt fragments, not machine checks. A pack can point at
//! checks by id ([`CheckRef`], for example a `cosmos-llm-evaluate` lint pack),
//! but nothing here runs them.
//!
//! # Examples
//!
//! ```rust
//! use cosmos_llm_context::{RuleMode, RulePack, RuleRequest, RuleSet};
//!
//! let set = RuleSet::new()
//!     .with_pack(RulePack::new("typography", "Use a modular scale."))
//!     .with_pack(RulePack::new("contrast", "Keep text at 4.5:1."));
//! let req = RuleRequest::new()
//!     .requires(["typography", "contrast"])
//!     .exempt(["contrast"]);
//! let resolved = set.resolve(&req, RuleMode::Lenient).unwrap();
//! assert_eq!(resolved.slugs(), ["typography"]);
//! assert!(resolved.to_section().unwrap().rendered().contains("### typography"));
//! ```

use std::collections::BTreeSet;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use crate::plan::{PromptSection, SectionKind};

/// The precedence sentence a resolved rule section carries by default.
pub const DEFAULT_RULE_PRECEDENCE: &str = "These rules apply to all work below. Where a skill \
     or project instruction sets a specific value, that value wins; these rules still apply to \
     everything it does not override.";

/// The label of the section [`ResolvedRules::to_section`] builds.
pub const RULE_PACK_LABEL: &str = "rule-packs";

/// A machine check attached to a pack, by id. The receiver looks it up.
#[derive(Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[non_exhaustive]
pub struct CheckRef {
    /// The check's id, for example a lint pack name or `pack/rule`.
    pub id: String,
}

impl CheckRef {
    /// A check reference.
    pub fn new(id: impl Into<String>) -> Self {
        Self { id: id.into() }
    }
}

/// One rule fragment.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct RulePack {
    /// Its name: `^[a-z0-9][a-z0-9-]*$`.
    pub slug: String,
    /// The rules, as markdown.
    pub body: String,
    /// Machine checks for some of these rules.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub checks: Vec<CheckRef>,
    /// The file it was read from, if any.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source: Option<PathBuf>,
}

impl RulePack {
    /// A pack with a slug and a body.
    pub fn new(slug: impl Into<String>, body: impl Into<String>) -> Self {
        Self {
            slug: slug.into(),
            body: body.into(),
            checks: Vec::new(),
            source: None,
        }
    }

    /// Adds a check reference.
    #[must_use]
    pub fn with_check(mut self, check: CheckRef) -> Self {
        self.checks.push(check);
        self
    }

    /// Parses a pack file: an optional frontmatter block whose `checks` key
    /// (`[a, b]` or a `- a` list) gives check ids, then the body. Other
    /// frontmatter keys are ignored.
    ///
    /// # Examples
    ///
    /// ```rust
    /// use cosmos_llm_context::{CheckRef, RulePack};
    ///
    /// let p = RulePack::parse("slop", "---\nchecks: [anti-slop/p0]\n---\nNo emoji icons.\n");
    /// assert_eq!(p.checks, [CheckRef::new("anti-slop/p0")]);
    /// assert_eq!(p.body, "No emoji icons.");
    /// ```
    pub fn parse(slug: impl Into<String>, text: &str) -> Self {
        let (checks, body) = split_frontmatter(text);
        let mut pack = Self::new(slug, body.trim());
        pack.checks = checks.into_iter().map(CheckRef::new).collect();
        pack
    }
}

/// Splits off a leading `---` block and returns its `checks` and the body.
fn split_frontmatter(text: &str) -> (Vec<String>, &str) {
    let text = text.strip_prefix('\u{feff}').unwrap_or(text);
    let Some(rest) = text
        .strip_prefix("---\n")
        .or_else(|| text.strip_prefix("---\r\n"))
    else {
        return (Vec::new(), text);
    };
    let mut fm = Vec::new();
    let mut offset = 0;
    let mut body = None;
    for line in rest.split_inclusive('\n') {
        offset += line.len();
        if line.trim_end() == "---" {
            body = Some(&rest[offset..]);
            break;
        }
        fm.push(line.trim_end());
    }
    let Some(body) = body else {
        return (Vec::new(), text);
    };
    let mut checks = Vec::new();
    let mut in_list = false;
    for line in fm {
        if in_list {
            if let Some(item) = line.trim().strip_prefix("- ") {
                checks.push(unquote(item));
                continue;
            }
            in_list = false;
        }
        let Some((key, value)) = line.split_once(':') else {
            continue;
        };
        if key.trim() != "checks" {
            continue;
        }
        let value = value.trim();
        if value.is_empty() {
            in_list = true;
        } else {
            let inner = value
                .strip_prefix('[')
                .and_then(|v| v.strip_suffix(']'))
                .unwrap_or(value);
            checks.extend(inner.split(',').map(unquote).filter(|s| !s.is_empty()));
        }
    }
    (checks, body)
}

fn unquote(s: &str) -> String {
    s.trim().trim_matches(['"', '\'']).to_owned()
}

/// Whether `slug` is a valid pack name.
pub fn is_valid_slug(slug: &str) -> bool {
    let mut chars = slug.chars();
    chars
        .next()
        .is_some_and(|c| c.is_ascii_lowercase() || c.is_ascii_digit())
        && chars.all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-')
}

/// Which packs a run wants.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct RuleRequest {
    /// Asked for by the skill in use.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub requires: Vec<String>,
    /// Applied by the design system, brand or profile.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub applies: Vec<String>,
    /// Always on for this kind of run, whatever the skill says.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub invariants: Vec<String>,
    /// Removed from all of the above.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub exemptions: Vec<String>,
}

fn strings<I, S>(items: I) -> impl Iterator<Item = String>
where
    I: IntoIterator<Item = S>,
    S: Into<String>,
{
    items.into_iter().map(Into::into)
}

impl RuleRequest {
    /// An empty request.
    pub fn new() -> Self {
        Self::default()
    }

    /// Adds slugs the skill requires.
    #[must_use]
    pub fn requires<I: IntoIterator<Item = S>, S: Into<String>>(mut self, slugs: I) -> Self {
        self.requires.extend(strings(slugs));
        self
    }

    /// Adds slugs the design system or profile applies.
    #[must_use]
    pub fn applies<I: IntoIterator<Item = S>, S: Into<String>>(mut self, slugs: I) -> Self {
        self.applies.extend(strings(slugs));
        self
    }

    /// Adds runtime invariants.
    #[must_use]
    pub fn invariants<I: IntoIterator<Item = S>, S: Into<String>>(mut self, slugs: I) -> Self {
        self.invariants.extend(strings(slugs));
        self
    }

    /// Adds exemptions.
    #[must_use]
    pub fn exempt<I: IntoIterator<Item = S>, S: Into<String>>(mut self, slugs: I) -> Self {
        self.exemptions.extend(strings(slugs));
        self
    }

    /// The wanted slugs, normalised: `(requires ∪ applies ∪ invariants) −
    /// exemptions`, first occurrence kept, plus the entries that are not
    /// valid slugs (from any list, in order, deduplicated).
    fn wanted(&self) -> (Vec<String>, Vec<String>, Vec<String>) {
        let mut invalid = Vec::new();
        let mut norm = |raw: &String| {
            let slug = raw.trim().to_ascii_lowercase();
            if is_valid_slug(&slug) {
                Some(slug)
            } else {
                if !invalid.contains(raw) {
                    invalid.push(raw.clone());
                }
                None
            }
        };
        let exempt: BTreeSet<String> = self.exemptions.iter().filter_map(&mut norm).collect();
        let mut seen = BTreeSet::new();
        let mut wanted = Vec::new();
        let mut exempted = Vec::new();
        for slug in self
            .requires
            .iter()
            .chain(&self.applies)
            .chain(&self.invariants)
            .filter_map(&mut norm)
        {
            if !seen.insert(slug.clone()) {
                continue;
            }
            if exempt.contains(&slug) {
                exempted.push(slug);
            } else {
                wanted.push(slug);
            }
        }
        (wanted, exempted, invalid)
    }
}

/// How [`RuleSet::resolve`] treats what it cannot find.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum RuleMode {
    /// Report missing packs and malformed slugs; never fail. For runtime.
    #[default]
    Lenient,
    /// Fail on malformed slugs and on missing packs not listed as future.
    /// For a repository lint.
    Strict,
}

/// A strict resolution that did not resolve.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[non_exhaustive]
pub enum RuleError {
    /// Slugs with no pack, and entries that are not slugs.
    #[error("{}", unresolved_message(missing, invalid))]
    Unresolved {
        /// Wanted slugs with no pack and not listed as future, in order.
        missing: Vec<String>,
        /// Entries that are not valid slugs.
        invalid: Vec<String>,
    },
}

fn unresolved_message(missing: &[String], invalid: &[String]) -> String {
    let mut parts = Vec::new();
    if !missing.is_empty() {
        parts.push(format!("unresolved rule packs: {}", missing.join(", ")));
    }
    if !invalid.is_empty() {
        parts.push(format!("malformed rule pack slugs: {}", invalid.join(", ")));
    }
    parts.join("; ")
}

/// Where packs come from.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct RuleSet {
    /// Packs held in memory. Searched before the roots.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub packs: Vec<RulePack>,
    /// Directories of `<slug>.md` files, searched in order.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub roots: Vec<PathBuf>,
    /// Slugs that may be missing in strict mode: deliberate forward
    /// references to packs not written yet.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub future: Vec<String>,
}

impl RuleSet {
    /// No packs, no roots.
    pub fn new() -> Self {
        Self::default()
    }

    /// Adds an in-memory pack.
    #[must_use]
    pub fn with_pack(mut self, pack: RulePack) -> Self {
        self.packs.push(pack);
        self
    }

    /// Appends a root, searched after the ones before it.
    #[must_use]
    pub fn with_root(mut self, root: impl Into<PathBuf>) -> Self {
        self.roots.push(root.into());
        self
    }

    /// Lists a slug as a deliberate forward reference.
    #[must_use]
    pub fn with_future(mut self, slug: impl Into<String>) -> Self {
        self.future.push(slug.into());
        self
    }

    /// The pack `slug`: in memory, else the first `<root>/<slug>.md` that
    /// reads. A pack whose body is empty counts as not found.
    pub fn find(&self, slug: &str) -> Option<RulePack> {
        if let Some(p) = self.packs.iter().find(|p| p.slug == slug) {
            return (!p.body.trim().is_empty()).then(|| p.clone());
        }
        self.roots.iter().find_map(|root| read_pack(root, slug))
    }

    /// Resolves `req`: `(requires ∪ applies ∪ invariants) − exemptions`,
    /// looked up in this set. Only the wanted slugs are read.
    ///
    /// # Errors
    ///
    /// Only in [`RuleMode::Strict`]: [`RuleError::Unresolved`] listing every
    /// missing slug (other than [`RuleSet::future`] ones) and every malformed
    /// one.
    pub fn resolve(&self, req: &RuleRequest, mode: RuleMode) -> Result<ResolvedRules, RuleError> {
        let (wanted, exempted, invalid) = req.wanted();
        let mut packs = Vec::new();
        let mut missing = Vec::new();
        for slug in wanted {
            match self.find(&slug) {
                Some(p) => packs.push(p),
                None => missing.push(slug),
            }
        }
        if mode == RuleMode::Strict {
            let unresolved: Vec<String> = missing
                .iter()
                .filter(|s| !self.future.contains(s))
                .cloned()
                .collect();
            if !unresolved.is_empty() || !invalid.is_empty() {
                return Err(RuleError::Unresolved {
                    missing: unresolved,
                    invalid,
                });
            }
        }
        Ok(ResolvedRules {
            packs,
            missing,
            exempted,
            invalid,
        })
    }
}

fn read_pack(root: &Path, slug: &str) -> Option<RulePack> {
    // `slug` is validated, so it cannot climb out of `root`.
    let path = root.join(format!("{slug}.md"));
    let text = std::fs::read_to_string(&path).ok()?;
    let mut pack = RulePack::parse(slug, &text);
    if pack.body.is_empty() {
        return None;
    }
    pack.source = Some(path);
    Some(pack)
}

/// What [`RuleSet::resolve`] found.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct ResolvedRules {
    /// The packs, in request order.
    #[serde(default)]
    pub packs: Vec<RulePack>,
    /// Wanted slugs with no pack, in request order.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub missing: Vec<String>,
    /// Slugs some list asked for that an exemption removed.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub exempted: Vec<String>,
    /// Entries that are not valid slugs, as given.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub invalid: Vec<String>,
}

impl ResolvedRules {
    /// The slugs that resolved, in order.
    pub fn slugs(&self) -> Vec<&str> {
        self.packs.iter().map(|p| p.slug.as_str()).collect()
    }

    /// Every check the resolved packs point at, deduplicated, in order.
    pub fn checks(&self) -> Vec<CheckRef> {
        let mut seen = BTreeSet::new();
        self.packs
            .iter()
            .flat_map(|p| &p.checks)
            .filter(|c| seen.insert((*c).clone()))
            .cloned()
            .collect()
    }

    /// The packs as markdown: `### slug`, a blank line and the body for each,
    /// joined by `---` rules.
    pub fn text(&self) -> String {
        self.packs
            .iter()
            .map(|p| format!("### {}\n\n{}", p.slug, p.body.trim()))
            .collect::<Vec<_>>()
            .join("\n\n---\n\n")
    }

    /// One [`SectionKind::RulePack`] section labelled [`RULE_PACK_LABEL`],
    /// carrying [`DEFAULT_RULE_PRECEDENCE`]; `None` when nothing resolved.
    /// Set another sentence with
    /// [`PromptSection::with_precedence`].
    pub fn to_section(&self) -> Option<PromptSection> {
        if self.packs.is_empty() {
            return None;
        }
        Some(
            PromptSection::text(SectionKind::RulePack, self.text())
                .with_label(RULE_PACK_LABEL)
                .with_precedence(DEFAULT_RULE_PRECEDENCE),
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn set() -> RuleSet {
        RuleSet::new()
            .with_pack(RulePack::new("typography", "Use a modular scale."))
            .with_pack(RulePack::new("contrast", "Keep text at 4.5:1."))
            .with_pack(
                RulePack::new("anti-slop", "No emoji icons.").with_check(CheckRef::new("slop/p0")),
            )
    }

    #[test]
    fn an_exemption_removes_a_pack_both_requires_and_applies_named() {
        let req = RuleRequest::new()
            .requires(["typography", "contrast"])
            .applies(["contrast", "anti-slop"])
            .exempt(["contrast"]);
        let r = set().resolve(&req, RuleMode::Lenient).unwrap();
        assert_eq!(r.slugs(), ["typography", "anti-slop"]);
        assert_eq!(r.exempted, ["contrast"]);
        assert!(r.missing.is_empty());
        assert_eq!(r.checks(), [CheckRef::new("slop/p0")]);
    }

    #[test]
    fn exemptions_also_remove_invariants() {
        let req = RuleRequest::new()
            .invariants(["typography"])
            .exempt(["typography"]);
        assert!(set()
            .resolve(&req, RuleMode::Lenient)
            .unwrap()
            .packs
            .is_empty());
    }

    #[test]
    fn slugs_are_normalised_and_deduplicated() {
        let req = RuleRequest::new()
            .requires([" Typography ", "typography"])
            .applies(["../etc/passwd", "-x", ""])
            .invariants(["TYPOGRAPHY"]);
        let r = set().resolve(&req, RuleMode::Lenient).unwrap();
        assert_eq!(r.slugs(), ["typography"]);
        assert_eq!(r.invalid, ["../etc/passwd", "-x", ""]);
    }

    #[test]
    fn a_missing_pack_is_reported_and_does_not_raise_in_lenient_mode() {
        let req = RuleRequest::new().requires(["typography", "motion", "grid"]);
        let r = set().resolve(&req, RuleMode::Lenient).unwrap();
        assert_eq!(r.slugs(), ["typography"]);
        assert_eq!(r.missing, ["motion", "grid"]);
    }

    #[test]
    fn strict_mode_fails_with_every_missing_slug_listed() {
        let req = RuleRequest::new()
            .requires(["motion", "typography", "grid"])
            .applies(["Bad Slug"]);
        let err = set().resolve(&req, RuleMode::Strict).unwrap_err();
        assert_eq!(
            err,
            RuleError::Unresolved {
                missing: vec!["motion".into(), "grid".into()],
                invalid: vec!["Bad Slug".into()],
            }
        );
        assert_eq!(
            err.to_string(),
            "unresolved rule packs: motion, grid; malformed rule pack slugs: Bad Slug"
        );
        // A listed forward reference is allowed.
        let req = RuleRequest::new().requires(["motion", "typography"]);
        let r = set()
            .with_future("motion")
            .resolve(&req, RuleMode::Strict)
            .unwrap();
        assert_eq!(r.missing, ["motion"]);
    }

    #[test]
    fn roots_are_searched_in_order_after_memory() {
        let (a, b) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        std::fs::write(a.path().join("grid.md"), "Grid from a.").unwrap();
        std::fs::write(b.path().join("grid.md"), "Grid from b.").unwrap();
        std::fs::write(
            b.path().join("motion.md"),
            "---\nchecks:\n  - motion/duration\n---\n\nKeep it under 300ms.\n",
        )
        .unwrap();
        std::fs::write(b.path().join("empty.md"), "\n").unwrap();
        let set = set().with_root(a.path()).with_root(b.path());
        let req = RuleRequest::new().requires(["grid", "motion", "typography", "empty"]);
        let r = set.resolve(&req, RuleMode::Lenient).unwrap();
        assert_eq!(r.slugs(), ["grid", "motion", "typography"]);
        assert_eq!(r.packs[0].body, "Grid from a.");
        assert_eq!(
            r.packs[0].source.as_deref(),
            Some(a.path().join("grid.md").as_path())
        );
        assert_eq!(r.packs[1].body, "Keep it under 300ms.");
        assert_eq!(r.packs[1].checks, [CheckRef::new("motion/duration")]);
        assert_eq!(r.missing, ["empty"]);
    }

    #[test]
    fn resolved_lowers_to_one_rule_pack_section() {
        let req = RuleRequest::new().requires(["typography", "contrast"]);
        let s = set()
            .resolve(&req, RuleMode::Lenient)
            .unwrap()
            .to_section()
            .unwrap();
        assert_eq!(s.kind, SectionKind::RulePack);
        assert_eq!(s.label.as_deref(), Some(RULE_PACK_LABEL));
        assert_eq!(
            s.rendered(),
            format!(
                "{DEFAULT_RULE_PRECEDENCE}\n### typography\n\nUse a modular scale.\n\n---\n\n\
                 ### contrast\n\nKeep text at 4.5:1."
            )
        );
        assert!(ResolvedRules::default().to_section().is_none());
    }

    #[test]
    fn frontmatter_without_a_close_is_body() {
        let p = RulePack::parse("x", "---\nchecks: [a]\nno close");
        assert!(p.checks.is_empty());
        assert!(p.body.starts_with("---"));
    }
}
