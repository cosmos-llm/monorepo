//! Intent signals: include a large section only once the user asks for it,
//! then keep it for the rest of the conversation.
//!
//! An [`IntentSignal`] is a named, data-only [`Detector`] that runs over the
//! text the user wrote ([`user_authored_text`]), never over the assistant's
//! turns or tool results. A [`SignalLatch`], stored with the conversation,
//! remembers which signals have fired. It only grows: once a signal fires it
//! stays on, so the section it gates costs one cache miss when it appears and
//! none after.
//!
//! The plan reads the latch through the [`RunProfile`]: put the fired names
//! in [`RunProfile::signals`] and gate sections with
//! [`ProfilePredicate::Signal`]. [`PromptPlan::gate_on_signals`] does the
//! gating for every section an [`IntentSignal::gates`] names, and moves it to
//! at least [`Stability::Conversation`], so it lands after the static and
//! session prefix.
//!
//! Detectors are meant to be generous. A false positive costs a few hundred
//! tokens; a false negative leaves the model without the guidance it needed.
//!
//! # Examples
//!
//! ```rust
//! use cosmos_llm_context::{
//!     Detector, IntentSignal, PromptPlan, PromptSection, RunProfile, SectionKey, SectionKind,
//!     SignalLatch, Utterance,
//! };
//!
//! let deck = IntentSignal::new("deck", Detector::any_of(["slides", "deck"]))
//!     .gating(SectionKey::labelled(SectionKind::Skill, "deck"));
//! let plan = PromptPlan::new()
//!     .with_section(PromptSection::text(SectionKind::Base, "Base."))
//!     .with_section(PromptSection::text(SectionKind::Skill, "Deck rules.").with_label("deck"))
//!     .gate_on_signals(&[deck.clone()]);
//!
//! let turns = vec![Utterance::user("Make me some slides.")];
//! let update = SignalLatch::new().update(&turns, &[deck]).unwrap();
//! assert!(update.changed());
//!
//! let profile = RunProfile::with_tools().with_signals(update.latch.fired.iter().cloned());
//! assert_eq!(plan.prepare(&profile).unwrap().render(), "Base.\n\nDeck rules.");
//! ```

use std::collections::BTreeSet;

use serde::{Deserialize, Serialize};

use crate::plan::{ProfilePredicate, PromptPlan, PromptSection, SectionKind, Stability};

#[cfg(doc)]
use crate::plan::RunProfile;

/// Who wrote an [`Utterance`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum Speaker {
    /// The user.
    User,
    /// The model.
    Assistant,
    /// System or developer text.
    System,
    /// A tool result, even when the provider carries it in a user message.
    Tool,
}

/// One turn's text, as signal detection sees it.
///
/// The caller lowers its messages into these: text blocks only, with tool
/// results as [`Speaker::Tool`] and anything the host wrote on the user's
/// behalf (a context warning, a resumed-session note) marked `synthetic`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Utterance {
    /// Who wrote it.
    pub role: Speaker,
    /// The text.
    pub text: String,
    /// Written by the host, not the speaker. Never scanned.
    #[serde(default, skip_serializing_if = "is_false")]
    pub synthetic: bool,
}

fn is_false(b: &bool) -> bool {
    !*b
}

impl Utterance {
    /// An utterance by `role`.
    pub fn new(role: Speaker, text: impl Into<String>) -> Self {
        Self {
            role,
            text: text.into(),
            synthetic: false,
        }
    }

    /// Text the user wrote.
    pub fn user(text: impl Into<String>) -> Self {
        Self::new(Speaker::User, text)
    }

    /// Text the model wrote.
    pub fn assistant(text: impl Into<String>) -> Self {
        Self::new(Speaker::Assistant, text)
    }

    /// Marks the utterance as written by the host.
    pub fn synthetic(mut self) -> Self {
        self.synthetic = true;
        self
    }
}

/// The text the user wrote: every non-synthetic [`Speaker::User`]
/// utterance, joined by newlines. Assistant, system and tool text is left
/// out, so the model saying "slides" never fires a deck signal.
///
/// # Examples
///
/// ```rust
/// use cosmos_llm_context::{user_authored_text, Utterance};
///
/// let turns = [
///     Utterance::user("Fix the build."),
///     Utterance::assistant("I could also make slides."),
///     Utterance::user("Context is 90% full.").synthetic(),
///     Utterance::user("Thanks."),
/// ];
/// assert_eq!(user_authored_text(&turns), "Fix the build.\nThanks.");
/// ```
pub fn user_authored_text(utterances: &[Utterance]) -> String {
    utterances
        .iter()
        .filter(|u| u.role == Speaker::User && !u.synthetic)
        .map(|u| u.text.as_str())
        .collect::<Vec<_>>()
        .join("\n")
}

/// How a signal decides it has fired. Data, so it serializes.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Detector {
    /// A regular expression (Rust `regex` syntax).
    Regex {
        /// The pattern.
        pattern: String,
        /// Inline flags: any of `i` (case-insensitive), `m` (multi-line),
        /// `s` (dot matches newline), `x` (verbose), `U` (swap greed).
        #[serde(default, skip_serializing_if = "String::is_empty")]
        flags: String,
    },
    /// Any of these phrases, as a case-insensitive substring.
    AnyOf {
        /// The phrases.
        words: Vec<String>,
    },
}

impl Detector {
    /// A regex detector.
    pub fn regex(pattern: impl Into<String>, flags: impl Into<String>) -> Self {
        Self::Regex {
            pattern: pattern.into(),
            flags: flags.into(),
        }
    }

    /// A phrase-list detector.
    pub fn any_of<I, S>(words: I) -> Self
    where
        I: IntoIterator<Item = S>,
        S: Into<String>,
    {
        Self::AnyOf {
            words: words.into_iter().map(Into::into).collect(),
        }
    }

    /// Whether the detector matches `text`.
    ///
    /// # Errors
    ///
    /// [`SignalError::BadFlag`] or [`SignalError::BadPattern`] for a regex
    /// that does not compile. `signal` names the signal in the error.
    pub fn matches(&self, signal: &str, text: &str) -> Result<bool, SignalError> {
        match self {
            Self::Regex { pattern, flags } => {
                let mut b = regex::RegexBuilder::new(pattern);
                for f in flags.chars() {
                    match f {
                        'i' => b.case_insensitive(true),
                        'm' => b.multi_line(true),
                        's' => b.dot_matches_new_line(true),
                        'x' => b.ignore_whitespace(true),
                        'U' => b.swap_greed(true),
                        _ => {
                            return Err(SignalError::BadFlag {
                                signal: signal.to_string(),
                                flag: f,
                            })
                        }
                    };
                }
                let re = b.build().map_err(|e| SignalError::BadPattern {
                    signal: signal.to_string(),
                    message: e.to_string(),
                })?;
                Ok(re.is_match(text))
            }
            Self::AnyOf { words } => {
                let text = text.to_lowercase();
                Ok(words
                    .iter()
                    .any(|w| !w.is_empty() && text.contains(&w.to_lowercase())))
            }
        }
    }
}

/// A detector that cannot run.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[non_exhaustive]
pub enum SignalError {
    /// The regex does not compile.
    #[error("signal {signal}: bad pattern: {message}")]
    BadPattern {
        /// The signal's name.
        signal: String,
        /// The compiler's message.
        message: String,
    },
    /// An unknown regex flag.
    #[error("signal {signal}: unknown regex flag {flag:?}")]
    BadFlag {
        /// The signal's name.
        signal: String,
        /// The flag.
        flag: char,
    },
}

/// Names a section in a plan: by kind, and by label when one is given.
///
/// The label is matched against the section's `label`, else its `source`, the
/// same name digests use.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct SectionKey {
    /// The section's kind.
    pub kind: SectionKind,
    /// Its label. `None` matches every section of the kind.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
}

impl SectionKey {
    /// Every section of `kind`.
    pub fn kind(kind: SectionKind) -> Self {
        Self { kind, label: None }
    }

    /// The section of `kind` labelled `label`.
    pub fn labelled(kind: SectionKind, label: impl Into<String>) -> Self {
        Self {
            kind,
            label: Some(label.into()),
        }
    }

    /// Whether `section` is the one named.
    pub fn matches(&self, section: &PromptSection) -> bool {
        if section.kind != self.kind {
            return false;
        }
        let Some(want) = &self.label else {
            return true;
        };
        match (&section.label, &section.source) {
            (Some(l), _) => l == want,
            (None, Some(p)) => p.to_string_lossy() == want.as_str(),
            (None, None) => false,
        }
    }
}

/// A named detector and the sections it switches on.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct IntentSignal {
    /// The name, as [`ProfilePredicate::Signal`] refers to it.
    pub name: String,
    /// What fires it.
    pub detector: Detector,
    /// The sections it gates, for [`PromptPlan::gate_on_signals`].
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub gates: Vec<SectionKey>,
}

impl IntentSignal {
    /// A signal with no gated sections yet.
    pub fn new(name: impl Into<String>, detector: Detector) -> Self {
        Self {
            name: name.into(),
            detector,
            gates: Vec::new(),
        }
    }

    /// Adds a gated section.
    pub fn gating(mut self, key: SectionKey) -> Self {
        self.gates.push(key);
        self
    }

    /// Whether the signal fires on `text`.
    ///
    /// # Errors
    ///
    /// As [`Detector::matches`].
    pub fn fires(&self, text: &str) -> Result<bool, SignalError> {
        self.detector.matches(&self.name, text)
    }
}

/// The signals that have fired in a conversation. Store it with the
/// conversation and pass it back each turn.
///
/// It only grows. Taking a signal back would remove its section and break the
/// cached prefix a second time.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct SignalLatch {
    /// The names of the signals that have fired.
    #[serde(default, skip_serializing_if = "BTreeSet::is_empty")]
    pub fired: BTreeSet<String>,
}

/// The result of [`SignalLatch::update`].
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub struct LatchUpdate {
    /// The latch after this turn: the stored set, plus what fired now.
    pub latch: SignalLatch,
    /// The signals that fired for the first time, in name order.
    pub newly_fired: Vec<String>,
}

impl LatchUpdate {
    /// Whether the latch changed, and so needs writing back. A change means
    /// one expected cache miss.
    pub fn changed(&self) -> bool {
        !self.newly_fired.is_empty()
    }
}

impl SignalLatch {
    /// An empty latch.
    pub fn new() -> Self {
        Self::default()
    }

    /// Whether `name` has fired.
    pub fn has(&self, name: &str) -> bool {
        self.fired.contains(name)
    }

    /// Runs `signals` over the user's own text in `utterances` and returns
    /// the stored set joined with what fires now. Signals already latched are
    /// not run again.
    ///
    /// Pass the whole conversation or only the new turns: the result is the
    /// same, because nothing ever leaves the latch.
    ///
    /// # Errors
    ///
    /// The first [`SignalError`] from a detector that cannot run.
    pub fn update(
        &self,
        utterances: &[Utterance],
        signals: &[IntentSignal],
    ) -> Result<LatchUpdate, SignalError> {
        let text = user_authored_text(utterances);
        let mut latch = self.clone();
        let mut newly_fired = Vec::new();
        for s in signals {
            if latch.has(&s.name) || !s.fires(&text)? {
                continue;
            }
            latch.fired.insert(s.name.clone());
            newly_fired.push(s.name.clone());
        }
        newly_fired.sort();
        newly_fired.dedup();
        Ok(LatchUpdate { latch, newly_fired })
    }
}

impl PromptPlan {
    /// Gates every section that a signal in `signals` names: it then needs
    /// one of those signals, on top of whatever it required already, and its
    /// stability is raised to at least [`Stability::Conversation`] so it
    /// sorts after the static and session prefix.
    ///
    /// Position is left alone. A gated [`crate::Position::Head`] section
    /// still works, but turning it on misses the whole cached prompt instead
    /// of only what follows it.
    pub fn gate_on_signals(&self, signals: &[IntentSignal]) -> Self {
        let mut plan = self.clone();
        for section in &mut plan.sections {
            let names: Vec<&str> = signals
                .iter()
                .filter(|s| s.gates.iter().any(|k| k.matches(section)))
                .map(|s| s.name.as_str())
                .collect();
            if names.is_empty() {
                continue;
            }
            let gate = match names.as_slice() {
                [one] => ProfilePredicate::signal(*one),
                many => ProfilePredicate::Any {
                    of: many.iter().map(|n| ProfilePredicate::signal(*n)).collect(),
                },
            };
            section.requires = match std::mem::take(&mut section.requires) {
                ProfilePredicate::Always => gate,
                other => ProfilePredicate::All {
                    of: vec![other, gate],
                },
            };
            section.stability = section.stability.max(Stability::Conversation);
        }
        plan
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::digest::{CacheDrift, ChangeKind, DriftReason};
    use crate::plan::RunProfile;

    fn deck() -> IntentSignal {
        IntentSignal::new(
            "deck",
            Detector::regex(r"\b(slides?|deck|presentation|keynote)\b", "i"),
        )
        .gating(SectionKey::labelled(SectionKind::Skill, "deck"))
    }

    fn media() -> IntentSignal {
        IntentSignal::new("media", Detector::any_of(["image", "video"]))
            .gating(SectionKey::labelled(SectionKind::Skill, "media"))
    }

    fn plan() -> PromptPlan {
        PromptPlan::new()
            .with_section(PromptSection::text(SectionKind::Base, "You design things."))
            .with_section(
                PromptSection::text(SectionKind::Skill, "Deck framework: 20K of rules.")
                    .with_label("deck"),
            )
            .with_section(PromptSection::text(
                SectionKind::ToolGuidance,
                "Read first.",
            ))
            .with_section(
                PromptSection::text(SectionKind::Instructions, "Run the tests.")
                    .with_source("/repo/AGENTS.md"),
            )
            .with_section(PromptSection::text(SectionKind::Mode, "Mode: agent."))
            .with_section(PromptSection::text(SectionKind::Reminder, "Turn note."))
            .gate_on_signals(&[deck(), media()])
    }

    fn prompt(latch: &SignalLatch) -> PromptPlan {
        let profile = RunProfile::with_tools().with_signals(latch.fired.iter().cloned());
        plan().prepare(&profile).unwrap()
    }

    #[test]
    fn assistant_text_does_not_fire() {
        let turns = [
            Utterance::user("Tidy the README."),
            Utterance::assistant("Want slides too?"),
            Utterance::new(Speaker::Tool, "slides.md: 3 matches"),
            Utterance::user("Make a deck from this.").synthetic(),
        ];
        let update = SignalLatch::new().update(&turns, &[deck()]).unwrap();
        assert!(!update.changed());
        assert!(update.latch.fired.is_empty());
    }

    #[test]
    fn fired_signal_stays_on() {
        let signals = [deck(), media()];
        let first = SignalLatch::new()
            .update(&[Utterance::user("Turn this into SLIDES")], &signals)
            .unwrap();
        assert_eq!(first.newly_fired, ["deck"]);
        let second = first
            .latch
            .update(&[Utterance::user("Now fix the typo.")], &signals)
            .unwrap();
        assert!(!second.changed());
        assert!(second.latch.has("deck"));
        assert_eq!(second.latch, first.latch);
    }

    #[test]
    fn bad_regex_is_an_error() {
        let s = IntentSignal::new("x", Detector::regex("(", ""));
        assert!(matches!(
            SignalLatch::new().update(&[Utterance::user("hi")], &[s]),
            Err(SignalError::BadPattern { .. })
        ));
        let s = IntentSignal::new("x", Detector::regex("a", "q"));
        assert_eq!(
            s.fires("a"),
            Err(SignalError::BadFlag {
                signal: "x".into(),
                flag: 'q'
            })
        );
    }

    #[test]
    fn gating_combines_with_existing_requirements() {
        let p = PromptPlan::new()
            .with_section(PromptSection::text(
                SectionKind::ToolGuidance,
                "Deck tools.",
            ))
            .gate_on_signals(&[
                IntentSignal::new("deck", Detector::any_of(["deck"]))
                    .gating(SectionKey::kind(SectionKind::ToolGuidance)),
                IntentSignal::new("pitch", Detector::any_of(["pitch"]))
                    .gating(SectionKey::kind(SectionKind::ToolGuidance)),
            ]);
        let s = &p.sections[0];
        assert_eq!(s.stability, Stability::Conversation);
        assert_eq!(
            s.requires,
            ProfilePredicate::All {
                of: vec![
                    ProfilePredicate::Tools,
                    ProfilePredicate::Any {
                        of: vec![
                            ProfilePredicate::signal("deck"),
                            ProfilePredicate::signal("pitch")
                        ]
                    }
                ]
            }
        );
        let pitch = RunProfile::with_tools().with_signal("pitch");
        assert!(s.requires.holds(&pitch));
        assert!(!s
            .requires
            .holds(&RunProfile::text_only().with_signal("pitch")));
        assert!(!s.requires.holds(&RunProfile::with_tools()));
    }

    /// The cache test: a newly latched section changes the prompt once, after
    /// the stable prefix, and never again.
    #[test]
    fn latch_keeps_the_cached_prefix_stable() {
        let signals = [deck(), media()];
        let mut history = vec![Utterance::user("Clean up the copy.")];

        let t1 = SignalLatch::new().update(&history, &signals).unwrap();
        let p1 = prompt(&t1.latch);
        let d1 = p1.digest();
        assert!(!p1.render().contains("Deck framework"));

        history.push(Utterance::assistant("Done. I could also build slides."));
        history.push(Utterance::user("Yes, build the presentation."));
        let t2 = t1.latch.update(&history, &signals).unwrap();
        assert!(t2.changed());
        let p2 = prompt(&t2.latch);
        let d2 = p2.digest();

        // One section added, and it sits after the static and session tiers.
        let CacheDrift::Miss { reason, changed } = d2.diff(&d1) else {
            panic!("expected a miss when the signal fires");
        };
        assert_eq!(reason, DriftReason::Changed);
        assert_eq!(changed.len(), 1);
        assert_eq!(changed[0].change, ChangeKind::Added);
        assert_eq!(changed[0].label.as_deref(), Some("deck"));
        let at = changed[0].index;
        assert_eq!(at, 3, "after base, tool guidance and instructions");
        assert_eq!(d1.sections[..at], d2.sections[..at]);
        let prefix = p1.sections[..at]
            .iter()
            .map(PromptSection::rendered)
            .collect::<Vec<_>>()
            .join("\n\n");
        assert!(p2.render().starts_with(&prefix));

        // Later turns that never mention it keep it: a hit, not a flap.
        history.push(Utterance::assistant("Here is the outline."));
        history.push(Utterance::user("Fix the typo on page two."));
        let t3 = t2
            .latch
            .update(&history[history.len() - 1..], &signals)
            .unwrap();
        assert!(!t3.changed());
        assert!(prompt(&t3.latch).digest().diff(&d2).is_hit());

        // Without the latch, detecting on the latest turn alone would drop
        // the section again: the miss the latch exists to prevent.
        let fresh = SignalLatch::new()
            .update(&history[history.len() - 1..], &signals)
            .unwrap();
        let CacheDrift::Miss { changed, .. } = prompt(&fresh.latch).digest().diff(&d2) else {
            panic!("expected a miss without the latch");
        };
        assert_eq!(changed[0].change, ChangeKind::Removed);
    }

    #[test]
    fn serde_shape() {
        let v = serde_json::to_value(deck()).unwrap();
        assert_eq!(v["detector"]["type"], "regex");
        assert_eq!(v["gates"][0]["kind"], "skill");
        let v = serde_json::to_value(Utterance::user("x")).unwrap();
        assert_eq!(v, serde_json::json!({"role": "user", "text": "x"}));
        assert_eq!(
            serde_json::to_value(SignalLatch::new()).unwrap(),
            serde_json::json!({})
        );
    }
}
