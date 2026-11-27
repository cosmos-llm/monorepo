//! Cheap, deterministic lint over model output, and the repair prompt built
//! from its findings.
//!
//! A [`LintRule`] is data: an id, a [`Severity`], one or more regular
//! expressions, a message, and a suggested fix. Rules load from JSON or
//! TrongoScript as a versioned [`LintPack`], and checks that a regex cannot
//! express are added in code with [`Linter::with_check`]. Running a
//! [`Linter`] over text yields [`Finding`]s, which are data again.
//!
//! Findings have two uses:
//!
//! - **As a metric.** [`metrics::lint`](crate::metrics::lint) scores
//!   `1 - Σ weight(severity)`, or gates on "no P0 findings".
//! - **As a repair prompt.** [`repair_message`] renders them, worst first,
//!   as an instruction to re-emit the output without the problems. A
//!   refinement loop (`Refine` in `cosmos-llm-predict`) feeds that back to
//!   the model until no P0 finding is left. No judge model is involved, so a
//!   repair round costs one call.
//!
//! ```
//! use cosmos_llm_evaluate::lint::{repair_message, Linter, Severity};
//!
//! let linter = Linter::default_pack();
//! let findings = linter.run("Deploys are 10× faster. Lorem ipsum dolor sit amet. TODO: pricing");
//! assert_eq!(findings.len(), 3);
//! assert!(findings.iter().all(|f| f.severity == Severity::P0));
//!
//! let prompt = repair_message(&findings, "the landing page");
//! assert!(prompt.starts_with("<lint target=\"the landing page\">"));
//! assert!(prompt.contains("3 P0 (must fix), 0 P1 (should fix), 0 P2 (nice to have)."));
//! ```

use std::fmt;
use std::sync::Arc;

use regex::Regex;
use serde::{Deserialize, Serialize};

use crate::error::EvaluateError;

/// The pack version this crate reads and writes.
pub const PACK_VERSION: u32 = 1;

/// How many characters of a snippet [`repair_message`] keeps, ellipsis
/// included.
pub const SNIPPET_CHARS: usize = 200;

/// How bad a finding is. Orders worst first: `P0 < P1 < P2`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
#[non_exhaustive]
pub enum Severity {
    /// Must fix. A refinement loop runs until none are left.
    #[serde(alias = "P0")]
    P0,
    /// Should fix.
    #[serde(alias = "P1")]
    P1,
    /// Nice to have.
    #[serde(alias = "P2")]
    P2,
}

impl Severity {
    /// Every severity, worst first.
    pub const ALL: [Severity; 3] = [Severity::P0, Severity::P1, Severity::P2];

    /// What one finding of this severity costs in the lint score: 1.0, 0.25
    /// and 0.05. One P0 alone scores zero.
    pub fn weight(self) -> f64 {
        match self {
            Self::P0 => 1.0,
            Self::P1 => 0.25,
            Self::P2 => 0.05,
        }
    }

    fn label(self) -> &'static str {
        match self {
            Self::P0 => "P0",
            Self::P1 => "P1",
            Self::P2 => "P2",
        }
    }

    fn gloss(self) -> &'static str {
        match self {
            Self::P0 => "must fix",
            Self::P1 => "should fix",
            Self::P2 => "nice to have",
        }
    }
}

impl fmt::Display for Severity {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.label())
    }
}

/// One data-defined rule.
///
/// The rule fires when any of its `patterns` matches. It reports the
/// earliest match in the text, and how many matches there were in all. Patterns are
/// [`regex`] syntax; use `(?i)` for a case-insensitive one.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct LintRule {
    /// A stable kebab-case id, e.g. `invented-metric`.
    pub id: String,
    /// How bad a match is.
    pub severity: Severity,
    /// Regular expressions; any match fires the rule.
    pub patterns: Vec<String>,
    /// What is wrong, in a sentence.
    pub message: String,
    /// How to fix it, in a sentence.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub fix: String,
}

impl LintRule {
    /// A rule with one pattern and no fix text.
    pub fn new(
        id: impl Into<String>,
        severity: Severity,
        pattern: impl Into<String>,
        message: impl Into<String>,
    ) -> Self {
        Self {
            id: id.into(),
            severity,
            patterns: vec![pattern.into()],
            message: message.into(),
            fix: String::new(),
        }
    }

    /// Adds another pattern.
    #[must_use]
    pub fn or_pattern(mut self, pattern: impl Into<String>) -> Self {
        self.patterns.push(pattern.into());
        self
    }

    /// Sets the fix text.
    #[must_use]
    pub fn fix(mut self, fix: impl Into<String>) -> Self {
        self.fix = fix.into();
        self
    }
}

/// A versioned list of rules, as stored in a `.json` or `.trongo` file.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct LintPack {
    /// The format version; [`PACK_VERSION`].
    pub v: u32,
    /// The rules, in reporting order within a severity.
    pub rules: Vec<LintRule>,
}

impl LintPack {
    /// A current-version pack holding `rules`.
    pub fn new(rules: Vec<LintRule>) -> Self {
        Self {
            v: PACK_VERSION,
            rules,
        }
    }

    /// The pack [`Linter::default_pack`] runs: invented metrics, filler
    /// copy, and unresolved placeholders, all P0.
    pub fn default_rules() -> Self {
        Self::new(vec![
            LintRule::new(
                "invented-metric",
                Severity::P0,
                r"(?i)\b\d+(?:\.\d+)?\s*[×x]\s+(?:faster|better|easier|cheaper|more\s+(?:productive|efficient))\b",
                "Suspected invented metric: a number with no source behind it.",
            )
            .or_pattern(r"(?i)\b99\.\d+\s*%\s+(?:uptime|availability)\b")
            .or_pattern(r"(?i)\bzero[- ]downtime\b")
            .fix("Remove the claim, or mark it as a stub until a real figure is supplied."),
            LintRule::new(
                "filler-copy",
                Severity::P0,
                r"(?i)\blorem\s+ipsum\b",
                "Filler copy where real text belongs.",
            )
            .or_pattern(r"(?i)\bdolor\s+sit\s+amet\b")
            .or_pattern(r"(?i)\bfeature\s+(?:one|two|three|[123])\b")
            .or_pattern(r"(?i)\bplaceholder\s+text\b")
            .or_pattern(r"(?i)\bsample\s+content\b")
            .fix("Write text specific to the request, or drop the section."),
            LintRule::new(
                "unresolved-placeholder",
                Severity::P0,
                r"\bTODO\b",
                "An unresolved placeholder was left in the output.",
            )
            .or_pattern(r"(?i)\[\s*insert\b")
            .or_pattern(r"\{\{")
            .fix("Fill the placeholder in, or remove it."),
        ])
    }
}

/// One problem found in the text.
///
/// Offsets are UTF-8 byte offsets of the earliest match.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Finding {
    /// The rule's id.
    pub id: String,
    /// The rule's severity.
    pub severity: Severity,
    /// The rule's message.
    pub message: String,
    /// The rule's fix text.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub fix: String,
    /// The earliest matched text, unclipped.
    pub snippet: String,
    /// Where the earliest match starts.
    pub start: usize,
    /// Where the earliest match ends.
    pub end: usize,
    /// How many matches the rule had in all.
    pub occurrences: usize,
}

/// A check written in code: returns the byte ranges it objects to.
pub type CheckFn = dyn Fn(&str) -> Vec<std::ops::Range<usize>> + Send + Sync;

enum Matcher {
    Patterns(Vec<Regex>),
    Check(Arc<CheckFn>),
}

struct Compiled {
    rule: LintRule,
    matcher: Matcher,
}

/// Rules compiled and ready to run.
///
/// Built from data with [`Linter::new`] or [`Linter::from_pack`]; code
/// checks are added with [`Linter::with_check`]. Cheap to share: wrap it in
/// an `Arc`.
pub struct Linter {
    rules: Vec<Compiled>,
}

impl fmt::Debug for Linter {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let ids: Vec<&str> = self.rules.iter().map(|c| c.rule.id.as_str()).collect();
        f.debug_struct("Linter").field("rules", &ids).finish()
    }
}

impl Linter {
    /// Compiles `rules`.
    ///
    /// # Errors
    ///
    /// Returns [`EvaluateError::Config`] naming the rule whose pattern does
    /// not compile, or a rule with no patterns.
    pub fn new(rules: impl IntoIterator<Item = LintRule>) -> Result<Self, EvaluateError> {
        let rules = rules
            .into_iter()
            .map(|rule| {
                if rule.patterns.is_empty() {
                    return Err(EvaluateError::Config(format!(
                        "lint rule '{}' has no patterns",
                        rule.id
                    )));
                }
                let patterns = rule
                    .patterns
                    .iter()
                    .map(|p| {
                        Regex::new(p).map_err(|e| {
                            EvaluateError::Config(format!(
                                "lint rule '{}' has an invalid pattern: {e}",
                                rule.id
                            ))
                        })
                    })
                    .collect::<Result<Vec<_>, _>>()?;
                Ok(Compiled {
                    rule,
                    matcher: Matcher::Patterns(patterns),
                })
            })
            .collect::<Result<Vec<_>, _>>()?;
        Ok(Self { rules })
    }

    /// Compiles a pack.
    ///
    /// # Errors
    ///
    /// Returns [`EvaluateError::Config`] for a pack from a newer version, or
    /// as [`Linter::new`].
    pub fn from_pack(pack: &LintPack) -> Result<Self, EvaluateError> {
        if pack.v > PACK_VERSION {
            return Err(EvaluateError::Config(format!(
                "lint pack version {} is newer than this crate reads ({PACK_VERSION})",
                pack.v
            )));
        }
        Self::new(pack.rules.iter().cloned())
    }

    /// The built-in pack, [`LintPack::default_rules`].
    pub fn default_pack() -> Self {
        Self::from_pack(&LintPack::default_rules()).expect("the default pack compiles")
    }

    /// Adds a check written in code. `rule.patterns` is ignored.
    ///
    /// ```
    /// use cosmos_llm_evaluate::lint::{LintRule, Linter, Severity};
    ///
    /// let rule = LintRule::new("too-long", Severity::P1, "", "Over 20 characters.");
    /// let linter = Linter::new([]).unwrap().with_check(rule, |text: &str| {
    ///     if text.len() > 20 { vec![20..text.len()] } else { vec![] }
    /// });
    /// assert_eq!(linter.run("short").len(), 0);
    /// assert_eq!(linter.run("a sentence well over twenty")[0].snippet, " twenty");
    /// ```
    #[must_use]
    pub fn with_check<F>(mut self, rule: LintRule, check: F) -> Self
    where
        F: Fn(&str) -> Vec<std::ops::Range<usize>> + Send + Sync + 'static,
    {
        self.rules.push(Compiled {
            rule,
            matcher: Matcher::Check(Arc::new(check)),
        });
        self
    }

    /// The rules, data and code alike, in order.
    pub fn rules(&self) -> impl Iterator<Item = &LintRule> {
        self.rules.iter().map(|c| &c.rule)
    }

    /// Lints `text`: at most one finding per rule, worst severity first and
    /// rule order within a severity.
    pub fn run(&self, text: &str) -> Vec<Finding> {
        let mut findings: Vec<Finding> = self
            .rules
            .iter()
            .filter_map(|compiled| {
                let mut ranges: Vec<std::ops::Range<usize>> = match &compiled.matcher {
                    Matcher::Patterns(patterns) => patterns
                        .iter()
                        .flat_map(|re| re.find_iter(text).map(|m| m.range()))
                        .collect(),
                    Matcher::Check(check) => check(text)
                        .into_iter()
                        .filter(|r| {
                            r.start <= r.end
                                && r.end <= text.len()
                                && text.is_char_boundary(r.start)
                                && text.is_char_boundary(r.end)
                        })
                        .collect(),
                };
                ranges.sort_by_key(|r| (r.start, r.end));
                let first = ranges.first()?.clone();
                let rule = &compiled.rule;
                Some(Finding {
                    id: rule.id.clone(),
                    severity: rule.severity,
                    message: rule.message.clone(),
                    fix: rule.fix.clone(),
                    snippet: text[first.clone()].to_owned(),
                    start: first.start,
                    end: first.end,
                    occurrences: ranges.len(),
                })
            })
            .collect();
        findings.sort_by_key(|f| f.severity);
        findings
    }
}

/// How many findings have `severity`.
pub fn count(findings: &[Finding], severity: Severity) -> usize {
    findings.iter().filter(|f| f.severity == severity).count()
}

/// The lint score: `1 - Σ weight(severity)`, floored at zero.
pub fn score(findings: &[Finding]) -> f64 {
    let penalty: f64 = findings.iter().map(|f| f.severity.weight()).sum();
    (1.0 - penalty).max(0.0)
}

/// `snippet` cut to [`SNIPPET_CHARS`] characters, the last one an ellipsis
/// when anything was cut. Newlines become spaces so a snippet stays on its
/// line.
pub fn clip(snippet: &str) -> String {
    let flat: String = snippet
        .chars()
        .map(|c| if c == '\n' || c == '\r' { ' ' } else { c })
        .collect();
    if flat.chars().count() <= SNIPPET_CHARS {
        return flat;
    }
    let mut kept: String = flat.chars().take(SNIPPET_CHARS - 1).collect();
    kept.push('…');
    kept
}

/// Renders findings as a correction prompt for the model that wrote the
/// text.
///
/// Findings are sorted worst first, counted per severity, and their
/// snippets clipped to [`SNIPPET_CHARS`]. The prompt ends by asking for the
/// corrected `target` alone, with no commentary, since the caller already
/// has the previous version. An empty slice renders as an empty string.
///
/// ```
/// use cosmos_llm_evaluate::lint::{repair_message, Linter};
///
/// let findings = Linter::default_pack().run("[insert quote here]");
/// let prompt = repair_message(&findings, "summary");
/// assert!(prompt.contains("[P0] unresolved-placeholder"));
/// assert!(prompt.ends_with("</lint>"));
/// assert_eq!(repair_message(&[], "summary"), "");
/// ```
pub fn repair_message(findings: &[Finding], target: &str) -> String {
    if findings.is_empty() {
        return String::new();
    }
    let mut sorted: Vec<&Finding> = findings.iter().collect();
    sorted.sort_by_key(|f| f.severity);
    let counts: Vec<String> = Severity::ALL
        .iter()
        .map(|s| format!("{} {} ({})", count(findings, *s), s.label(), s.gloss()))
        .collect();
    let target_attr = target.replace('&', "&amp;").replace('"', "&quot;");
    let mut lines = vec![
        format!("<lint target=\"{target_attr}\">"),
        format!("The {target} you just produced has these problems."),
        format!("{}.", counts.join(", ")),
        format!(
            "Re-emit the corrected {target} in your next reply. Do not write a separate \
             explanation; the previous version is already on hand."
        ),
        String::new(),
    ];
    for f in sorted {
        let times = if f.occurrences > 1 {
            format!(" ({} occurrences)", f.occurrences)
        } else {
            String::new()
        };
        lines.push(format!("[{}] {}{times}: {}", f.severity, f.id, f.message));
        if !f.fix.is_empty() {
            lines.push(format!("  Fix: {}", f.fix));
        }
        if !f.snippet.is_empty() {
            lines.push(format!("  Snippet: `{}`", clip(&f.snippet)));
        }
        lines.push(String::new());
    }
    lines.push("</lint>".to_owned());
    lines.join("\n")
}
