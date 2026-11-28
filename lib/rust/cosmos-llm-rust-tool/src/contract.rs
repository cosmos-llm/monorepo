//! Output contracts: a file a run must produce, and whether it did.
//!
//! [`OutputContract::check`] reads the declared file through a [`ToolFs`]
//! and compares it with [`RunWrites`], what the run wrote. The result is a
//! [`DeliverableCheck`]. A path that is absolute or climbs out with `..` is
//! rejected before anything is read.
//!
//! The agent loop checks a contract set with
//! `AgentLoop::with_output_contract`; a host with a file tracker
//! (`cosmos-llm-coding-tools`) can build [`RunWrites`] from the tracker and
//! check it itself. Neither half needs the `agent` feature, except
//! [`RunWrites::from_events`].

use std::path::{Component, Path};

#[cfg(feature = "agent")]
use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};
use serde_json::Value;

#[cfg(feature = "agent")]
use crate::events::AgentEvent;
use crate::fs::ToolFs;
#[cfg(feature = "agent")]
use crate::run_retry::CallTraits;
#[cfg(feature = "agent")]
use crate::spec::ToolSpec;

/// A file the run must produce.
///
/// `path` is relative to the workspace root; an absolute path or one with
/// `..` is rejected as [`DeliverableStatus::InvalidPath`].
///
/// # Examples
///
/// ```
/// use std::path::Path;
/// use cosmos_llm_tool::contract::{DeliverableStatus, OutputContract, RunWrites};
/// use cosmos_llm_tool::fs::{ToolFs, VfsFs};
///
/// let fs = VfsFs::empty();
/// fs.write(Path::new("report.md"), b"# Q3").unwrap();
/// let contract = OutputContract::new("report.md").written_this_run();
///
/// let untouched = contract.check(true, &fs, &RunWrites::default());
/// assert_eq!(untouched.status, DeliverableStatus::EntryNotTouched);
///
/// let writes = RunWrites::new(["report.md"]);
/// assert!(contract.check(true, &fs, &writes).is_valid());
/// ```
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct OutputContract {
    /// The file, relative to the workspace root.
    pub path: String,
    /// The media type it must be (`text/markdown`, `application/json`, ...).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub media_type: Option<String>,
    /// A file left over from before the run does not count.
    #[serde(default)]
    pub must_be_written_this_run: bool,
}

/// The result of [`OutputContract::check`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum DeliverableStatus {
    /// The file is there, was written as required, and has the right type.
    Valid,
    /// The run itself did not succeed, so its output is not checked.
    NotSucceeded,
    /// The run wrote no files at all, and the entry does not exist.
    NoArtifact,
    /// The run wrote files, but not the entry, which does not exist.
    EntryMissing,
    /// The entry exists but the run never wrote it.
    EntryNotTouched,
    /// The entry exists but cannot be read (or is a directory).
    EntryUnreadable,
    /// The entry is not the declared media type.
    TypeMismatch,
    /// The declared path is absolute, empty, or climbs out with `..`.
    InvalidPath,
}

/// What [`OutputContract::check`] found.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct DeliverableCheck {
    /// The verdict.
    pub status: DeliverableStatus,
    /// The declared path.
    pub path: String,
    /// Why, when it is not valid.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
}

impl DeliverableCheck {
    /// A check result.
    pub fn new(status: DeliverableStatus, path: impl Into<String>) -> Self {
        Self {
            status,
            path: path.into(),
            detail: None,
        }
    }

    #[must_use]
    fn because(mut self, detail: impl Into<String>) -> Self {
        self.detail = Some(detail.into());
        self
    }

    /// Whether the contract was met.
    pub fn is_valid(&self) -> bool {
        self.status == DeliverableStatus::Valid
    }

    /// Whether the run's output failed the contract: anything but `valid`
    /// and `not_succeeded` (which is the run's failure, not the contract's).
    pub fn failed(&self) -> bool {
        !matches!(
            self.status,
            DeliverableStatus::Valid | DeliverableStatus::NotSucceeded
        )
    }

    /// The `snake_case` name of the status.
    pub fn status_name(&self) -> String {
        serde_json::to_value(self.status)
            .ok()
            .and_then(|v| v.as_str().map(str::to_owned))
            .unwrap_or_default()
    }
}

impl OutputContract {
    /// A contract for `path` with no type and no this-run requirement.
    pub fn new(path: impl Into<String>) -> Self {
        Self {
            path: path.into(),
            media_type: None,
            must_be_written_this_run: false,
        }
    }

    /// Requires `media_type`.
    #[must_use]
    pub fn media_type(mut self, media_type: impl Into<String>) -> Self {
        self.media_type = Some(media_type.into());
        self
    }

    /// Requires the file to be written during this run.
    #[must_use]
    pub fn written_this_run(mut self) -> Self {
        self.must_be_written_this_run = true;
        self
    }

    /// Checks the contract. `succeeded` is whether the run itself finished;
    /// `writes` is what it wrote. Reads the file from `fs`, nothing else.
    pub fn check(&self, succeeded: bool, fs: &dyn ToolFs, writes: &RunWrites) -> DeliverableCheck {
        use DeliverableStatus as S;
        let result = |status| DeliverableCheck::new(status, self.path.clone());

        let declared = Path::new(&self.path);
        let climbs = declared
            .components()
            .any(|c| matches!(c, Component::ParentDir));
        if self.path.trim().is_empty() || declared.is_absolute() || climbs {
            return result(S::InvalidPath)
                .because("the path must be relative and stay inside the workspace");
        }
        if !succeeded {
            return result(S::NotSucceeded);
        }

        let target = fs.normalize(declared);
        let written = writes
            .paths
            .iter()
            .any(|p| fs.normalize(Path::new(p)) == target);
        let meta = match fs.metadata(&target) {
            Ok(meta) => meta,
            Err(_) if writes.paths.is_empty() => {
                return result(S::NoArtifact).because("the run wrote no files");
            }
            Err(_) => {
                return result(S::EntryMissing).because(format!(
                    "the run wrote {} other file(s), not this one",
                    writes.paths.len()
                ));
            }
        };
        if self.must_be_written_this_run && !written {
            return result(S::EntryNotTouched)
                .because("the file exists, but this run did not write it");
        }
        if meta.is_dir {
            return result(S::EntryUnreadable).because("the path is a directory");
        }
        let bytes = match fs.read(&target) {
            Ok(bytes) => bytes,
            Err(e) => return result(S::EntryUnreadable).because(e.to_string()),
        };
        if let Some(expected) = &self.media_type {
            if let Err(why) = matches_media_type(&self.path, expected, &bytes) {
                return result(S::TypeMismatch).because(why);
            }
        }
        result(S::Valid)
    }
}

/// Media types guessed from a file extension.
fn media_type_of(path: &str) -> Option<&'static str> {
    let ext = Path::new(path).extension()?.to_str()?.to_ascii_lowercase();
    Some(match ext.as_str() {
        "md" | "markdown" => "text/markdown",
        "txt" => "text/plain",
        "html" | "htm" => "text/html",
        "css" => "text/css",
        "csv" => "text/csv",
        "json" => "application/json",
        "yaml" | "yml" => "application/yaml",
        "toml" => "application/toml",
        "xml" => "application/xml",
        "svg" => "image/svg+xml",
        "png" => "image/png",
        "jpg" | "jpeg" => "image/jpeg",
        "gif" => "image/gif",
        "pdf" => "application/pdf",
        "js" => "text/javascript",
        _ => return None,
    })
}

/// Whether `bytes` at `path` can be `expected`: the extension must not say
/// otherwise, text must be UTF-8, and JSON must parse.
fn matches_media_type(path: &str, expected: &str, bytes: &[u8]) -> Result<(), String> {
    let expected = expected
        .split(';')
        .next()
        .unwrap_or_default()
        .trim()
        .to_ascii_lowercase();
    if let Some(guessed) = media_type_of(path) {
        if guessed != expected {
            return Err(format!("the extension says {guessed}, not {expected}"));
        }
    }
    let textual = expected.starts_with("text/")
        || expected.ends_with("+json")
        || expected.ends_with("+xml")
        || matches!(
            expected.as_str(),
            "application/json" | "application/yaml" | "application/toml" | "application/xml"
        );
    if textual && std::str::from_utf8(bytes).is_err() {
        return Err("the file is not UTF-8 text".into());
    }
    if (expected == "application/json" || expected.ends_with("+json"))
        && serde_json::from_slice::<Value>(bytes).is_err()
    {
        return Err("the file is not valid JSON".into());
    }
    Ok(())
}

/// The files a run wrote, as the tools named them.
///
/// From the run's events with [`RunWrites::from_events`], from a file
/// tracker (`cosmos-llm-coding-tools`), or built by hand. Paths are compared
/// after [`ToolFs::normalize`], so relative and absolute spellings match.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct RunWrites {
    /// The written paths, in the order first written.
    #[serde(default)]
    pub paths: Vec<String>,
}

impl RunWrites {
    /// Writes to `paths`.
    pub fn new<I, S>(paths: I) -> Self
    where
        I: IntoIterator<Item = S>,
        S: Into<String>,
    {
        let mut w = Self::default();
        for p in paths {
            w.add(p);
        }
        w
    }

    /// Adds a path, once.
    pub fn add(&mut self, path: impl Into<String>) {
        let path = path.into();
        if !self.paths.contains(&path) {
            self.paths.push(path);
        }
    }
}

#[cfg(feature = "agent")]
impl RunWrites {
    /// The paths successful writes named in `events`: a call whose tool
    /// writes (per `specs`, as in [`SideEffects`](crate::SideEffects)) and
    /// whose input has a `file_path` or `path`, or any call with a
    /// `ToolCallTarget`, provided it finished without error.
    pub fn from_events(events: &[AgentEvent], specs: &[ToolSpec]) -> Self {
        let by_name: BTreeMap<&str, CallTraits> = specs
            .iter()
            .map(|s| (s.name.as_str(), CallTraits::from_spec(s)))
            .collect();
        Self::from_events_with(events, |name, _| {
            by_name.get(name).copied().unwrap_or_default()
        })
    }

    /// As [`from_events`](Self::from_events), with each call's traits
    /// computed from its tool name and arguments.
    pub fn from_events_with(
        events: &[AgentEvent],
        traits: impl Fn(&str, &Value) -> CallTraits,
    ) -> Self {
        let mut pending: BTreeMap<&str, String> = BTreeMap::new();
        let mut writes = Self::default();
        for event in events {
            match event {
                AgentEvent::ToolCallTarget { call_id, path } => {
                    pending.insert(call_id.as_str(), path.clone());
                }
                AgentEvent::ToolCallReady {
                    call_id,
                    name,
                    input,
                    ..
                } => {
                    if let Some(path) = target_path(input) {
                        if traits(name, input).writes() {
                            pending.insert(call_id.as_str(), path.to_owned());
                        }
                    }
                }
                AgentEvent::ToolFinished { call_id, result } => {
                    if let Some(path) = pending.remove(call_id.as_str()) {
                        if !result.failed() {
                            writes.add(path);
                        }
                    }
                }
                _ => {}
            }
        }
        writes
    }
}

/// The path a file tool's arguments name: `file_path`, then `path`.
pub fn target_path(input: &Value) -> Option<&str> {
    input
        .get("file_path")
        .or_else(|| input.get("path"))
        .and_then(Value::as_str)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::fs::VfsFs;

    fn fs_with(path: &str, body: &[u8]) -> VfsFs {
        let fs = VfsFs::empty();
        fs.write(Path::new(path), body).unwrap();
        fs
    }

    #[test]
    fn a_file_from_before_the_run_is_not_touched() {
        let fs = fs_with("out/report.md", b"old");
        let c = OutputContract::new("out/report.md").written_this_run();
        assert_eq!(
            c.check(true, &fs, &RunWrites::default()).status,
            DeliverableStatus::EntryNotTouched
        );
        let w = RunWrites::new(["/out/report.md"]);
        assert!(c.check(true, &fs, &w).is_valid());
        // Without the requirement, a leftover file is fine.
        assert!(OutputContract::new("out/report.md")
            .check(true, &fs, &RunWrites::default())
            .is_valid());
    }

    #[test]
    fn missing_entries_say_whether_anything_was_written() {
        let fs = VfsFs::empty();
        let c = OutputContract::new("report.md");
        assert_eq!(
            c.check(true, &fs, &RunWrites::default()).status,
            DeliverableStatus::NoArtifact
        );
        assert_eq!(
            c.check(true, &fs, &RunWrites::new(["notes.md"])).status,
            DeliverableStatus::EntryMissing
        );
        assert_eq!(
            c.check(false, &fs, &RunWrites::default()).status,
            DeliverableStatus::NotSucceeded
        );
    }

    #[test]
    fn escaping_paths_are_rejected() {
        let fs = VfsFs::empty();
        for p in ["../secrets", "/etc/passwd", "a/../../b", ""] {
            assert_eq!(
                OutputContract::new(p)
                    .check(true, &fs, &RunWrites::default())
                    .status,
                DeliverableStatus::InvalidPath,
                "{p}"
            );
        }
    }

    #[test]
    fn the_media_type_is_checked() {
        let fs = fs_with("data.json", b"{not json");
        let c = OutputContract::new("data.json").media_type("application/json");
        assert_eq!(
            c.check(true, &fs, &RunWrites::default()).status,
            DeliverableStatus::TypeMismatch
        );
        let fs = fs_with("data.json", br#"{"ok": true}"#);
        assert!(c.check(true, &fs, &RunWrites::default()).is_valid());
        let c = OutputContract::new("data.json").media_type("text/markdown");
        assert_eq!(
            c.check(true, &fs, &RunWrites::default()).status,
            DeliverableStatus::TypeMismatch
        );
    }

    #[test]
    fn a_directory_is_unreadable() {
        let fs = fs_with("out/a.txt", b"x");
        assert_eq!(
            OutputContract::new("out")
                .check(true, &fs, &RunWrites::default())
                .status,
            DeliverableStatus::EntryUnreadable
        );
    }

    #[cfg(feature = "agent")]
    #[test]
    fn writes_come_from_successful_writing_calls() {
        use crate::ToolOutcome;
        use serde_json::json;

        let ready = |id: &str, name: &str, path: &str| AgentEvent::ToolCallReady {
            call_id: id.into(),
            name: name.into(),
            input: json!({ "file_path": path }),
            origin: Default::default(),
        };
        let done = |id: &str, ok: bool| AgentEvent::ToolFinished {
            call_id: id.into(),
            result: if ok {
                ToolOutcome::text("ok")
            } else {
                ToolOutcome::error("no")
            },
        };
        let events = vec![
            ready("1", "write", "a.md"),
            done("1", true),
            ready("2", "read", "b.md"),
            done("2", true),
            ready("3", "write", "c.md"),
            done("3", false),
            AgentEvent::ToolCallTarget {
                call_id: "4".into(),
                path: "d.md".into(),
            },
            done("4", true),
        ];
        let w = RunWrites::from_events_with(&events, |name, _| {
            let mut t = CallTraits::default();
            if name == "write" {
                t.destructive = true;
            }
            t
        });
        assert_eq!(w.paths, vec!["a.md", "d.md"]);
    }
}
