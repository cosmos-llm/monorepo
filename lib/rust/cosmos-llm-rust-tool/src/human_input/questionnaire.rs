//! Collecting several answers, then confirming them once.
//!
//! The flow is collect, draft, confirm:
//!
//! 1. [`Questionnaire::remaining`] is pure: the questions plus what is already
//!    known give the questions still open and a summary of the rest.
//! 2. [`Questionnaire::draft`] opens a [`Draft`] with a random id and nonce
//!    that expires after [`DRAFT_TTL`].
//! 3. [`Confirmations::confirm`] checks the answers are complete and valid,
//!    and records them. It is idempotent by answer digest: confirming the
//!    same answers again returns the same [`Confirmation`], and different
//!    answers for an already-confirmed draft are an error.

use std::collections::HashMap;
use std::time::Duration;

use serde::{Deserialize, Serialize};
use serde_json::Value;

use super::schema::validate_answer;
use super::{random_hex, schema_digest, Answers};
use crate::IdempotencyKeys;

/// How long a [`Draft`] can be confirmed for.
pub const DRAFT_TTL: Duration = Duration::from_secs(15 * 60);

/// One question of a [`Questionnaire`].
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Question {
    /// Its id, the key of its answer.
    pub id: String,
    /// The question, in words.
    pub prompt: String,
    /// A JSON Schema for the answer. `null` accepts anything.
    #[serde(default)]
    pub schema: Value,
    /// Whether confirming needs an answer to it.
    #[serde(default = "yes")]
    pub required: bool,
}

fn yes() -> bool {
    true
}

impl Question {
    /// A required question accepting any answer.
    pub fn new(id: impl Into<String>, prompt: impl Into<String>) -> Self {
        Self {
            id: id.into(),
            prompt: prompt.into(),
            schema: Value::Null,
            required: true,
        }
    }

    /// Sets the answer schema.
    #[must_use]
    pub fn with_schema(mut self, schema: Value) -> Self {
        self.schema = schema;
        self
    }

    /// Makes the question optional.
    #[must_use]
    pub fn optional(mut self) -> Self {
        self.required = false;
        self
    }
}

/// A list of questions to collect answers for.
///
/// # Examples
///
/// ```rust
/// use cosmos_llm_tool::human_input::{Confirmations, Question, Questionnaire};
/// use serde_json::{json, Map};
///
/// let q = Questionnaire::new(vec![
///     Question::new("audience", "Who is it for?"),
///     Question::new("tone", "Formal or casual?")
///         .with_schema(json!({"enum": ["formal", "casual"]})),
/// ]);
/// let mut known = Map::new();
/// known.insert("audience".into(), json!("developers"));
/// assert_eq!(q.remaining(&known).remaining[0].id, "tone");
///
/// let draft = q.draft(known, 1_000);
/// let mut book = Confirmations::default();
/// let answers: Map<_, _> = [("tone".to_string(), json!("casual"))].into_iter().collect();
/// let first = book.confirm(&q, &draft, &draft.nonce, answers.clone(), 2_000).unwrap();
/// let again = book.confirm(&q, &draft, &draft.nonce, answers, 3_000).unwrap();
/// assert_eq!(first, again);
/// ```
#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Questionnaire {
    /// The questions, in the order to ask them.
    pub questions: Vec<Question>,
}

/// What [`Questionnaire::remaining`] found.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Collected {
    /// Questions without an answer yet, required ones first, then in order.
    pub remaining: Vec<Question>,
    /// Ids that have an answer.
    pub answered: Vec<String>,
    /// One line per answered question (`id: value`), for a prompt or a UI.
    pub summary: String,
    /// Whether every required question has an answer.
    pub complete: bool,
}

/// An open set of answers waiting for confirmation.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Draft {
    /// The draft's id.
    pub id: String,
    /// A 24-byte random value, as hex, that the confirming party presents.
    pub nonce: String,
    /// [`Questionnaire::digest`] of the questionnaire it was drafted from.
    pub questionnaire_digest: String,
    /// The answers known when the draft was opened.
    #[serde(default)]
    pub known: Answers,
    /// When it was opened, in Unix milliseconds.
    pub created_at_ms: u64,
    /// When it stops being confirmable, in Unix milliseconds.
    pub expires_at_ms: u64,
}

/// A confirmed set of answers.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Confirmation {
    /// The draft confirmed.
    pub draft_id: String,
    /// Every answer: the draft's known ones, overridden by those confirmed.
    pub answers: Answers,
    /// [`schema_digest`] of `answers`, what makes confirming idempotent.
    pub answers_digest: String,
    /// When it was confirmed, in Unix milliseconds.
    pub confirmed_at_ms: u64,
}

/// Why [`Confirmations::confirm`] refused.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, thiserror::Error)]
#[non_exhaustive]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ConfirmError {
    /// Required questions have no answer.
    #[error("missing answers: {}", missing.join(", "))]
    Incomplete {
        /// Their ids, in questionnaire order.
        missing: Vec<String>,
    },
    /// Answers for ids the questionnaire does not have.
    #[error("unknown questions: {}", ids.join(", "))]
    Unknown {
        /// The ids.
        ids: Vec<String>,
    },
    /// An answer does not match its question's schema.
    #[error("answer to {id} is invalid: {message}")]
    Invalid {
        /// The question.
        id: String,
        /// What was wrong.
        message: String,
    },
    /// The draft was already confirmed with different answers.
    #[error("draft {draft_id} was already confirmed with different answers")]
    Conflict {
        /// The draft.
        draft_id: String,
    },
    /// The draft is past its expiry.
    #[error("draft {draft_id} has expired")]
    Expired {
        /// The draft.
        draft_id: String,
    },
    /// The nonce presented is not the draft's, or the draft belongs to a
    /// different questionnaire.
    #[error("draft {draft_id} does not match")]
    Mismatch {
        /// The draft.
        draft_id: String,
    },
}

impl Questionnaire {
    /// A questionnaire of `questions`.
    pub fn new(questions: Vec<Question>) -> Self {
        Self { questions }
    }

    /// A digest of the questions (ids, prompts, schemas, required), so a
    /// draft cannot be confirmed against a questionnaire that changed.
    pub fn digest(&self) -> String {
        schema_digest(&serde_json::to_value(self).unwrap_or(Value::Null))
    }

    /// The questions still open given `known`, and a summary. Pure.
    pub fn remaining(&self, known: &Answers) -> Collected {
        let (answered, mut open): (Vec<&Question>, Vec<&Question>) = self
            .questions
            .iter()
            .partition(|q| known.get(&q.id).is_some_and(|v| !v.is_null()));
        // Stable: required first, otherwise questionnaire order.
        open.sort_by_key(|q| !q.required);
        let summary = answered
            .iter()
            .map(|q| format!("{}: {}", q.id, render(&known[&q.id])))
            .collect::<Vec<_>>()
            .join("\n");
        Collected {
            complete: open.iter().all(|q| !q.required),
            remaining: open.into_iter().cloned().collect(),
            answered: answered.into_iter().map(|q| q.id.clone()).collect(),
            summary,
        }
    }

    /// Opens a draft over `known` at `now_ms`, expiring after [`DRAFT_TTL`].
    pub fn draft(&self, known: Answers, now_ms: u64) -> Draft {
        let ttl = u64::try_from(DRAFT_TTL.as_millis()).unwrap_or(u64::MAX);
        Draft {
            id: random_hex(16),
            nonce: random_hex(24),
            questionnaire_digest: self.digest(),
            known,
            created_at_ms: now_ms,
            expires_at_ms: now_ms.saturating_add(ttl),
        }
    }

    fn missing(&self, answers: &Answers) -> Vec<String> {
        self.questions
            .iter()
            .filter(|q| q.required && answers.get(&q.id).map_or(true, Value::is_null))
            .map(|q| q.id.clone())
            .collect()
    }
}

fn render(v: &Value) -> String {
    match v {
        Value::String(s) => s.clone(),
        other => other.to_string(),
    }
}

/// The confirmations made so far, keyed by draft id, keeping the most recent
/// [`DEFAULT_CAPACITY`](crate::idempotency::DEFAULT_CAPACITY).
///
/// A confirmation is recorded only once the answers are complete and valid
/// (record after success, as in [`IdempotencyKeys`]), so a refused confirm can
/// be retried with corrected answers.
#[derive(Debug, Clone, Default)]
pub struct Confirmations {
    keys: IdempotencyKeys,
    by_draft: HashMap<String, Confirmation>,
}

impl Confirmations {
    /// A book keeping at most `capacity` confirmations.
    pub fn new(capacity: usize) -> Self {
        Self {
            keys: IdempotencyKeys::new(capacity),
            by_draft: HashMap::new(),
        }
    }

    /// The confirmation of `draft_id`, if any.
    pub fn get(&self, draft_id: &str) -> Option<&Confirmation> {
        self.by_draft.get(draft_id)
    }

    /// Confirms `draft` with `answers` (merged over the draft's known
    /// answers), presenting `nonce`, at `now_ms`.
    ///
    /// # Errors
    ///
    /// [`ConfirmError::Mismatch`] for a wrong nonce or questionnaire,
    /// [`ConfirmError::Conflict`] when the draft was confirmed with other
    /// answers, [`ConfirmError::Expired`] past the draft's expiry, and
    /// [`ConfirmError::Unknown`], [`ConfirmError::Invalid`] or
    /// [`ConfirmError::Incomplete`] for the answers themselves.
    pub fn confirm(
        &mut self,
        questionnaire: &Questionnaire,
        draft: &Draft,
        nonce: &str,
        answers: Answers,
        now_ms: u64,
    ) -> Result<Confirmation, ConfirmError> {
        if nonce != draft.nonce || questionnaire.digest() != draft.questionnaire_digest {
            return Err(ConfirmError::Mismatch {
                draft_id: draft.id.clone(),
            });
        }
        let mut merged = draft.known.clone();
        merged.extend(answers);
        let digest = schema_digest(&Value::Object(merged.clone()));

        // Idempotent before anything else: a repeat after expiry still gets
        // its confirmation back.
        if let Some(done) = self.by_draft.get(&draft.id) {
            return if done.answers_digest == digest {
                Ok(done.clone())
            } else {
                Err(ConfirmError::Conflict {
                    draft_id: draft.id.clone(),
                })
            };
        }
        if now_ms > draft.expires_at_ms {
            return Err(ConfirmError::Expired {
                draft_id: draft.id.clone(),
            });
        }

        let mut unknown: Vec<String> = merged
            .keys()
            .filter(|k| !questionnaire.questions.iter().any(|q| &q.id == *k))
            .cloned()
            .collect();
        if !unknown.is_empty() {
            unknown.sort();
            return Err(ConfirmError::Unknown { ids: unknown });
        }
        for q in &questionnaire.questions {
            if let Some(v) = merged.get(&q.id).filter(|v| !v.is_null()) {
                validate_answer(&q.schema, v).map_err(|message| ConfirmError::Invalid {
                    id: q.id.clone(),
                    message,
                })?;
            }
        }
        let missing = questionnaire.missing(&merged);
        if !missing.is_empty() {
            return Err(ConfirmError::Incomplete { missing });
        }

        let confirmation = Confirmation {
            draft_id: draft.id.clone(),
            answers: merged,
            answers_digest: digest,
            confirmed_at_ms: now_ms,
        };
        self.keys.record(draft.id.clone());
        self.by_draft.insert(draft.id.clone(), confirmation.clone());
        let keys = &self.keys;
        self.by_draft.retain(|id, _| keys.contains(id));
        Ok(confirmation)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn q() -> Questionnaire {
        Questionnaire::new(vec![
            Question::new("name", "Project name?").with_schema(json!({"type": "string"})),
            Question::new("notes", "Anything else?").optional(),
            Question::new("size", "How big?").with_schema(json!({"enum": ["s", "m", "l"]})),
        ])
    }

    fn answers(pairs: &[(&str, Value)]) -> Answers {
        pairs
            .iter()
            .map(|(k, v)| ((*k).to_string(), v.clone()))
            .collect()
    }

    #[test]
    fn remaining_is_pure_and_orders_required_first() {
        let known = answers(&[("name", json!("atlas"))]);
        let c = q().remaining(&known);
        let ids: Vec<_> = c.remaining.iter().map(|q| q.id.as_str()).collect();
        assert_eq!(ids, ["size", "notes"]);
        assert_eq!(c.answered, ["name"]);
        assert_eq!(c.summary, "name: atlas");
        assert!(!c.complete);
        assert_eq!(q().remaining(&known), c);

        let done = q().remaining(&answers(&[("name", json!("a")), ("size", json!("m"))]));
        assert!(done.complete);
        assert_eq!(done.remaining.len(), 1);
    }

    #[test]
    fn confirm_twice_is_idempotent_and_different_answers_conflict() {
        let q = q();
        let draft = q.draft(answers(&[("name", json!("atlas"))]), 0);
        assert_eq!(draft.nonce.len(), 48);
        assert_eq!(draft.expires_at_ms, 15 * 60 * 1000);
        let mut book = Confirmations::default();

        let a = answers(&[("size", json!("m"))]);
        let first = book
            .confirm(&q, &draft, &draft.nonce, a.clone(), 10)
            .unwrap();
        let second = book.confirm(&q, &draft, &draft.nonce, a, 20).unwrap();
        assert_eq!(first, second);
        assert_eq!(first.confirmed_at_ms, 10);
        assert_eq!(first.answers["name"], "atlas");

        let err = book
            .confirm(
                &q,
                &draft,
                &draft.nonce,
                answers(&[("size", json!("l"))]),
                30,
            )
            .unwrap_err();
        assert!(matches!(err, ConfirmError::Conflict { .. }));
        assert_eq!(book.get(&draft.id), Some(&first));
    }

    #[test]
    fn confirm_names_missing_and_lets_you_retry() {
        let q = q();
        let draft = q.draft(Answers::new(), 0);
        let mut book = Confirmations::default();
        let err = book
            .confirm(&q, &draft, &draft.nonce, Answers::new(), 1)
            .unwrap_err();
        assert_eq!(
            err,
            ConfirmError::Incomplete {
                missing: vec!["name".into(), "size".into()]
            }
        );
        assert_eq!(err.to_string(), "missing answers: name, size");

        let bad = answers(&[("name", json!("a")), ("size", json!("xl"))]);
        assert!(matches!(
            book.confirm(&q, &draft, &draft.nonce, bad, 1),
            Err(ConfirmError::Invalid { id, .. }) if id == "size"
        ));
        let extra = answers(&[("name", json!("a")), ("size", json!("s")), ("zz", json!(1))]);
        assert_eq!(
            book.confirm(&q, &draft, &draft.nonce, extra, 1),
            Err(ConfirmError::Unknown {
                ids: vec!["zz".into()]
            })
        );
        let good = answers(&[("name", json!("a")), ("size", json!("s"))]);
        assert!(book.confirm(&q, &draft, &draft.nonce, good, 1).is_ok());
    }

    #[test]
    fn expiry_nonce_and_questionnaire_are_checked() {
        let q = q();
        let draft = q.draft(answers(&[("name", json!("a"))]), 0);
        let mut book = Confirmations::default();
        let a = answers(&[("size", json!("s"))]);
        assert!(matches!(
            book.confirm(&q, &draft, "wrong", a.clone(), 1),
            Err(ConfirmError::Mismatch { .. })
        ));
        let other = Questionnaire::new(vec![Question::new("name", "?")]);
        assert!(matches!(
            book.confirm(&other, &draft, &draft.nonce, a.clone(), 1),
            Err(ConfirmError::Mismatch { .. })
        ));
        assert!(matches!(
            book.confirm(&q, &draft, &draft.nonce, a.clone(), draft.expires_at_ms + 1),
            Err(ConfirmError::Expired { .. })
        ));
        // Confirmed in time, a repeat after expiry still returns it.
        let ok = book
            .confirm(&q, &draft, &draft.nonce, a.clone(), 5)
            .unwrap();
        let late = book
            .confirm(&q, &draft, &draft.nonce, a, draft.expires_at_ms + 1)
            .unwrap();
        assert_eq!(ok, late);
    }

    #[test]
    fn the_book_is_bounded() {
        let q = Questionnaire::new(vec![Question::new("a", "?")]);
        let mut book = Confirmations::new(1);
        let d1 = q.draft(Answers::new(), 0);
        let d2 = q.draft(Answers::new(), 0);
        let a = answers(&[("a", json!(1))]);
        book.confirm(&q, &d1, &d1.nonce, a.clone(), 1).unwrap();
        book.confirm(&q, &d2, &d2.nonce, a, 1).unwrap();
        assert!(book.get(&d1.id).is_none());
        assert!(book.get(&d2.id).is_some());
    }
}
