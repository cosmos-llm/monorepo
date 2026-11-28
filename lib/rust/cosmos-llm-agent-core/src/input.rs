//! Human input in the core (../TODO/-1134): the interactive end of the
//! `ask_user` tool, and an answer cache kept in the session log.
//!
//! The tool raises a [`HumanInputRequest`] through a
//! [`HumanInputGate`](cosmos_llm_tool::human_input::HumanInputGate). On a cache
//! miss the gate sends `AgentEvent::InputRequested` (which reaches the
//! frontend as `Event::Agent`, or `Event::Subagent` from a subagent) and asks
//! the [`InteractiveAsker`], which parks the question on a oneshot until
//! `Op::RespondInput` arrives with the same request id.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};

use cosmos_llm_tool::human_input::{
    AnswerCache, Asker, CacheKey, HumanInputRequest, InputScope, MemoryAnswerCache, UserAnswer,
};
use futures_util::future::BoxFuture;
use serde_json::Value;
use tokio::sync::oneshot;

use crate::record::Record;
use crate::session::SessionWriter;

/// Answers that arrived before their question, kept at most this many.
const MAX_EARLY: usize = 64;

#[derive(Default)]
struct State {
    pending: HashMap<String, oneshot::Sender<UserAnswer>>,
    early: HashMap<String, UserAnswer>,
}

fn lock(m: &Mutex<State>) -> std::sync::MutexGuard<'_, State> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

/// Waits for the frontend's answer to each question, keyed by request id.
///
/// An answer that beats its question (the frontend saw the event before the
/// gate started waiting) is kept and used when the question arrives. A
/// question whose wait is dropped (timeout, interrupt) is forgotten.
#[derive(Default)]
pub struct InteractiveAsker {
    state: Mutex<State>,
}

impl std::fmt::Debug for InteractiveAsker {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("InteractiveAsker")
            .field("pending", &self.pending())
            .finish()
    }
}

struct Cleanup<'a> {
    asker: &'a InteractiveAsker,
    id: &'a str,
}

impl Drop for Cleanup<'_> {
    fn drop(&mut self) {
        lock(&self.asker.state).pending.remove(self.id);
    }
}

impl InteractiveAsker {
    /// An asker with nothing waiting.
    pub fn new() -> Arc<Self> {
        Arc::new(Self::default())
    }

    /// Delivers an answer. Returns whether a question was waiting (an answer
    /// with no question yet is kept for it and also returns `false`).
    pub fn resolve(&self, request_id: &str, answer: UserAnswer) -> bool {
        let mut st = lock(&self.state);
        match st.pending.remove(request_id) {
            Some(tx) => tx.send(answer).is_ok(),
            None => {
                if st.early.len() < MAX_EARLY {
                    st.early.insert(request_id.to_owned(), answer);
                }
                false
            }
        }
    }

    /// The requests waiting for an answer.
    pub fn pending(&self) -> Vec<String> {
        let mut v: Vec<_> = lock(&self.state).pending.keys().cloned().collect();
        v.sort();
        v
    }
}

impl Asker for InteractiveAsker {
    fn ask<'a>(&'a self, req: &'a HumanInputRequest) -> BoxFuture<'a, UserAnswer> {
        Box::pin(async move {
            let rx = {
                let mut st = lock(&self.state);
                if let Some(a) = st.early.remove(&req.id) {
                    return a;
                }
                let (tx, rx) = oneshot::channel();
                st.pending.insert(req.id.clone(), tx);
                rx
            };
            let _cleanup = Cleanup {
                asker: self,
                id: &req.id,
            };
            // The sender only goes away with the core: nobody left to ask.
            rx.await.unwrap_or(UserAnswer::Unavailable)
        })
    }
}

/// An [`AnswerCache`] that also appends conversation- and project-scoped
/// answers to the session log as [`Record::InputAnswered`], so a resumed
/// session still has them. Run-scoped answers stay in memory: no later run
/// can use them.
///
/// The log is per session, so a project-scoped answer lasts as long as the
/// session and its resumes, not across new sessions.
pub struct SessionAnswerCache {
    memory: MemoryAnswerCache,
    writer: Option<Arc<SessionWriter>>,
}

impl std::fmt::Debug for SessionAnswerCache {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("SessionAnswerCache")
            .field("answers", &self.memory.len())
            .field("logged", &self.writer.is_some())
            .finish()
    }
}

impl SessionAnswerCache {
    /// A cache holding `answers` (from [`LoadedSession::answers`](crate::LoadedSession))
    /// that logs new ones through `writer`.
    pub fn new(writer: Option<Arc<SessionWriter>>, answers: Vec<(CacheKey, Value)>) -> Self {
        Self {
            memory: MemoryAnswerCache::seeded(answers),
            writer,
        }
    }
}

impl AnswerCache for SessionAnswerCache {
    fn get(&self, key: &CacheKey) -> Option<Value> {
        self.memory.get(key)
    }

    fn put(&self, key: CacheKey, values: Value) {
        if key.scope != InputScope::Run {
            if let Some(w) = &self.writer {
                // Best effort: an unlogged answer is still cached for now.
                let _ = w.append(&Record::InputAnswered {
                    key: key.clone(),
                    values: values.clone(),
                });
            }
        }
        self.memory.put(key, values);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[tokio::test]
    async fn early_answers_and_dropped_waits() {
        let asker = InteractiveAsker::new();
        let req = HumanInputRequest::confirmation("q1", "ok?");
        assert!(!asker.resolve("q1", UserAnswer::answered(json!(true))));
        assert_eq!(asker.ask(&req).await, UserAnswer::answered(json!(true)));

        let waiting = {
            let asker = Arc::clone(&asker);
            let req = req.clone();
            tokio::spawn(async move { asker.ask(&req).await })
        };
        while asker.pending().is_empty() {
            tokio::task::yield_now().await;
        }
        assert!(asker.resolve("q1", UserAnswer::Unavailable));
        assert_eq!(waiting.await.unwrap(), UserAnswer::Unavailable);

        // A wait dropped before its answer leaves nothing pending.
        {
            let fut = asker.ask(&req);
            let _ = tokio::time::timeout(std::time::Duration::from_millis(1), fut).await;
        }
        assert!(asker.pending().is_empty());
    }
}
