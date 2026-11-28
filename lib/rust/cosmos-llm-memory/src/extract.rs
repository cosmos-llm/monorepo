//! Extracting memory from a chat turn with a predict signature.
//!
//! The model only proposes. Everything that decides what is kept (the type
//! filter, the cap, de-duplication against the store, and whether anything
//! is written) is plain code after the call, so a model that misbehaves
//! cannot flood the store, and the admission prompt can be tuned on its own.
//!
//! A turn is extracted at most once per conversation. Its key is recorded
//! only after an attempt succeeds, so a failed call (an error, a refusal, a
//! reply cut off at the token limit, a reply that does not parse) can be
//! retried, while a successful one is never repeated.

use std::sync::{Arc, Mutex};
use std::time::SystemTime;

use cosmos_llm_adapter::JsonAdapter;
use cosmos_llm_predict::{CallOptions, LanguageModel, Module, Predict, PredictError, Usage};
use cosmos_llm_signature::{Field, Signature};
use cosmos_llm_tool::IdempotencyKeys;
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};

use crate::entry::{mint_id, MemoryEntry, MemoryKind, MemorySource};
use crate::render::{render_text, RenderOptions};
use crate::store::{MemorySnapshot, MemoryStore};

/// The event name an attempt is published under on an instrumentation bus.
pub const ATTEMPT_EVENT: &str = "extraction.attempt";

/// How many drafts one attempt keeps by default.
pub const DEFAULT_CAP: usize = 6;

/// How many characters of the user message and of the reply are sent.
pub const PAYLOAD_CHARS: usize = 4000;

/// How many characters of the user message an attempt record keeps.
pub const PREVIEW_CHARS: usize = 200;

/// The longest draft name kept, in characters. The prompt asks for 60.
pub const MAX_NAME_CHARS: usize = 80;

/// The longest draft description kept, in characters. The prompt asks for 140.
pub const MAX_DESCRIPTION_CHARS: usize = 200;

/// The kinds the extractor keeps unless told otherwise: the ones the
/// admission prompt asks for. The profile and rules have their own writers.
pub const DEFAULT_KINDS: [MemoryKind; 4] = [
    MemoryKind::User,
    MemoryKind::Feedback,
    MemoryKind::Project,
    MemoryKind::Reference,
];

/// The admission test, used as the signature's instructions.
pub const INSTRUCTIONS: &str = "\
You extract long-term memory from one turn of a conversation between a user and an assistant. \
Decide whether anything in this turn is worth remembering in future, unrelated conversations.

A fact is worth remembering only when ALL of these are true:
- It is about the user, their preferences, their tools, their ongoing work, or a stable \
reference (a project board, a channel, a teammate's name).
- It will plausibly still be true in a week.
- It would change how an assistant responds in a later, unrelated conversation.

A fact is NOT worth remembering when ANY of these is true:
- It is transient state: the current task, the file being edited right now.
- It is already in the existing memory.
- It is the user asking a question or describing a one-off bug.
- It is something the assistant said about itself.
- It is a code snippet, a tool output, or pasted content.

Types:
- user: who they are, their role, expertise, long-term goals.
- feedback: corrections and preferences about how to work.
- project: ongoing initiatives, deadlines, the reasons behind decisions.
- reference: pointers to external systems.

Most turns contain nothing worth remembering. Then return an empty list.";

/// A proposed entry, in the shape the model returns.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct MemoryEntryDraft {
    /// What the fact is about.
    #[serde(rename = "type")]
    pub kind: MemoryKind,
    /// A short title.
    pub name: String,
    /// One line.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub description: String,
    /// The fact.
    pub body: String,
}

impl MemoryEntryDraft {
    /// A draft.
    pub fn new(
        kind: MemoryKind,
        name: impl Into<String>,
        description: impl Into<String>,
        body: impl Into<String>,
    ) -> Self {
        Self {
            kind,
            name: name.into(),
            description: description.into(),
            body: body.into(),
        }
    }

    /// The draft from one element of the model's `entries`, trimmed and cut
    /// to length, or `None` when its type is unknown or its name or body is
    /// empty.
    pub fn from_value(value: &Value) -> Option<Self> {
        let obj = value.as_object()?;
        let text = |k: &str| obj.get(k).and_then(Value::as_str).map(str::trim);
        let kind = MemoryKind::parse(text("type")?)?;
        let name = text("name").filter(|s| !s.is_empty())?;
        let body = text("body").filter(|s| !s.is_empty())?;
        let description = text("description").unwrap_or_default();
        Some(Self::new(
            kind,
            cut(name, MAX_NAME_CHARS),
            cut(description, MAX_DESCRIPTION_CHARS),
            body,
        ))
    }

    /// What two drafts, or a draft and an entry, must share to be the same
    /// fact: the type and the lowercased, trimmed name.
    pub fn dedupe_key(&self) -> String {
        dedupe_key(self.kind, &self.name)
    }

    /// The entry this draft becomes, with a minted id and source `llm`.
    pub fn to_entry(&self) -> MemoryEntry {
        self.to_entry_from(MemorySource::Llm)
    }

    /// The entry this draft becomes, with a minted id and `source`.
    pub fn to_entry_from(&self, source: MemorySource) -> MemoryEntry {
        MemoryEntry::new(self.kind, self.name.clone(), self.body.clone())
            .with_description(self.description.clone())
            .with_source(source)
    }
}

fn dedupe_key(kind: MemoryKind, name: &str) -> String {
    format!("{}::{}", kind.as_str(), name.trim().to_lowercase())
}

pub(crate) fn cut(s: &str, max: usize) -> String {
    s.chars()
        .take(max)
        .collect::<String>()
        .trim_end()
        .to_owned()
}

/// One chat turn to extract from.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct ExtractionInput {
    /// The conversation, which scopes the idempotency key. Without one there
    /// is no key and every call runs: an empty key would collapse identical
    /// turns from unrelated conversations into one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub conversation_id: Option<String>,
    /// What the user said.
    pub user_message: String,
    /// What the assistant replied, if anything.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub assistant_reply: Option<String>,
}

impl ExtractionInput {
    /// A turn with no conversation id and no reply.
    pub fn new(user_message: impl Into<String>) -> Self {
        Self {
            user_message: user_message.into(),
            ..Self::default()
        }
    }

    /// Sets the conversation id.
    #[must_use]
    pub fn in_conversation(mut self, id: impl Into<String>) -> Self {
        self.conversation_id = Some(id.into());
        self
    }

    /// Sets the assistant reply.
    #[must_use]
    pub fn with_reply(mut self, reply: impl Into<String>) -> Self {
        self.assistant_reply = Some(reply.into());
        self
    }

    /// The idempotency key: SHA-256, in hex, of the JSON array
    /// `[conversation_id, user_message, assistant_reply]` (the reply `""`
    /// when absent), or `None` without a conversation id. The same recipe as
    /// open-design's turn signature.
    pub fn key(&self) -> Option<String> {
        let conversation = self.conversation_id.as_deref().filter(|c| !c.is_empty())?;
        let parts = json!([
            conversation,
            self.user_message,
            self.assistant_reply.as_deref().unwrap_or("")
        ]);
        let digest = Sha256::digest(parts.to_string().as_bytes());
        Some(digest.iter().map(|b| format!("{b:02x}")).collect())
    }
}

/// Whether drafts are only returned, or also written.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum ExtractMode {
    /// Return drafts and write nothing.
    #[default]
    Propose,
    /// Write drafts as active entries, if the store's config has `write` on.
    Write,
}

/// Why an attempt did not call the model.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum SkipReason {
    /// The store's config has `read` off.
    MemoryDisabled,
    /// The user message is empty.
    EmptyMessage,
    /// This turn was already extracted successfully.
    AlreadyExtracted,
    /// There was nothing to extract from, such as an exploration that kept
    /// no sources.
    NoSources,
}

/// Why an attempt failed. None of these record the turn's key.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum FailureKind {
    /// The reply was cut off at the token limit.
    Truncated,
    /// The provider withheld the reply or the model declined.
    Refused,
    /// The model call failed.
    Model,
    /// The reply did not parse, even after a correction turn.
    Parse,
    /// The store could not be read or written.
    Store,
    /// Anything else, such as a misconfigured predictor.
    Other,
}

impl FailureKind {
    /// The failure a predict error is.
    pub fn of(error: &PredictError) -> Self {
        match error {
            PredictError::Truncated { .. } => Self::Truncated,
            PredictError::Refused { .. } => Self::Refused,
            PredictError::Model(_) => Self::Model,
            PredictError::Parse { .. } => Self::Parse,
            PredictError::AllAttemptsFailed { last, .. } => Self::of(last),
            _ => Self::Other,
        }
    }
}

/// Drafts the post-processing dropped, by reason.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct DropCounts {
    /// Not an object, an unknown or disallowed type, an empty name or body,
    /// or refused by the candidate filter.
    #[serde(default)]
    pub invalid: usize,
    /// The same type and name as an earlier draft in the reply.
    #[serde(default)]
    pub repeated: usize,
    /// Past the cap.
    #[serde(default)]
    pub over_cap: usize,
    /// Already in the store, active or not.
    #[serde(default)]
    pub known: usize,
}

/// How an attempt ended.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(tag = "status", rename_all = "snake_case")]
pub enum AttemptOutcome {
    /// The model was not called.
    Skipped {
        /// Why.
        reason: SkipReason,
    },
    /// The model answered and its drafts were processed. The turn's key is
    /// recorded.
    Succeeded {
        /// The drafts kept, in reply order.
        proposed: Vec<MemoryEntryDraft>,
        /// Ids written, in write mode; empty when proposing.
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        written: Vec<String>,
        /// What was dropped.
        dropped: DropCounts,
    },
    /// Something failed. The turn's key is not recorded, so it can be
    /// retried.
    Failed {
        /// What failed.
        failure: FailureKind,
        /// The error, as text.
        message: String,
    },
}

/// The record of one extraction attempt, published as [`ATTEMPT_EVENT`].
///
/// It carries a preview of the user message. Pass it through a redactor
/// before it leaves the process.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct ExtractionAttempt {
    /// Schema version, currently 1.
    pub v: u32,
    /// The turn's idempotency key, when it has a conversation id.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub key: Option<String>,
    /// The conversation.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub conversation_id: Option<String>,
    /// The mode that applied: `write` only when asked for and the store's
    /// config has `write` on.
    pub mode: ExtractMode,
    /// The first [`PREVIEW_CHARS`] characters of the user message.
    pub user_preview: String,
    /// What the model call cost, when it was made and reported.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub usage: Option<Usage>,
    /// How it ended.
    #[serde(flatten)]
    pub outcome: AttemptOutcome,
}

impl ExtractionAttempt {
    /// Whether the attempt succeeded.
    pub fn succeeded(&self) -> bool {
        matches!(self.outcome, AttemptOutcome::Succeeded { .. })
    }

    /// The drafts kept, or none.
    pub fn proposed(&self) -> &[MemoryEntryDraft] {
        match &self.outcome {
            AttemptOutcome::Succeeded { proposed, .. } => proposed,
            _ => &[],
        }
    }

    /// The ids written, or none.
    pub fn written(&self) -> &[String] {
        match &self.outcome {
            AttemptOutcome::Succeeded { written, .. } => written,
            _ => &[],
        }
    }
}

/// The `MemoryExtraction` signature: `existing_memory, user_message,
/// assistant_reply -> entries`, with [`INSTRUCTIONS`] as its instructions.
pub fn signature() -> Signature {
    Signature::builder()
        .instructions(INSTRUCTIONS)
        .field(
            Field::input("existing_memory")
                .desc("What is already remembered, as markdown, or (empty)."),
        )
        .field(Field::input("user_message").desc("The user's message in this turn."))
        .field(
            Field::input("assistant_reply")
                .desc("The assistant's reply in this turn, or (none)."),
        )
        .field(Field::output("entries").ty("array").desc(
            "The facts worth remembering, each an object \
             {\"type\": \"user|feedback|project|reference\", \"name\": \"short title, at most 60 characters\", \
             \"description\": \"one line, at most 140 characters\", \"body\": \"the fact, 1-3 sentences\"}. \
             An empty array when nothing qualifies.",
        ))
        .build()
        .expect("the extraction signature is valid")
}

/// A predictor for [`signature`] over `model`, using the JSON adapter.
/// Change its instructions with `Predict::with_instructions` and pass it to
/// [`Extractor::with_predictor`] to tune the admission test.
pub fn predictor(model: Arc<dyn LanguageModel>) -> Predict {
    Predict::new(signature(), model).adapter(Arc::new(JsonAdapter::new()))
}

type Filter = Arc<dyn Fn(&MemoryEntryDraft) -> bool + Send + Sync>;
type Observer = Arc<dyn Fn(&ExtractionAttempt) + Send + Sync>;

/// Turns chat turns into memory drafts, and optionally writes them.
///
/// ```
/// # tokio_test::block_on(async {
/// use std::sync::Arc;
/// use cosmos_llm_memory::extract::{ExtractionInput, Extractor};
/// use cosmos_llm_memory::{MemoryStore, VfsStore};
/// # use cosmos_llm_predict::{CallOptions, Completion, LanguageModel, PredictError};
/// # use cosmos_llm_adapter::Message;
/// # use futures_util::future::BoxFuture;
/// # struct Fixed;
/// # impl LanguageModel for Fixed {
/// #     fn complete<'a>(&'a self, _: &'a [Message], _: &'a CallOptions)
/// #         -> BoxFuture<'a, Result<Completion, PredictError>> {
/// #         Box::pin(async { Ok(Completion { text: r#"{"entries": [{"type": "feedback", "name": "Tabs", "body": "Indent with tabs."}]}"#.into(), ..Completion::default() }) })
/// #     }
/// #     fn identity(&self) -> String { "fixed".into() }
/// # }
/// # let model: Arc<dyn LanguageModel> = Arc::new(Fixed);
///
/// let extractor = Extractor::new(model);
/// let mut store = VfsStore::in_memory("memory");
/// let turn = ExtractionInput::new("Always indent with tabs, please.").in_conversation("c1");
///
/// let attempt = extractor.extract(&mut store, &turn).await;
/// assert_eq!(attempt.proposed()[0].name, "Tabs");
/// assert!(store.snapshot().unwrap().entries.is_empty(), "proposing writes nothing");
/// # })
/// ```
pub struct Extractor {
    predictor: Arc<dyn Module>,
    options: CallOptions,
    mode: ExtractMode,
    cap: usize,
    kinds: Vec<MemoryKind>,
    filter: Option<Filter>,
    observer: Option<Observer>,
    keys: Mutex<IdempotencyKeys>,
}

impl std::fmt::Debug for Extractor {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Extractor")
            .field("mode", &self.mode)
            .field("cap", &self.cap)
            .field("kinds", &self.kinds)
            .finish_non_exhaustive()
    }
}

impl Extractor {
    /// An extractor that asks `model` through [`predictor`], proposes only,
    /// keeps [`DEFAULT_CAP`] drafts of [`DEFAULT_KINDS`], and remembers the
    /// last 256 turns.
    pub fn new(model: Arc<dyn LanguageModel>) -> Self {
        Self::with_predictor(Arc::new(predictor(model)))
    }

    /// An extractor over any module that takes [`signature`]'s inputs and
    /// returns an `entries` array.
    pub fn with_predictor(predictor: Arc<dyn Module>) -> Self {
        Self {
            predictor,
            options: CallOptions::default(),
            mode: ExtractMode::Propose,
            cap: DEFAULT_CAP,
            kinds: DEFAULT_KINDS.to_vec(),
            filter: None,
            observer: None,
            keys: Mutex::new(IdempotencyKeys::default()),
        }
    }

    /// Sets the mode. [`ExtractMode::Write`] still only proposes while the
    /// store's config has `write` off.
    #[must_use]
    pub fn mode(mut self, mode: ExtractMode) -> Self {
        self.mode = mode;
        self
    }

    /// Sets how many drafts one attempt keeps.
    #[must_use]
    pub fn cap(mut self, cap: usize) -> Self {
        self.cap = cap;
        self
    }

    /// Sets the kinds kept; drafts of any other kind are dropped.
    #[must_use]
    pub fn kinds(mut self, kinds: impl Into<Vec<MemoryKind>>) -> Self {
        self.kinds = kinds.into();
        self
    }

    /// Sets per-call options for the model, such as `max_tokens`.
    #[must_use]
    pub fn options(mut self, options: CallOptions) -> Self {
        self.options = options;
        self
    }

    /// Sets how many turn keys are remembered.
    #[must_use]
    pub fn remember(self, turns: usize) -> Self {
        Self {
            keys: Mutex::new(IdempotencyKeys::new(turns)),
            ..self
        }
    }

    /// Drops drafts for which `keep` returns false.
    #[must_use]
    pub fn filter(
        mut self,
        keep: impl Fn(&MemoryEntryDraft) -> bool + Send + Sync + 'static,
    ) -> Self {
        self.filter = Some(Arc::new(keep));
        self
    }

    /// Calls `observe` with every attempt, as the [`ATTEMPT_EVENT`] hook for
    /// an instrumentation bus.
    #[must_use]
    pub fn on_attempt(
        mut self,
        observe: impl Fn(&ExtractionAttempt) + Send + Sync + 'static,
    ) -> Self {
        self.observer = Some(Arc::new(observe));
        self
    }

    /// Extracts from one turn and returns the attempt record. It never
    /// returns an error: failures are [`AttemptOutcome::Failed`].
    pub async fn extract<S>(&self, store: &mut S, input: &ExtractionInput) -> ExtractionAttempt
    where
        S: MemoryStore + ?Sized,
    {
        let key = input.key();
        let mut attempt = ExtractionAttempt {
            v: 1,
            key: key.clone(),
            conversation_id: input.conversation_id.clone(),
            mode: ExtractMode::Propose,
            user_preview: input.user_message.chars().take(PREVIEW_CHARS).collect(),
            usage: None,
            outcome: AttemptOutcome::Skipped {
                reason: SkipReason::EmptyMessage,
            },
        };
        attempt.outcome = self.run(store, input, key.as_deref(), &mut attempt).await;
        if attempt.succeeded() {
            if let Some(k) = &key {
                self.lock_keys().record(k.clone());
            }
        }
        if let Some(observe) = &self.observer {
            observe(&attempt);
        }
        attempt
    }

    fn lock_keys(&self) -> std::sync::MutexGuard<'_, IdempotencyKeys> {
        self.keys.lock().unwrap_or_else(|p| p.into_inner())
    }

    async fn run<S>(
        &self,
        store: &mut S,
        input: &ExtractionInput,
        key: Option<&str>,
        attempt: &mut ExtractionAttempt,
    ) -> AttemptOutcome
    where
        S: MemoryStore + ?Sized,
    {
        let skip = |reason| AttemptOutcome::Skipped { reason };
        let user = input.user_message.trim();
        if user.is_empty() {
            return skip(SkipReason::EmptyMessage);
        }
        let config = match store.config() {
            Ok(c) => c,
            Err(e) => return failed(FailureKind::Store, e),
        };
        if !config.read {
            return skip(SkipReason::MemoryDisabled);
        }
        if key.is_some_and(|k| self.lock_keys().contains(k)) {
            return skip(SkipReason::AlreadyExtracted);
        }
        let snapshot = match store.snapshot() {
            Ok(s) => s,
            Err(e) => return failed(FailureKind::Store, e),
        };
        if self.mode == ExtractMode::Write && config.write {
            attempt.mode = ExtractMode::Write;
        }

        let existing = render_text(&snapshot, &RenderOptions::default());
        let reply = input
            .assistant_reply
            .as_deref()
            .map(str::trim)
            .filter(|r| !r.is_empty());
        let mut inputs = Map::new();
        inputs.insert(
            "existing_memory".into(),
            Value::String(if existing.is_empty() {
                "(empty)".into()
            } else {
                existing
            }),
        );
        inputs.insert(
            "user_message".into(),
            Value::String(cut(user, PAYLOAD_CHARS)),
        );
        inputs.insert(
            "assistant_reply".into(),
            Value::String(reply.map_or_else(|| "(none)".into(), |r| cut(r, PAYLOAD_CHARS))),
        );

        let prediction = match self.predictor.forward(&inputs, &self.options).await {
            Ok(p) => p,
            Err(e) => return failed(FailureKind::of(&e), e),
        };
        attempt.usage = prediction.usage.clone();
        let raw = match prediction.get("entries") {
            Some(Value::Array(items)) => items.clone(),
            Some(Value::Null) | None => Vec::new(),
            Some(other) => {
                return AttemptOutcome::Failed {
                    failure: FailureKind::Parse,
                    message: format!("entries is not an array: {other}"),
                }
            }
        };

        let (proposed, dropped) = select_drafts(
            &raw,
            &snapshot,
            &self.kinds,
            self.cap,
            self.filter.as_deref(),
        );
        let mut written = Vec::new();
        if attempt.mode == ExtractMode::Write {
            if let Err(message) =
                write_drafts(store, &proposed, &snapshot, MemorySource::Llm, &mut written)
            {
                return AttemptOutcome::Failed {
                    failure: FailureKind::Store,
                    message,
                };
            }
        }
        AttemptOutcome::Succeeded {
            proposed,
            written,
            dropped,
        }
    }
}

/// Writes `drafts` as active entries with `source`, each under a fresh id,
/// pushing each id to `written` as it lands. The error names the ids
/// already written.
pub(crate) fn write_drafts<S>(
    store: &mut S,
    drafts: &[MemoryEntryDraft],
    snapshot: &MemorySnapshot,
    source: MemorySource,
    written: &mut Vec<String>,
) -> Result<(), String>
where
    S: MemoryStore + ?Sized,
{
    let mut taken: Vec<String> = snapshot.entries.iter().map(|e| e.id.clone()).collect();
    for draft in drafts {
        let mut entry = draft.to_entry_from(source).touched(SystemTime::now());
        entry.id = unique_id(draft, &taken);
        if let Err(e) = store.put(&entry, true) {
            let mut message = e.to_string();
            if !written.is_empty() {
                message.push_str(&format!(" (after writing {})", written.join(", ")));
            }
            return Err(message);
        }
        taken.push(entry.id.clone());
        written.push(entry.id);
    }
    Ok(())
}

/// Validation, the candidate filter, de-duplication within the reply,
/// the cap, then de-duplication against the store.
pub(crate) fn select_drafts(
    raw: &[Value],
    snapshot: &MemorySnapshot,
    kinds: &[MemoryKind],
    cap: usize,
    filter: Option<&(dyn Fn(&MemoryEntryDraft) -> bool + Send + Sync)>,
) -> (Vec<MemoryEntryDraft>, DropCounts) {
    let mut dropped = DropCounts::default();
    let mut seen: Vec<String> = Vec::new();
    let mut kept: Vec<MemoryEntryDraft> = Vec::new();
    for value in raw {
        let draft = MemoryEntryDraft::from_value(value)
            .filter(|d| kinds.contains(&d.kind))
            .filter(|d| filter.map_or(true, |keep| keep(d)));
        let Some(draft) = draft else {
            dropped.invalid += 1;
            continue;
        };
        let k = draft.dedupe_key();
        if seen.contains(&k) {
            dropped.repeated += 1;
            continue;
        }
        seen.push(k);
        kept.push(draft);
    }
    if kept.len() > cap {
        dropped.over_cap = kept.len() - cap;
        kept.truncate(cap);
    }
    let known: Vec<String> = snapshot
        .entries
        .iter()
        .map(|e| dedupe_key(e.kind, &e.name))
        .collect();
    let before = kept.len();
    kept.retain(|d| !known.contains(&d.dedupe_key()));
    dropped.known = before - kept.len();
    (kept, dropped)
}

pub(crate) fn failed(failure: FailureKind, error: impl std::fmt::Display) -> AttemptOutcome {
    AttemptOutcome::Failed {
        failure,
        message: error.to_string(),
    }
}

/// The draft's minted id, with `_2`, `_3`, ... added when another entry
/// already has it (two names that slug the same).
fn unique_id(draft: &MemoryEntryDraft, taken: &[String]) -> String {
    let base = mint_id(draft.kind, &draft.name);
    if !taken.contains(&base) {
        return base;
    }
    (2..)
        .map(|n| format!("{base}_{n}"))
        .find(|id| !taken.contains(id))
        .unwrap_or(base)
}

/// How well extracted drafts match a devset label, from 0 to 1.
///
/// Names are free text, so this compares types: the count of types the two
/// lists share (as multisets) over the longer list's length. Two empty lists
/// score 1, so a junk turn that yields nothing is a full score, and any
/// draft for a junk turn scores 0.
///
/// ```
/// use cosmos_llm_memory::extract::{admission_score, MemoryEntryDraft};
/// use cosmos_llm_memory::MemoryKind;
///
/// let fb = MemoryEntryDraft::new(MemoryKind::Feedback, "Tabs", "", "Use tabs.");
/// assert_eq!(admission_score(&[], &[]), 1.0);
/// assert_eq!(admission_score(&[fb.clone()], &[]), 0.0);
/// assert_eq!(admission_score(&[fb.clone()], &[fb]), 1.0);
/// ```
pub fn admission_score(predicted: &[MemoryEntryDraft], expected: &[MemoryEntryDraft]) -> f64 {
    let longest = predicted.len().max(expected.len());
    if longest == 0 {
        return 1.0;
    }
    let mut left: Vec<MemoryKind> = expected.iter().map(|d| d.kind).collect();
    let mut shared = 0usize;
    for d in predicted {
        if let Some(at) = left.iter().position(|k| *k == d.kind) {
            left.swap_remove(at);
            shared += 1;
        }
    }
    shared as f64 / longest as f64
}

/// The bundled devset: JSONL rows with `existing_memory`, `user_message` and
/// `assistant_reply` inputs and an `entries` label, mixing turns worth
/// remembering with junk turns that should yield nothing.
pub const DEVSET: &str = include_str!("../data/extraction_devset.jsonl");
