//! Shadow mode: migrate from one exporter mapping to another without
//! double-writing.

use serde::{Deserialize, Serialize};
use serde_json::Value;

use super::{Delivery, ExportBatch, Exporter};

/// Which side of a migration actually sends.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum ShadowMode {
    /// Only the primary sends; nothing is compared.
    Primary,
    /// The primary sends; the candidate's payload is built locally and
    /// compared, never sent.
    Dual,
    /// Only the candidate sends: the migration is done.
    Candidate,
}

/// One difference between the two payloads.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct DiffEntry {
    /// A JSON pointer to the difference (`""` for the root).
    pub path: String,
    /// The primary's value there, if it has one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub primary: Option<Value>,
    /// The candidate's value there, if it has one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub candidate: Option<Value>,
}

/// What a dual-mode comparison found.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ShadowOutcome {
    /// The payloads are equal.
    Matched,
    /// They differ; at most [`MAX_DIFF`] entries are listed.
    Mismatch {
        /// Where they differ.
        diff: Vec<DiffEntry>,
    },
    /// One side could not build its payload.
    RenderFailed {
        /// Which side: `primary` or `candidate`.
        side: String,
        /// The error.
        message: String,
    },
}

/// The most differences a [`ShadowOutcome::Mismatch`] lists.
pub const MAX_DIFF: usize = 50;

/// Sends through `primary` and, in [`ShadowMode::Dual`], compares what
/// `candidate` would have sent.
///
/// The candidate's `export` is never called in dual mode, so a migration
/// cannot double-write. Each comparison is kept in [`outcomes`](Shadow::outcomes).
///
/// # Examples
///
/// ```
/// use cosmos_llm_observe::export::{Exporter, MemoryExporter, Shadow, ShadowOutcome};
/// use cosmos_llm_observe::{Feedback, Redactor};
///
/// let old = MemoryExporter::new().named("old");
/// let new = MemoryExporter::new().named("new");
/// let mut shadow = Shadow::new(old.clone(), new.clone());
/// shadow.export(&Feedback::thumbs("r", true, None).to_batch(&Redactor::builtin()));
///
/// assert_eq!(shadow.outcomes(), &[ShadowOutcome::Matched]);
/// assert_eq!(old.events().len(), 1);
/// assert_eq!(new.export_calls(), 0);
/// ```
#[derive(Debug)]
pub struct Shadow<P, C> {
    primary: P,
    candidate: C,
    mode: ShadowMode,
    outcomes: Vec<ShadowOutcome>,
}

impl<P: Exporter, C: Exporter> Shadow<P, C> {
    /// A dual-mode shadow.
    pub fn new(primary: P, candidate: C) -> Self {
        Self {
            primary,
            candidate,
            mode: ShadowMode::Dual,
            outcomes: Vec::new(),
        }
    }

    /// Sets the mode.
    #[must_use]
    pub fn with_mode(mut self, mode: ShadowMode) -> Self {
        self.mode = mode;
        self
    }

    /// The comparisons so far, one per dual-mode export.
    pub fn outcomes(&self) -> &[ShadowOutcome] {
        &self.outcomes
    }

    /// Compares the two payloads for `batch` without sending anything.
    pub fn compare(&self, batch: &ExportBatch) -> ShadowOutcome {
        let primary = match self.primary.render(batch) {
            Ok(v) => v,
            Err(message) => {
                return ShadowOutcome::RenderFailed {
                    side: "primary".into(),
                    message,
                }
            }
        };
        let candidate = match self.candidate.render(batch) {
            Ok(v) => v,
            Err(message) => {
                return ShadowOutcome::RenderFailed {
                    side: "candidate".into(),
                    message,
                }
            }
        };
        let mut diff = Vec::new();
        json_diff("", Some(&primary), Some(&candidate), &mut diff);
        if diff.is_empty() {
            ShadowOutcome::Matched
        } else {
            ShadowOutcome::Mismatch { diff }
        }
    }
}

impl<P: Exporter, C: Exporter> Exporter for Shadow<P, C> {
    fn name(&self) -> &str {
        match self.mode {
            ShadowMode::Candidate => self.candidate.name(),
            _ => self.primary.name(),
        }
    }

    fn render(&self, batch: &ExportBatch) -> Result<Value, String> {
        match self.mode {
            ShadowMode::Candidate => self.candidate.render(batch),
            _ => self.primary.render(batch),
        }
    }

    fn export(&mut self, batch: &ExportBatch) -> Vec<Delivery> {
        match self.mode {
            ShadowMode::Primary => self.primary.export(batch),
            ShadowMode::Candidate => self.candidate.export(batch),
            ShadowMode::Dual => {
                let outcome = self.compare(batch);
                self.outcomes.push(outcome);
                self.primary.export(batch)
            }
        }
    }
}

fn escape(key: &str) -> String {
    key.replace('~', "~0").replace('/', "~1")
}

/// Appends the differences between `a` and `b` under `path`.
fn json_diff(path: &str, a: Option<&Value>, b: Option<&Value>, out: &mut Vec<DiffEntry>) {
    if out.len() >= MAX_DIFF {
        return;
    }
    match (a, b) {
        (Some(Value::Object(x)), Some(Value::Object(y))) => {
            let mut keys: Vec<&String> = x.keys().chain(y.keys()).collect();
            keys.sort();
            keys.dedup();
            for k in keys {
                json_diff(&format!("{path}/{}", escape(k)), x.get(k), y.get(k), out);
            }
        }
        (Some(Value::Array(x)), Some(Value::Array(y))) => {
            for i in 0..x.len().max(y.len()) {
                json_diff(&format!("{path}/{i}"), x.get(i), y.get(i), out);
            }
        }
        (a, b) if a == b => {}
        (a, b) => out.push(DiffEntry {
            path: path.to_owned(),
            primary: a.cloned(),
            candidate: b.cloned(),
        }),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn diff_names_each_changed_leaf() {
        let mut out = Vec::new();
        json_diff(
            "",
            Some(&json!({"a": [1, 2], "b/c": "x", "d": 1})),
            Some(&json!({"a": [1, 3], "b/c": "x", "e": 1})),
            &mut out,
        );
        let paths: Vec<&str> = out.iter().map(|d| d.path.as_str()).collect();
        assert_eq!(paths, ["/a/1", "/d", "/e"]);
        assert_eq!(out[1].candidate, None);
    }
}
