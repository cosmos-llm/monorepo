//! Verifying that quoted evidence actually appears in its source document.
//!
//! When a model is asked to extract claims and quote the text supporting
//! each one, checking those quotes mechanically is what separates an
//! extraction from a plausible-sounding invention. A model that cannot find
//! support tends to write something that reads like support.
//!
//! The check is deliberately not a similarity score. A quote either appears
//! in the source or it does not; a claim assembled from words scattered
//! through the document is exactly the failure this catches, so
//! [`is_present`] and everything built on it stay a contiguous substring
//! match.
//!
//! [`find`] grades a miss. Real quotes pass through ellipses, a changed word,
//! and markup that split a sentence, and a person reviewing a miss wants to
//! know whether it was close. It never calls a scored match exact, and the
//! caller picks the share that is close enough.
//!
//! ## What normalization forgives, and what it does not
//!
//! Markdown conversion, PDF extraction, and HTML-to-text all rewrite
//! punctuation and line wrapping. A quote that differs from its source only
//! in curly quotes, dash width, or where a line happened to break is verbatim
//! in every way that matters, so [`normalize`] folds those.
//!
//! Case is folded for the same reason: a model copying a sentence from
//! mid-paragraph routinely lowercases the leading word. Folding case does not
//! weaken the check the way loosening it to token matching would — the quote
//! must still appear contiguously.
//!
//! # Examples
//!
//! ```
//! use cosmos_llm_evaluate::evidence;
//! use serde_json::json;
//!
//! let source = "They saw their conversion rate increase by 7-12%\nafter the migration.";
//!
//! assert!(evidence::is_present("conversion rate increase by 7–12% after", source));
//! assert!(!evidence::is_present("conversion rate after migration", source));
//!
//! let finding = json!({ "claims": [{ "evidence": "revenue tripled" }] });
//! assert_eq!(
//!     evidence::unverified(&finding, source, "evidence"),
//!     ["claims[0].evidence: quote not found in source: \"revenue tripled\""]
//! );
//! ```

use std::collections::HashMap;

use serde_json::Value;
use unicode_normalization::UnicodeNormalization;

/// Quote characters rewritten to a plain apostrophe.
pub const SINGLE_QUOTES: &[char] = &['\u{2018}', '\u{2019}', '\u{201B}', '\u{2032}'];
/// Quote characters rewritten to a plain double quote.
pub const DOUBLE_QUOTES: &[char] = &['\u{201C}', '\u{201D}', '\u{201F}', '\u{2033}'];
/// Dash characters rewritten to a plain hyphen.
pub const DASHES: &[char] = &['\u{2013}', '\u{2014}', '\u{2212}'];

/// The longest quote excerpt, in characters, an [`unverified`] message shows.
pub const EXCERPT_CHARS: usize = 80;

/// Collapses whitespace and normalizes the punctuation that text conversion
/// tends to rewrite.
///
/// Applies Unicode NFKC, folds curly quotes and long dashes to their ASCII
/// forms, collapses every run of whitespace to one space, and trims. Case is
/// left alone; [`is_present`] folds it separately.
///
/// # Examples
///
/// ```
/// use cosmos_llm_evaluate::evidence::normalize;
///
/// assert_eq!(normalize("a  \u{2018}b\u{2019}\n \u{201C}c\u{201D}  \u{2014} d"), "a 'b' \"c\" - d");
/// ```
pub fn normalize(text: &str) -> String {
    let folded: String = text
        .nfkc()
        .map(|c| {
            if SINGLE_QUOTES.contains(&c) {
                '\''
            } else if DOUBLE_QUOTES.contains(&c) {
                '"'
            } else if DASHES.contains(&c) {
                '-'
            } else {
                c
            }
        })
        .collect();
    folded.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// Whether a quote appears in the given text.
///
/// An empty quote is never present: a model that omits its evidence has not
/// supported anything, and treating `""` as trivially found would verify
/// every claim that skipped the field.
pub fn is_present(quote: &str, text: &str) -> bool {
    let needle = normalize(quote);
    if needle.is_empty() {
        return false;
    }
    normalize(text)
        .to_lowercase()
        .contains(&needle.to_lowercase())
}

/// The words of `text`: lowercase, every character that is not alphanumeric
/// a separator. The form [`coverage`] compares.
fn words(text: &str) -> Vec<String> {
    normalize(text)
        .to_lowercase()
        .split(|c: char| !c.is_alphanumeric())
        .filter(|w| !w.is_empty())
        .map(str::to_owned)
        .collect()
}

/// How much of `quote` appears together in `text`, from 0 to 1.
///
/// 1.0 when the quote's words appear in order with nothing between them but
/// punctuation. Otherwise the best share of the quote's words found, in any
/// order, in a stretch of the text as long as the quote. An empty quote
/// scores 0.
///
/// This is a score, not a verification; see [`is_present`] for that.
///
/// # Examples
///
/// ```
/// use cosmos_llm_evaluate::evidence::coverage;
///
/// let text = "The creation of dynamic properties is deprecated, unless the class opts in.";
/// assert_eq!(coverage("properties is deprecated unless the class", text), 1.0);
/// assert_eq!(coverage("dynamic properties is now deprecated", text), 0.8);
/// ```
pub fn coverage(quote: &str, text: &str) -> f64 {
    let (quote, text) = (words(quote), words(text));
    if quote.is_empty() || text.is_empty() {
        return 0.0;
    }
    if text.windows(quote.len()).any(|w| w == quote) {
        return 1.0;
    }
    // Each distinct quote word, with how often the quote uses it and how
    // often the current window holds it.
    let mut counts: HashMap<&str, (usize, usize)> = HashMap::new();
    for word in &quote {
        counts.entry(word).or_default().0 += 1;
    }
    let window = quote.len().min(text.len());
    let (mut hits, mut best) = (0, 0);
    for (end, word) in text.iter().enumerate() {
        if let Some((uses, held)) = counts.get_mut(word.as_str()) {
            // Held words beyond the quote's own uses match nothing.
            if *held < *uses {
                hits += 1;
            }
            *held += 1;
        }
        if end >= window {
            if let Some((uses, held)) = counts.get_mut(text[end - window].as_str()) {
                *held -= 1;
                if *held < *uses {
                    hits -= 1;
                }
            }
        }
        best = best.max(hits);
    }
    best as f64 / quote.len() as f64
}

/// How well a quote was found.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum QuoteMatch {
    /// [`is_present`]: contiguous, up to what [`normalize`] and case forgive.
    Exact,
    /// Not present, but [`coverage`] reached the threshold. The score, which
    /// is 1.0 when only punctuation or word order differs.
    Fuzzy(f64),
    /// Below the threshold. The score, to say how close it came.
    Missing(f64),
}

impl QuoteMatch {
    /// Whether the quote was found, exactly or closely enough.
    pub fn is_found(&self) -> bool {
        !matches!(self, Self::Missing(_))
    }

    /// The coverage score: 1.0 for an exact match.
    pub fn score(&self) -> f64 {
        match self {
            Self::Exact => 1.0,
            Self::Fuzzy(score) | Self::Missing(score) => *score,
        }
    }
}

/// Looks for `quote` in `text`: exactly first, then by [`coverage`] against
/// `threshold`.
///
/// # Examples
///
/// ```
/// use cosmos_llm_evaluate::evidence::{find, QuoteMatch};
///
/// let text = "Dynamic properties are deprecated in 8.2.";
/// assert_eq!(find("dynamic properties are deprecated", text, 0.8), QuoteMatch::Exact);
/// assert_eq!(find("properties are now deprecated in 8.2", text, 0.8), QuoteMatch::Fuzzy(6.0 / 7.0));
/// assert_eq!(find("arrays are removed", text, 0.8), QuoteMatch::Missing(1.0 / 3.0));
/// ```
pub fn find(quote: &str, text: &str, threshold: f64) -> QuoteMatch {
    if is_present(quote, text) {
        return QuoteMatch::Exact;
    }
    let score = coverage(quote, text);
    if score > 0.0 && score >= threshold {
        QuoteMatch::Fuzzy(score)
    } else {
        QuoteMatch::Missing(score)
    }
}

/// Every quote in a nested structure, paired with its path.
///
/// Walks objects and arrays, collecting each string value stored under
/// `key`. Paths read like `findings[1].evidence`. A value under `key` that is
/// not a string is descended into rather than collected, since it cannot be a
/// quote.
///
/// # Examples
///
/// ```
/// use cosmos_llm_evaluate::evidence::collect;
/// use serde_json::json;
///
/// let record = json!({ "findings": [{ "evidence": "one" }, { "evidence": "two" }] });
/// assert_eq!(
///     collect(&record, "evidence"),
///     [
///         ("findings[0].evidence".to_owned(), "one".to_owned()),
///         ("findings[1].evidence".to_owned(), "two".to_owned()),
///     ]
/// );
/// ```
pub fn collect(node: &Value, key: &str) -> Vec<(String, String)> {
    let mut found = Vec::new();
    walk(node, String::new(), key, &mut found);
    found
}

fn walk(node: &Value, path: String, key: &str, found: &mut Vec<(String, String)>) {
    match node {
        Value::Object(object) => {
            for (name, value) in object {
                let child = if path.is_empty() {
                    name.clone()
                } else {
                    format!("{path}.{name}")
                };
                match value {
                    Value::String(quote) if name == key => found.push((child, quote.clone())),
                    other => walk(other, child, key, found),
                }
            }
        }
        Value::Array(items) => {
            for (index, item) in items.iter().enumerate() {
                walk(item, format!("{path}[{index}]"), key, found);
            }
        }
        _ => {}
    }
}

/// One message per quote in `record` that cannot be found in `text`.
///
/// Each message names the quote's path and shows up to [`EXCERPT_CHARS`]
/// characters of it. An empty result means everything verified.
pub fn unverified(record: &Value, text: &str, key: &str) -> Vec<String> {
    collect(record, key)
        .into_iter()
        .filter(|(_, quote)| !is_present(quote, text))
        .map(|(path, quote)| {
            let excerpt: String = quote.chars().take(EXCERPT_CHARS).collect();
            format!("{path}: quote not found in source: {excerpt:?}")
        })
        .collect()
}

/// Whether every quote in `record` is supported by `text`.
pub fn is_verified(record: &Value, text: &str, key: &str) -> bool {
    unverified(record, text, key).is_empty()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const SOURCE: &str = "They saw their conversion rate increase by 7-12% after the migration.\n\
        The client came to us with a checkout flow that took eleven seconds\n\
        to render on a cold cache.\n";

    #[test]
    fn verbatim_quotes_are_present_and_inventions_are_not() {
        assert!(is_present("conversion rate increase by 7-12%", SOURCE));
        assert!(!is_present("conversion rate fell by 40%", SOURCE));
    }

    #[test]
    fn a_lowercased_leading_word_still_verifies() {
        assert!(is_present("they saw their conversion rate", SOURCE));
    }

    #[test]
    fn a_quote_spanning_a_line_break_verifies() {
        assert!(is_present(
            "took eleven seconds to render on a cold cache",
            SOURCE
        ));
    }

    #[test]
    fn curly_quotes_and_em_dashes_are_folded() {
        let source = "The vendor said \u{201C}it doubled\u{201D} \u{2014} every quarter.";
        assert!(is_present("\"it doubled\" - every quarter", source));
    }

    #[test]
    fn scattered_words_do_not_verify() {
        assert!(!is_present("conversion rate cold cache eleven", SOURCE));
    }

    #[test]
    fn empty_quotes_are_never_present() {
        assert!(!is_present("", SOURCE));
        assert!(!is_present("   \n", SOURCE));
    }

    #[test]
    fn a_close_quote_is_graded_and_never_exact() {
        // Punctuation differs, so it is not verbatim, but no word does.
        let quote = "conversion rate increase, by 7-12%";
        assert!(!is_present(quote, SOURCE));
        assert_eq!(find(quote, SOURCE, 0.8), QuoteMatch::Fuzzy(1.0));

        let miss = find("conversion rate fell after the merger", SOURCE, 0.8);
        assert!(!miss.is_found());
        assert!(miss.score() > 0.0 && miss.score() < 0.8, "{miss:?}");
    }

    #[test]
    fn coverage_scores_the_best_window() {
        // Two of three, however far apart the rest of the text puts them.
        assert_eq!(coverage("a b z", "a x x x b a x"), 2.0 / 3.0);
        // A word the quote repeats counts as often as the window has it.
        assert_eq!(coverage("a a z", "x a x"), 1.0 / 3.0);
        assert_eq!(coverage("a a z", "x a a"), 2.0 / 3.0);
        assert_eq!(coverage("no no no no refund", "no returns"), 0.2);
        // And no more often than the quote does.
        assert_eq!(coverage("a b z", "a a a"), 1.0 / 3.0);
        // Words that leave the window stop counting.
        assert_eq!(coverage("a a z", "a x x a x"), 1.0 / 3.0);
        // A quote longer than the text scores its share.
        assert_eq!(coverage("one two three four", "one two"), 0.5);
        // Whole words only.
        assert_eq!(coverage("one", "phone"), 0.0);
    }

    #[test]
    fn nothing_is_found_for_an_empty_quote_or_text() {
        assert_eq!(find("", SOURCE, 0.0), QuoteMatch::Missing(0.0));
        assert_eq!(find("...", "abc", 0.0), QuoteMatch::Missing(0.0));
        assert_eq!(find("anything", "", 0.0), QuoteMatch::Missing(0.0));
    }

    #[test]
    fn nfkc_folds_compatibility_forms() {
        // A fullwidth digit and a ligature, as PDF extraction produces them.
        assert!(is_present("\u{FF17}-12%", SOURCE));
        assert!(is_present("e\u{FB00}ect", "the effect was large"));
    }

    #[test]
    fn collect_ignores_non_string_values_and_honors_the_key() {
        assert!(collect(&json!({ "evidence": { "nested": 1 } }), "evidence").is_empty());
        let record = json!({ "quote": "text here" });
        assert_eq!(
            collect(&record, "quote"),
            [("quote".to_owned(), "text here".to_owned())]
        );
        assert!(collect(&record, "evidence").is_empty());
    }

    #[test]
    fn collect_paths_through_a_top_level_array() {
        let record = json!([{ "evidence": "a" }]);
        assert_eq!(collect(&record, "evidence")[0].0, "[0].evidence");
    }

    #[test]
    fn unverified_reports_only_unsupported_quotes() {
        let record = json!({ "findings": [
            { "evidence": "conversion rate increase by 7-12%" },
            { "evidence": "revenue tripled overnight" },
        ]});
        let messages = unverified(&record, SOURCE, "evidence");
        assert_eq!(messages.len(), 1);
        assert!(
            messages[0].starts_with("findings[1].evidence:"),
            "{}",
            messages[0]
        );
        assert!(is_verified(
            &json!({ "evidence": "the client came to us" }),
            SOURCE,
            "evidence"
        ));
    }

    #[test]
    fn long_quotes_are_truncated_in_messages() {
        let record = json!({ "evidence": format!("{} never appears", "x".repeat(200)) });
        let message = &unverified(&record, SOURCE, "evidence")[0];
        assert!(message.chars().count() < 140, "{message}");
    }
}
