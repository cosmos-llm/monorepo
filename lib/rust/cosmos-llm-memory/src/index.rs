//! `MEMORY.md`: the index whose link lines switch entries on.
//!
//! A line `- [Name](id.md) — description` makes `id` active. Delete the
//! line and the fact stops being rendered, but its file stays, so pasting the
//! line back turns it on again. Everything else in the file (headings, prose,
//! blank lines) is the user's and is kept as written.

use std::sync::OnceLock;

use regex::Regex;
use serde::{Deserialize, Serialize};

use crate::entry::{valid_id, INDEX_FILE};

/// The text a new index starts with.
pub const DEFAULT_INDEX: &str = "# Memory\n\n\
Each line below links a fact file in this folder. Delete a line to stop the\n\
fact being used; the file stays, so pasting the line back turns it on again.\n\n";

/// The active entries, in index order.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct MemoryIndex {
    /// Ids linked from the index, first occurrence first, without repeats.
    pub active: Vec<String>,
}

impl MemoryIndex {
    /// An index with these ids active.
    pub fn new<I, S>(active: I) -> Self
    where
        I: IntoIterator<Item = S>,
        S: Into<String>,
    {
        let mut index = Self::default();
        for id in active {
            let id = id.into();
            if !index.active.contains(&id) {
                index.active.push(id);
            }
        }
        index
    }

    /// Whether `id` is active.
    pub fn is_active(&self, id: &str) -> bool {
        self.active.iter().any(|a| a == id)
    }

    /// Parses index text. Lines that are not links to a valid `<id>.md` in
    /// the same folder are ignored.
    ///
    /// ```
    /// use cosmos_llm_memory::MemoryIndex;
    ///
    /// let text = "# Memory\n\n- [Tabs](feedback_tabs.md) — indent with tabs\n* [Role](./user_role.md)\nsee [docs](https://x.y/a.md)\n";
    /// assert_eq!(MemoryIndex::parse(text).active, ["feedback_tabs", "user_role"]);
    /// ```
    pub fn parse(text: &str) -> Self {
        Self::new(text.lines().filter_map(link_id))
    }
}

fn link_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(r"^\s*[-*+]\s+\[[^\]]*\]\(<?([^)\s>]+)>?\)").expect("index link pattern")
    })
}

/// The id a line links to, if it is an index link.
fn link_id(line: &str) -> Option<String> {
    let target = link_re().captures(line)?.get(1)?.as_str();
    let target = target.strip_prefix("./").unwrap_or(target);
    if target == INDEX_FILE {
        return None;
    }
    let id = target.strip_suffix(".md")?;
    valid_id(id).then(|| id.to_owned())
}

/// The link line for an entry.
pub(crate) fn line_for(id: &str, name: &str, description: &str) -> String {
    let name = name.replace(['\n', '\r'], " ").replace(']', ")");
    let desc = description.replace(['\n', '\r'], " ");
    let desc = desc.trim();
    if desc.is_empty() {
        format!("- [{}]({id}.md)", name.trim())
    } else {
        format!("- [{}]({id}.md) — {desc}", name.trim())
    }
}

/// `text` with the line for `id` replaced by `line`, or `line` appended.
pub(crate) fn upsert(text: &str, id: &str, line: &str) -> String {
    let mut lines: Vec<String> = text.lines().map(str::to_owned).collect();
    match lines.iter().position(|l| link_id(l).as_deref() == Some(id)) {
        Some(i) => {
            lines[i] = line.to_owned();
            // Later duplicates would be no-ops; drop them so the line is one.
            let mut seen = false;
            lines.retain(|l| {
                if link_id(l).as_deref() != Some(id) {
                    return true;
                }
                let keep = !seen;
                seen = true;
                keep
            });
        }
        None => lines.push(line.to_owned()),
    }
    let mut out = lines.join("\n");
    out.push('\n');
    out
}

/// `text` without any line linking `id`.
pub(crate) fn remove(text: &str, id: &str) -> String {
    let lines: Vec<&str> = text
        .lines()
        .filter(|l| link_id(l).as_deref() != Some(id))
        .collect();
    let mut out = lines.join("\n");
    if !out.is_empty() {
        out.push('\n');
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn upsert_replaces_in_place_and_keeps_prose() {
        let text = "# Memory\n\nprose\n- [Old](a.md) — old\n- [B](b.md)\n";
        let out = upsert(text, "a", &line_for("a", "New", "new"));
        assert_eq!(out, "# Memory\n\nprose\n- [New](a.md) — new\n- [B](b.md)\n");
        let out = upsert(&out, "c", &line_for("c", "C", ""));
        assert!(out.ends_with("- [B](b.md)\n- [C](c.md)\n"));
    }

    #[test]
    fn remove_drops_only_that_link() {
        let text = "# Memory\n- [A](a.md)\n- [B](b.md)\n- [A again](a.md)\n";
        assert_eq!(remove(text, "a"), "# Memory\n- [B](b.md)\n");
    }

    #[test]
    fn rejects_paths_and_the_index_itself() {
        let idx = MemoryIndex::parse("- [x](../x.md)\n- [m](MEMORY.md)\n- [s](sub/y.md)\n");
        assert!(idx.active.is_empty());
    }
}
