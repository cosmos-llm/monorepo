//! The compiled redactor.

use std::collections::BTreeMap;
use std::sync::OnceLock;

use regex::Regex;

use crate::rules::{luhn_valid, Boundary, RuleSet, RuleSpec, Validator};

/// Every placeholder starts with this. A match containing it is skipped,
/// which is what makes redaction idempotent.
pub const PLACEHOLDER_PREFIX: &str = "[REDACTED:";

/// How many matches each kind replaced, for an audit summary.
pub type RedactionCounts = BTreeMap<String, usize>;

/// The placeholder for `kind`: `[REDACTED:<kind>]`.
///
/// # Examples
///
/// ```
/// assert_eq!(cosmos_llm_observe::placeholder("email"), "[REDACTED:email]");
/// ```
pub fn placeholder(kind: &str) -> String {
    format!("{PLACEHOLDER_PREFIX}{kind}]")
}

/// A rule that failed to compile.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[error("redaction rule {index} ({kind}) does not compile: {message}")]
pub struct RuleError {
    /// Position of the rule in its list.
    pub index: usize,
    /// The rule's kind.
    pub kind: String,
    /// The regex error.
    pub message: String,
}

/// One compiled rule.
#[derive(Debug, Clone)]
pub struct Rule {
    /// The rule as written.
    pub spec: RuleSpec,
    regex: Regex,
}

impl Rule {
    /// Compiles a rule.
    ///
    /// # Errors
    ///
    /// The regex error, as a message.
    pub fn compile(spec: RuleSpec) -> Result<Self, String> {
        let regex = Regex::new(&spec.pattern).map_err(|e| e.to_string())?;
        Ok(Self { spec, regex })
    }

    /// Replaces this rule's matches in `text`, returning the new text and how
    /// many it replaced.
    fn apply(&self, text: &str) -> (String, usize) {
        let mut out = String::with_capacity(text.len());
        let mut copied = 0;
        let mut pos = 0;
        let mut count = 0;
        let label = placeholder(&self.spec.kind);

        while pos <= text.len() {
            let Some(caps) = self.regex.captures_at(text, pos) else {
                break;
            };
            let whole = caps.get(0).expect("group 0 always matches");
            let target = caps.name("secret").unwrap_or(whole);
            let next_char = next_boundary(text, whole.start());

            if target.as_str().contains(PLACEHOLDER_PREFIX) || !self.boundary_ok(text, &whole) {
                // Try again one character on, as a look-around would.
                pos = next_char;
                continue;
            }
            if !self.valid(target.as_str()) {
                pos = whole.end().max(next_char);
                continue;
            }

            out.push_str(&text[copied..target.start()]);
            out.push_str(&label);
            copied = target.end();
            count += 1;
            pos = whole.end().max(next_char);
        }
        out.push_str(&text[copied..]);
        (out, count)
    }

    fn boundary_ok(&self, text: &str, m: &regex::Match<'_>) -> bool {
        match self.spec.boundary {
            None => true,
            Some(Boundary::Digit) => {
                let before = text[..m.start()].chars().next_back();
                let after = text[m.end()..].chars().next();
                !before.is_some_and(|c| c.is_ascii_digit())
                    && !after.is_some_and(|c| c.is_ascii_digit())
            }
        }
    }

    fn valid(&self, matched: &str) -> bool {
        match self.spec.validator {
            None => true,
            Some(Validator::Luhn) => luhn_valid(matched),
        }
    }
}

/// The byte index of the character after the one starting at `i`, or one
/// past the end.
fn next_boundary(text: &str, i: usize) -> usize {
    text[i..]
        .chars()
        .next()
        .map_or(text.len() + 1, |c| i + c.len_utf8())
}

/// Replaces secrets and PII in text with `[REDACTED:<kind>]` placeholders.
///
/// Rules run in order over the whole text, each on the previous one's output,
/// so a specific rule claims its matches before a generic one sees them.
/// Redacting already redacted text changes nothing.
///
/// This is lexical: it finds well-shaped tokens (API keys, JWTs, emails,
/// Luhn-valid card numbers). It cannot find names, addresses or secrets with
/// no fixed shape.
///
/// # Examples
///
/// ```
/// use cosmos_llm_observe::Redactor;
///
/// let r = Redactor::builtin();
/// let (text, counts) = r.redact("key sk-lf-0123456789abcdef0123, mail bob@example.com");
/// assert_eq!(text, "key [REDACTED:langfuse], mail [REDACTED:email]");
/// assert_eq!(counts["langfuse"], 1);
/// assert!(!counts.contains_key("openai"));
///
/// // Idempotent.
/// assert_eq!(r.redact(&text), (text.clone(), Default::default()));
/// ```
#[derive(Debug, Clone)]
pub struct Redactor {
    /// Lexical rules, in order.
    pub rules: Vec<Rule>,
    /// Local-path rules, used by [`Redactor::mask`].
    pub path_rules: Vec<Rule>,
    /// The rule set's version.
    pub version: String,
}

impl Redactor {
    /// Compiles a rule set.
    ///
    /// # Errors
    ///
    /// [`RuleError`] for the first rule whose pattern does not compile.
    pub fn new(set: RuleSet) -> Result<Self, RuleError> {
        fn compile(specs: Vec<RuleSpec>, offset: usize) -> Result<Vec<Rule>, RuleError> {
            specs
                .into_iter()
                .enumerate()
                .map(|(i, spec)| {
                    let kind = spec.kind.clone();
                    Rule::compile(spec).map_err(|message| RuleError {
                        index: offset + i,
                        kind,
                        message,
                    })
                })
                .collect()
        }
        let n = set.rules.len();
        Ok(Self {
            rules: compile(set.rules, 0)?,
            path_rules: compile(set.path_rules, n)?,
            version: set.version,
        })
    }

    /// The built-in rules, compiled once per process.
    pub fn builtin() -> Self {
        static BUILTIN: OnceLock<Redactor> = OnceLock::new();
        BUILTIN
            .get_or_init(|| {
                Redactor::new(RuleSet::builtin()).expect("built-in redaction rules compile")
            })
            .clone()
    }

    /// Adds a rule, ahead of all others, that replaces every occurrence of
    /// the literal `secret` with `[REDACTED:<kind>]`: for a value known
    /// only at run time, such as the per-run bearer token of an MCP tool
    /// server. An empty secret adds nothing.
    ///
    /// # Examples
    ///
    /// ```
    /// use cosmos_llm_observe::Redactor;
    ///
    /// let r = Redactor::builtin().with_secret("mcp_token", "tok.3f9a+");
    /// assert_eq!(r.redact("auth tok.3f9a+ ok").0, "auth [REDACTED:mcp_token] ok");
    /// assert_eq!(r.redact("tok-3f9a").0, "tok-3f9a");
    /// ```
    #[must_use]
    pub fn with_secret(mut self, kind: impl Into<String>, secret: &str) -> Self {
        if secret.is_empty() {
            return self;
        }
        let spec = RuleSpec::new(kind, regex::escape(secret));
        let rule = Rule::compile(spec).expect("an escaped literal always compiles");
        self.rules.insert(0, rule);
        self
    }

    /// Redacts `text` with the lexical rules.
    ///
    /// Returns the redacted text and per-kind counts. Kinds with no matches
    /// are absent from the counts.
    pub fn redact(&self, text: &str) -> (String, RedactionCounts) {
        run(&self.rules, text, RedactionCounts::new())
    }

    /// Replaces home-directory paths (`/home/<user>/...`, `/Users/<user>/...`,
    /// `/root/...`, `C:\Users\<user>\...`) with `[REDACTED:local_path]`.
    ///
    /// # Examples
    ///
    /// ```
    /// use cosmos_llm_observe::Redactor;
    ///
    /// let (text, _) = Redactor::builtin().redact_paths("cat /home/alice/.env");
    /// assert_eq!(text, "cat [REDACTED:local_path]");
    /// ```
    pub fn redact_paths(&self, text: &str) -> (String, RedactionCounts) {
        run(&self.path_rules, text, RedactionCounts::new())
    }

    /// [`Redactor::redact`] then [`Redactor::redact_paths`]: what a `mask`
    /// tool payload gets.
    pub fn mask(&self, text: &str) -> (String, RedactionCounts) {
        let (text, counts) = run(&self.rules, text, RedactionCounts::new());
        run(&self.path_rules, &text, counts)
    }
}

fn run(rules: &[Rule], text: &str, mut counts: RedactionCounts) -> (String, RedactionCounts) {
    let mut current = text.to_owned();
    for rule in rules {
        let (next, n) = rule.apply(&current);
        if n > 0 {
            *counts.entry(rule.spec.kind.clone()).or_default() += n;
            current = next;
        }
    }
    (current, counts)
}

/// Adds `more` into `counts`.
pub fn merge_counts(counts: &mut RedactionCounts, more: RedactionCounts) {
    for (k, n) in more {
        *counts.entry(k).or_default() += n;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn r() -> Redactor {
        Redactor::builtin()
    }

    #[test]
    fn langfuse_is_not_reported_as_openai() {
        let (text, counts) = r().redact("sk-lf-1234567890abcdef1234");
        assert_eq!(text, "[REDACTED:langfuse]");
        assert_eq!(counts.get("langfuse"), Some(&1));
        assert_eq!(counts.get("openai"), None);
    }

    #[test]
    fn luhn_failing_sixteen_digits_survive() {
        let (text, counts) = r().redact("order 4111111111111112 shipped");
        assert_eq!(text, "order 4111111111111112 shipped");
        assert!(counts.is_empty(), "{counts:?}");
        let (text, _) = r().redact("card 4111111111111111");
        assert_eq!(text, "card [REDACTED:card]");
    }

    #[test]
    fn redacting_twice_is_a_no_op() {
        let input = "Authorization: Bearer abcdefghijklmnopqrstuvwxyz \
                     x-api-key: secretvalue123 https://h/p?key=abc&x=1 \
                     ip 10.0.0.1 call (415) 555-1234 jwt eyJa.eyJb.c";
        let (once, counts) = r().redact(input);
        assert!(!counts.is_empty());
        let (twice, again) = r().redact(&once);
        assert_eq!(once, twice);
        assert!(again.is_empty(), "{again:?}");
    }

    #[test]
    fn secret_group_keeps_the_label() {
        let (text, _) = r().redact("Authorization: Bearer abcdefghijklmnopqrstuvwxyz");
        assert_eq!(text, "Authorization: Bearer [REDACTED:bearer]");
    }

    #[test]
    fn phone_inside_a_longer_number_is_left_alone() {
        let (text, counts) = r().redact("id 98765432109876543210");
        assert_eq!(text, "id 98765432109876543210");
        assert!(counts.is_empty(), "{counts:?}");
    }

    #[test]
    fn bad_pattern_is_reported() {
        let mut set = RuleSet::builtin();
        set.rules.push(RuleSpec::new("broken", "(unclosed"));
        let err = Redactor::new(set).unwrap_err();
        assert_eq!(err.kind, "broken");
    }

    #[test]
    fn mask_also_hides_home_paths() {
        let (text, counts) = r().mask(r"see /Users/bob/x.txt and C:\Users\bob\y.txt");
        assert_eq!(text, "see [REDACTED:local_path] and [REDACTED:local_path]");
        assert_eq!(counts["local_path"], 2);
        let (plain, _) = r().redact("see /home/bob/x");
        assert_eq!(plain, "see /home/bob/x");
    }
}
