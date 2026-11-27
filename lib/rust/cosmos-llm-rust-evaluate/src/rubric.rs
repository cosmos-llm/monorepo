//! Rule self-check: the model scores its own output against a rubric, and a
//! pure checker audits the scorecard it emits.
//!
//! A [`Rubric`] is a versioned list of [`RubricRule`]s. It lowers to prompt
//! text ([`Rubric::prompt_text`]) asking the model to check every rule, fix
//! failures in place, and emit one `<scorecard>` block, and to a JSON schema
//! for the same card ([`Rubric::scorecard_schema`]) when the scorecard is
//! requested as structured output instead.
//!
//! [`split`] cuts a reply into prose and [`Scorecard`]s. A card that is
//! malformed or never closed stays in the prose, so nothing the model wrote
//! is lost. [`check`] then compares the card with the rubric and returns a
//! [`Coverage`]: `pass`, `fail` (a row failed or a rule went uncovered),
//! `missing` (no scorecard), or `skipped` (no rules, or no output).
//!
//! **What this measures.** Coverage says whether the model *reported*
//! compliance with every rule, not whether it complied. A model can mark a
//! rule `pass` that it broke. Pair the
//! [`rubric_adherence`](crate::metrics::rubric_adherence) metric with a judge
//! ([`panel`](crate::panel)) or a [`lint`](crate::lint) pack to answer the
//! second question.
//!
//! ```
//! use cosmos_llm_evaluate::rubric::{check_output, CoverageStatus, Rubric, RubricRule};
//!
//! let rubric = Rubric::new(vec![
//!     RubricRule::new("no-filler", "No placeholder copy").check("No lorem ipsum anywhere."),
//!     RubricRule::new("cite-numbers", "Every number has a source"),
//! ]);
//! let reply = r#"Here is the page.
//! <scorecard>{"status": "pass", "summary": "1/1",
//!   "rows": [{"rule": "no-filler", "status": "fixed", "note": "Replaced the hero copy."}]}
//! </scorecard>"#;
//!
//! let coverage = check_output(&rubric, Some(reply));
//! assert_eq!(coverage.status, CoverageStatus::Fail);
//! assert_eq!(coverage.uncovered, ["cite-numbers"]);
//! assert_eq!(coverage.fixed, ["no-filler"]);
//! ```

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

/// The rubric version this crate reads and writes.
pub const RUBRIC_VERSION: u32 = 1;

/// The tag a scorecard is emitted in: `<scorecard>{…}</scorecard>`.
pub const SCORECARD_TAG: &str = "scorecard";

/// Words that carry no signal when matching a row to a rule. The list is
/// open-design's (`memory-verify.ts`), kept as is so the two agree.
pub const STOPWORDS: &[&str] = &[
    "the",
    "and",
    "for",
    "with",
    "that",
    "this",
    "must",
    "should",
    "have",
    "from",
    "into",
    "when",
    "then",
    "than",
    "your",
    "over",
    "every",
    "check",
    "verify",
    "rule",
    "future",
    "artifacts",
    "satisfy",
    "ensure",
];

/// One rule the model checks its output against.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct RubricRule {
    /// A stable id. A row naming it exactly covers the rule.
    pub id: String,
    /// What must hold, as a short sentence or title.
    pub assertion: String,
    /// How to tell, when the assertion alone does not say.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub check: String,
}

impl RubricRule {
    /// A rule with no check text.
    pub fn new(id: impl Into<String>, assertion: impl Into<String>) -> Self {
        Self {
            id: id.into(),
            assertion: assertion.into(),
            check: String::new(),
        }
    }

    /// Sets the check text.
    #[must_use]
    pub fn check(mut self, check: impl Into<String>) -> Self {
        self.check = check.into();
        self
    }
}

/// A versioned list of rules, as stored in a `.json` or `.trongo` file.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Rubric {
    /// The format version; [`RUBRIC_VERSION`].
    pub v: u32,
    /// The rules, in prompt order.
    pub rules: Vec<RubricRule>,
}

impl Default for Rubric {
    fn default() -> Self {
        Self::new(Vec::new())
    }
}

impl Rubric {
    /// A current-version rubric holding `rules`.
    pub fn new(rules: Vec<RubricRule>) -> Self {
        Self {
            v: RUBRIC_VERSION,
            rules,
        }
    }

    /// Whether there are no rules, in which case [`check`] skips.
    pub fn is_empty(&self) -> bool {
        self.rules.is_empty()
    }

    /// The instructions that ask for a self-check and a scorecard, or an
    /// empty string for an empty rubric.
    ///
    /// The text lists every rule by id, asks the model to fix failures in
    /// place before emitting one `<scorecard>` block, and to keep `fail` for
    /// a fix that needs a decision it cannot make. Put it at the end of the
    /// system prompt, where it binds most.
    ///
    /// ```
    /// use cosmos_llm_evaluate::rubric::{Rubric, RubricRule};
    ///
    /// let text = Rubric::new(vec![RubricRule::new("tone", "Plain words")]).prompt_text();
    /// assert!(text.contains("- `tone`: Plain words"));
    /// assert!(text.contains("<scorecard>"));
    /// assert_eq!(Rubric::default().prompt_text(), "");
    /// ```
    pub fn prompt_text(&self) -> String {
        if self.rules.is_empty() {
            return String::new();
        }
        let mut lines = vec![
            "## Self-check against these rules".to_owned(),
            String::new(),
            "Before you finish, check your output against every rule below. Fix each failure \
             in place, then emit exactly one scorecard after the output."
                .to_owned(),
            String::new(),
        ];
        for rule in &self.rules {
            lines.push(format!("- `{}`: {}", rule.id, rule.assertion.trim()));
            if !rule.check.trim().is_empty() {
                lines.push(format!("  Check: {}", rule.check.trim()));
            }
        }
        lines.extend([
            String::new(),
            format!("<{SCORECARD_TAG}>"),
            r#"{"status": "pass|partial|fail", "summary": "<one line>", "rows": [{"rule": "<rule id>", "status": "pass|fail|fixed", "note": "<what was wrong, or what you fixed>"}]}"#.to_owned(),
            format!("</{SCORECARD_TAG}>"),
            String::new(),
            "Give every rule its own row and name it by id. Mark a row \"fail\" only when the \
             fix needs a decision you cannot make. Score only the rules listed here; do not \
             add rules of your own."
                .to_owned(),
        ]);
        lines.join("\n")
    }

    /// A JSON schema for the scorecard, for requesting it as structured
    /// output. Row `rule` values are limited to the rubric's ids.
    pub fn scorecard_schema(&self) -> Value {
        let ids: Vec<&str> = self.rules.iter().map(|r| r.id.as_str()).collect();
        json!({
            "type": "object",
            "properties": {
                "status": { "type": "string", "enum": ["pass", "partial", "fail"] },
                "summary": { "type": "string" },
                "rows": {
                    "type": "array",
                    "items": {
                        "type": "object",
                        "properties": {
                            "rule": { "type": "string", "enum": ids },
                            "status": { "type": "string", "enum": ["pass", "fail", "fixed"] },
                            "note": { "type": "string" }
                        },
                        "required": ["rule", "status", "note"],
                        "additionalProperties": false
                    }
                }
            },
            "required": ["status", "summary", "rows"],
            "additionalProperties": false
        })
    }
}

/// What the model says about one rule.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
#[non_exhaustive]
pub enum RowStatus {
    /// The output met the rule as written.
    Pass,
    /// The output breaks the rule and was left that way.
    Fail,
    /// The output broke the rule and the model fixed it in place.
    Fixed,
}

/// The model's overall claim. Reported, never trusted: [`check`] decides
/// from the rows.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
#[non_exhaustive]
pub enum CardStatus {
    /// Every rule passed.
    Pass,
    /// Some rules passed.
    Partial,
    /// The output fails the rubric.
    Fail,
}

/// One row of a scorecard.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct ScorecardRow {
    /// The rule it scores: an id, or the model's paraphrase of the rule.
    pub rule: String,
    /// The verdict.
    pub status: RowStatus,
    /// What was wrong, or what was fixed.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub note: String,
}

impl ScorecardRow {
    /// A row with no note.
    pub fn new(rule: impl Into<String>, status: RowStatus) -> Self {
        Self {
            rule: rule.into(),
            status,
            note: String::new(),
        }
    }

    /// Sets the note.
    #[must_use]
    pub fn note(mut self, note: impl Into<String>) -> Self {
        self.note = note.into();
        self
    }
}

/// The model's self-check, as emitted in a `<scorecard>` block.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Scorecard {
    /// The model's overall claim, if it made one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub status: Option<CardStatus>,
    /// A one-line summary.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub summary: String,
    /// One row per rule, as the model saw them.
    #[serde(default)]
    pub rows: Vec<ScorecardRow>,
}

impl Scorecard {
    /// A card holding `rows`, with no claim or summary.
    pub fn new(rows: Vec<ScorecardRow>) -> Self {
        Self {
            status: None,
            summary: String::new(),
            rows,
        }
    }

    /// Parses a card body: JSON, optionally inside a Markdown code fence.
    /// Returns `None` for anything else.
    pub fn parse_body(body: &str) -> Option<Self> {
        let mut text = body.trim();
        if let Some(rest) = text.strip_prefix("```") {
            let rest = rest.trim_start_matches(|c: char| c.is_ascii_alphanumeric());
            text = rest.strip_suffix("```")?.trim();
        }
        match serde_json::from_str::<Value>(text).ok()? {
            value @ Value::Object(_) => serde_json::from_value(value).ok(),
            _ => None,
        }
    }
}

/// A piece of a reply, as [`split`] cuts it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
#[non_exhaustive]
pub enum Segment {
    /// Prose, including any card that did not parse.
    Text {
        /// The text, as written.
        text: String,
    },
    /// A well-formed scorecard.
    Card {
        /// The parsed card.
        card: Scorecard,
        /// The block as written, tags included.
        raw: String,
    },
}

/// Cuts `text` into prose and scorecards, in order.
///
/// A card is `<scorecard …>` up to the next `</scorecard>`, matched without
/// regard to case, holding a JSON object. A block whose body does not parse
/// stays in the prose whole, and an open tag that never closes leaves the
/// rest of the reply as prose, so nothing is swallowed. Adjacent prose is
/// merged. Joining every segment's text and raw block gives back `text`.
///
/// ```
/// use cosmos_llm_evaluate::rubric::{split, Segment};
///
/// let segments = split("a <scorecard>{\"rows\": []}</scorecard> b <scorecard>oops</scorecard>");
/// assert_eq!(segments.len(), 3);
/// assert!(matches!(&segments[1], Segment::Card { .. }));
/// assert!(matches!(&segments[2], Segment::Text { text } if text.ends_with("oops</scorecard>")));
/// ```
pub fn split(text: &str) -> Vec<Segment> {
    let lower = text.to_ascii_lowercase();
    let open = format!("<{SCORECARD_TAG}");
    let close = format!("</{SCORECARD_TAG}>");
    let mut out: Vec<Segment> = Vec::new();
    let push_text = |out: &mut Vec<Segment>, piece: &str| {
        if piece.is_empty() {
            return;
        }
        if let Some(Segment::Text { text }) = out.last_mut() {
            text.push_str(piece);
        } else {
            out.push(Segment::Text {
                text: piece.to_owned(),
            });
        }
    };
    let mut cursor = 0;
    while cursor < text.len() {
        let Some(start) = find_open(&lower, &open, cursor) else {
            break;
        };
        let Some(gt) = lower[start..].find('>').map(|i| start + i) else {
            break;
        };
        let Some(end) = lower[gt + 1..].find(&close).map(|i| gt + 1 + i) else {
            break;
        };
        let block_end = end + close.len();
        push_text(&mut out, &text[cursor..start]);
        let raw = &text[start..block_end];
        match Scorecard::parse_body(&text[gt + 1..end]) {
            Some(card) => out.push(Segment::Card {
                card,
                raw: raw.to_owned(),
            }),
            None => push_text(&mut out, raw),
        }
        cursor = block_end;
    }
    push_text(&mut out, &text[cursor..]);
    out
}

/// Finds `<scorecard` followed by `>` or whitespace, so `<scorecards>` is
/// not a card.
fn find_open(lower: &str, open: &str, from: usize) -> Option<usize> {
    let mut at = from;
    while let Some(i) = lower[at..].find(open) {
        let start = at + i;
        let next = lower[start + open.len()..].chars().next();
        if matches!(next, Some(c) if c == '>' || c.is_whitespace()) {
            return Some(start);
        }
        at = start + open.len();
    }
    None
}

/// The first well-formed scorecard in `text`, if any.
pub fn find_scorecard(text: &str) -> Option<Scorecard> {
    split(text).into_iter().find_map(|s| match s {
        Segment::Card { card, .. } => Some(card),
        Segment::Text { .. } => None,
    })
}

/// The verdict of [`check`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
#[non_exhaustive]
pub enum CoverageStatus {
    /// Every rule is covered and no row failed.
    Pass,
    /// A row failed, or a rule is not covered.
    Fail,
    /// There is output and there are rules, but no scorecard.
    Missing,
    /// Nothing to check; see [`SkipReason`].
    Skipped,
}

/// Why [`check`] skipped.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
#[non_exhaustive]
pub enum SkipReason {
    /// The rubric is empty.
    NoRules,
    /// There was no output to check.
    NoOutput,
}

/// What [`check`] found.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Coverage {
    /// The verdict.
    pub status: CoverageStatus,
    /// Why it skipped, when it did.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub skip_reason: Option<SkipReason>,
    /// How many rules the rubric has.
    pub rules: usize,
    /// How many of them some row covers.
    pub covered: usize,
    /// Ids of rules no row covers, in rubric order.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub uncovered: Vec<String>,
    /// Ids of rules covered by a `fail` row, in rubric order.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub failed: Vec<String>,
    /// Ids of rules covered by a `fixed` row and no `fail` row.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub fixed: Vec<String>,
    /// How many rows the card has.
    pub rows: usize,
    /// How many rows say `fail`, whether or not they match a rule.
    pub failed_rows: usize,
    /// The card's own overall claim.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub claimed: Option<CardStatus>,
}

impl Coverage {
    fn skipped(rubric: &Rubric, reason: SkipReason) -> Self {
        Self {
            status: CoverageStatus::Skipped,
            skip_reason: Some(reason),
            rules: rubric.rules.len(),
            covered: 0,
            uncovered: Vec::new(),
            failed: Vec::new(),
            fixed: Vec::new(),
            rows: 0,
            failed_rows: 0,
            claimed: None,
        }
    }

    /// The fraction of rules covered by a row that did not fail: 1.0 on a
    /// skip (nothing to adhere to), 0.0 when the card is missing.
    pub fn adherence(&self) -> f64 {
        match self.status {
            CoverageStatus::Skipped => 1.0,
            CoverageStatus::Missing => 0.0,
            _ if self.rules == 0 => 1.0,
            _ => (self.covered - self.failed.len()) as f64 / self.rules as f64,
        }
    }
}

/// Audits `scorecard` against `rubric`.
///
/// - An empty rubric is `skipped` (`no_rules`).
/// - No scorecard is `missing`, with every rule uncovered.
/// - Otherwise it is `fail` when any row says `fail` or any rule is
///   uncovered, and `pass` when neither. The card's own `status` is
///   reported in `claimed` and has no effect.
///
/// A row covers a rule when, compared without regard to case:
///
/// - its text is the rule's id;
/// - the rule's assertion (at least 5 characters) or check (at least 8)
///   contains the row's text, or the row's text contains it; or
/// - they share at least two significant words: runs of `a-z`, `0-9` and CJK
///   ideographs at least 4 characters long, not in [`STOPWORDS`].
///
/// This is open-design's rule, which is lenient on purpose: models
/// paraphrase the rule they are scoring.
pub fn check(rubric: &Rubric, scorecard: Option<&Scorecard>) -> Coverage {
    if rubric.is_empty() {
        return Coverage::skipped(rubric, SkipReason::NoRules);
    }
    let Some(card) = scorecard else {
        return Coverage {
            status: CoverageStatus::Missing,
            skip_reason: None,
            uncovered: rubric.rules.iter().map(|r| r.id.clone()).collect(),
            ..Coverage::skipped(rubric, SkipReason::NoRules)
        };
    };
    let mut uncovered = Vec::new();
    let mut failed = Vec::new();
    let mut fixed = Vec::new();
    for rule in &rubric.rules {
        let rows: Vec<&ScorecardRow> = card
            .rows
            .iter()
            .filter(|row| covers(&row.rule, rule))
            .collect();
        if rows.is_empty() {
            uncovered.push(rule.id.clone());
        } else if rows.iter().any(|r| r.status == RowStatus::Fail) {
            failed.push(rule.id.clone());
        } else if rows.iter().any(|r| r.status == RowStatus::Fixed) {
            fixed.push(rule.id.clone());
        }
    }
    let failed_rows = card
        .rows
        .iter()
        .filter(|r| r.status == RowStatus::Fail)
        .count();
    let status = if failed_rows > 0 || !uncovered.is_empty() {
        CoverageStatus::Fail
    } else {
        CoverageStatus::Pass
    };
    Coverage {
        status,
        skip_reason: None,
        rules: rubric.rules.len(),
        covered: rubric.rules.len() - uncovered.len(),
        uncovered,
        failed,
        fixed,
        rows: card.rows.len(),
        failed_rows,
        claimed: card.status,
    }
}

/// [`check`] on the first scorecard in `output`; `None` output is
/// `skipped` (`no_output`) unless the rubric is empty.
pub fn check_output(rubric: &Rubric, output: Option<&str>) -> Coverage {
    if rubric.is_empty() {
        return Coverage::skipped(rubric, SkipReason::NoRules);
    }
    match output {
        None => Coverage::skipped(rubric, SkipReason::NoOutput),
        Some(text) => check(rubric, find_scorecard(text).as_ref()),
    }
}

/// Whether a row's text covers `rule`. See [`check`].
pub fn covers(row: &str, rule: &RubricRule) -> bool {
    let row_l = row.trim().to_lowercase();
    if row_l.is_empty() {
        return false;
    }
    if row_l == rule.id.trim().to_lowercase() {
        return true;
    }
    let contains_either = |text: &str, min: usize| {
        let t = text.trim().to_lowercase();
        t.chars().count() >= min && (row_l.contains(&t) || t.contains(&row_l))
    };
    if contains_either(&rule.assertion, 5) || contains_either(&rule.check, 8) {
        return true;
    }
    let rule_words = significant_words(&format!("{} {}", rule.assertion, rule.check));
    significant_words(row)
        .iter()
        .filter(|w| rule_words.contains(w))
        .take(2)
        .count()
        >= 2
}

/// The distinct significant words of `text`, in first-seen order.
pub fn significant_words(text: &str) -> Vec<String> {
    let cleaned: String = text
        .to_lowercase()
        .chars()
        .map(|c| {
            if c.is_ascii_lowercase()
                || c.is_ascii_digit()
                || ('\u{4e00}'..='\u{9fff}').contains(&c)
                || c.is_whitespace()
            {
                c
            } else {
                ' '
            }
        })
        .collect();
    let mut words: Vec<String> = Vec::new();
    for w in cleaned.split_whitespace() {
        if w.chars().count() >= 4 && !STOPWORDS.contains(&w) && !words.iter().any(|x| x == w) {
            words.push(w.to_owned());
        }
    }
    words
}
