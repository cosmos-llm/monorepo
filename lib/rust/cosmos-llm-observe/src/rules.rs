//! The rule-set IR: redaction rules as plain data.
//!
//! The built-in rules live in `data/redaction_rules.json` (with a TrongoScript
//! twin, `data/redaction_rules.trongo`). The file is the contract shared with
//! the Ruby gem, so patterns stick to syntax both regex engines read the same
//! way:
//!
//! - no look-around (the Rust `regex` crate has none); use [`Boundary`] for
//!   "not next to a digit";
//! - `[0-9]` rather than `\d`, and explicit classes rather than `\w`, since
//!   the engines disagree on Unicode;
//! - inline flags only at the start (`(?i)`), and named groups as
//!   `(?<secret>...)`.
//!
//! When a pattern has a group named `secret`, only that group is replaced, so
//! `Authorization: Bearer abc...` becomes
//! `Authorization: Bearer [REDACTED:bearer]`. Otherwise the whole match is.

use serde::{Deserialize, Serialize};

/// Version of the rule-file envelope this crate reads.
pub const RULE_SET_V: u32 = 1;

/// A set of redaction rules: the top-level shape of the rules file.
///
/// # Examples
///
/// ```
/// use cosmos_llm_observe::RuleSet;
///
/// let set = RuleSet::builtin();
/// assert_eq!(set.v, 1);
/// assert!(set.rules.iter().any(|r| r.kind == "langfuse"));
/// ```
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct RuleSet {
    /// Envelope version, [`RULE_SET_V`].
    pub v: u32,
    /// Version of the rules themselves, recorded alongside redaction counts
    /// so an audit can tell which rules ran.
    pub version: String,
    /// Lexical rules for any text, in order. Earlier rules win: list specific
    /// shapes (`sk-lf-`) before generic ones (`sk-`).
    pub rules: Vec<RuleSpec>,
    /// Rules for local paths (home directories), applied to tool payloads
    /// but not to prose.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub path_rules: Vec<RuleSpec>,
}

impl RuleSet {
    /// The source of the built-in rules file.
    pub const BUILTIN_JSON: &'static str = include_str!("../data/redaction_rules.json");

    /// The built-in rules.
    ///
    /// # Panics
    ///
    /// Never in a released build: the file is checked by this crate's tests.
    pub fn builtin() -> Self {
        serde_json::from_str(Self::BUILTIN_JSON).expect("built-in redaction rules are valid")
    }
}

/// One redaction rule.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct RuleSpec {
    /// The label in the placeholder: `[REDACTED:<kind>]`. Several rules may
    /// share a kind.
    pub kind: String,
    /// The regular expression. See the [module docs](self) for the portable
    /// subset.
    pub pattern: String,
    /// A check the matched text must also pass.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub validator: Option<Validator>,
    /// What may not sit right outside the match.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub boundary: Option<Boundary>,
}

impl RuleSpec {
    /// A rule with no validator and no boundary.
    pub fn new(kind: impl Into<String>, pattern: impl Into<String>) -> Self {
        Self {
            kind: kind.into(),
            pattern: pattern.into(),
            validator: None,
            boundary: None,
        }
    }

    /// Adds a validator (builder pattern).
    #[must_use]
    pub fn with_validator(mut self, validator: Validator) -> Self {
        self.validator = Some(validator);
        self
    }

    /// Adds a boundary (builder pattern).
    #[must_use]
    pub fn with_boundary(mut self, boundary: Boundary) -> Self {
        self.boundary = Some(boundary);
        self
    }
}

/// A check on matched text, beyond the pattern.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum Validator {
    /// The digits in the match (13 to 19 of them) pass the Luhn checksum.
    /// Used for card numbers, so order ids and timestamps survive.
    Luhn,
}

/// A constraint on the characters around a match: the portable stand-in for
/// look-around.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum Boundary {
    /// The match is neither preceded nor followed by an ASCII digit, so a
    /// phone-shaped run inside a longer number is left alone.
    Digit,
}

/// Whether `digits`' ASCII digits pass the Luhn checksum.
///
/// Non-digits (spaces, dashes) are ignored; the digit count must be 13 to 19.
///
/// # Examples
///
/// ```
/// use cosmos_llm_observe::rules::luhn_valid;
///
/// assert!(luhn_valid("4111 1111 1111 1111"));
/// assert!(!luhn_valid("4111 1111 1111 1112"));
/// assert!(!luhn_valid("0")); // too short
/// ```
pub fn luhn_valid(text: &str) -> bool {
    let digits: Vec<u32> = text.chars().filter_map(|c| c.to_digit(10)).collect();
    if !(13..=19).contains(&digits.len()) {
        return false;
    }
    let sum: u32 = digits
        .iter()
        .rev()
        .enumerate()
        .map(|(i, &d)| {
            if i % 2 == 1 {
                let d = d * 2;
                if d > 9 {
                    d - 9
                } else {
                    d
                }
            } else {
                d
            }
        })
        .sum();
    sum % 10 == 0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn builtin_rules_parse_and_are_ordered() {
        let set = RuleSet::builtin();
        assert_eq!(set.v, RULE_SET_V);
        let pos = |kind: &str| set.rules.iter().position(|r| r.kind == kind).unwrap();
        assert!(pos("langfuse") < pos("openai"));
        assert!(pos("anthropic") < pos("openai"));
        assert!(pos("jwt") < pos("bearer"));
        assert!(pos("api_key_query") < pos("api_key_header"));
        assert!(pos("card") < pos("phone"));
        assert!(!set.path_rules.is_empty());
    }

    #[test]
    fn luhn() {
        assert!(luhn_valid("4111111111111111"));
        assert!(luhn_valid("5500-0000-0000-0004"));
        assert!(luhn_valid("378282246310005"));
        assert!(!luhn_valid("4111111111111112"));
        assert!(!luhn_valid("1234567890123456"));
        assert!(!luhn_valid("41111111111111111111")); // 20 digits
    }
}
