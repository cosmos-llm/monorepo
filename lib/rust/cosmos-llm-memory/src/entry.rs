//! The memory entry IR, its kinds and sources, and id minting.

use std::collections::BTreeMap;
use std::time::SystemTime;

use serde::{Deserialize, Serialize};

use crate::frontmatter;

/// What a remembered fact is about.
///
/// The declaration order is the default render order: the profile first,
/// rules last.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum MemoryKind {
    /// Structured `- Label: value` facts about the user, merged by label.
    Profile,
    /// Who the user is: role, expertise, long-term goals.
    User,
    /// Corrections and preferences about how to work.
    Feedback,
    /// Ongoing initiatives, deadlines, the reasons behind decisions.
    Project,
    /// Pointers to external systems: boards, channels, dashboards.
    Reference,
    /// A checkable rule, rendered last as a rubric.
    Rule,
}

impl MemoryKind {
    /// Every kind, in the default render order.
    pub const ALL: [MemoryKind; 6] = [
        MemoryKind::Profile,
        MemoryKind::User,
        MemoryKind::Feedback,
        MemoryKind::Project,
        MemoryKind::Reference,
        MemoryKind::Rule,
    ];

    /// The serialized name, as written in front matter.
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Profile => "profile",
            Self::User => "user",
            Self::Feedback => "feedback",
            Self::Project => "project",
            Self::Reference => "reference",
            Self::Rule => "rule",
        }
    }

    /// The kind named `name`, or `None` for an unknown name.
    ///
    /// ```
    /// use cosmos_llm_memory::MemoryKind;
    ///
    /// assert_eq!(MemoryKind::parse("feedback"), Some(MemoryKind::Feedback));
    /// assert_eq!(MemoryKind::parse("mood"), None);
    /// ```
    pub fn parse(name: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|k| k.as_str() == name)
    }
}

/// Who wrote an entry.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum MemorySource {
    /// A pattern match over chat text.
    Heuristic,
    /// A model, through an extractor.
    Llm,
    /// The user, by hand.
    Manual,
    /// A connector exploring an external tool.
    Connector,
    /// A brand or design-system import.
    Brand,
    /// An annotation the user left on an output.
    Annotation,
}

impl MemorySource {
    /// The serialized name, as written in front matter.
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Heuristic => "heuristic",
            Self::Llm => "llm",
            Self::Manual => "manual",
            Self::Connector => "connector",
            Self::Brand => "brand",
            Self::Annotation => "annotation",
        }
    }

    /// The source named `name`, or `None` for an unknown name.
    pub fn parse(name: &str) -> Option<Self> {
        [
            Self::Heuristic,
            Self::Llm,
            Self::Manual,
            Self::Connector,
            Self::Brand,
            Self::Annotation,
        ]
        .into_iter()
        .find(|s| s.as_str() == name)
    }
}

/// The longest id [`valid_id`] accepts.
pub const MAX_ID_LEN: usize = 96;

/// How many characters of the slugged name [`mint_id`] keeps.
pub const MAX_SLUG_LEN: usize = 48;

/// The name of the index file, which is never an entry.
pub const INDEX_FILE: &str = "MEMORY.md";

/// One remembered fact.
///
/// On disk it is `<id>.md`: front matter (`name`, `description`, `type`,
/// `source`, `updated_at`) and the body. Front-matter keys this crate does not
/// know are kept in [`MemoryEntry::extra`] under dotted names
/// (`metadata.originSessionId`) and written back, so a folder written by
/// Claude Code keeps its metadata.
///
/// ```
/// use cosmos_llm_memory::{MemoryEntry, MemoryKind};
///
/// let e = MemoryEntry::new(MemoryKind::Feedback, "Tabs, not spaces", "Indent with tabs.");
/// assert_eq!(e.id, "feedback_tabs_not_spaces");
/// ```
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct MemoryEntry {
    /// The file stem: `[A-Za-z0-9_-]`, at most [`MAX_ID_LEN`] characters.
    pub id: String,
    /// A short title.
    pub name: String,
    /// One line, shown next to the name in the index and the prompt.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub description: String,
    /// What the fact is about.
    pub kind: MemoryKind,
    /// Who wrote it, when known.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source: Option<MemorySource>,
    /// The fact itself, as markdown.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub body: String,
    /// When it last changed, as RFC 3339 text, when known.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub updated_at: Option<String>,
    /// Front-matter keys this crate does not interpret, kept verbatim.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub extra: BTreeMap<String, String>,
}

impl MemoryEntry {
    /// An entry with an id minted from `kind` and `name` (see [`mint_id`]).
    pub fn new(kind: MemoryKind, name: impl Into<String>, body: impl Into<String>) -> Self {
        let name = name.into();
        Self {
            id: mint_id(kind, &name),
            name,
            description: String::new(),
            kind,
            source: None,
            body: body.into(),
            updated_at: None,
            extra: BTreeMap::new(),
        }
    }

    /// Sets the id.
    #[must_use]
    pub fn with_id(mut self, id: impl Into<String>) -> Self {
        self.id = id.into();
        self
    }

    /// Sets the description.
    #[must_use]
    pub fn with_description(mut self, description: impl Into<String>) -> Self {
        self.description = description.into();
        self
    }

    /// Sets the source.
    #[must_use]
    pub fn with_source(mut self, source: MemorySource) -> Self {
        self.source = Some(source);
        self
    }

    /// Sets `updated_at` to `at`, in RFC 3339 with milliseconds.
    #[must_use]
    pub fn touched(mut self, at: SystemTime) -> Self {
        self.updated_at = Some(humantime::format_rfc3339_millis(at).to_string());
        self
    }

    /// The file name this entry is stored under.
    pub fn file_name(&self) -> String {
        format!("{}.md", self.id)
    }

    /// Parses `<id>.md` text.
    ///
    /// The kind comes from `type`, or from `metadata.type` (Claude Code's
    /// layout), and defaults to [`MemoryKind::User`] when neither is set.
    /// `updated_at` falls back to `metadata.modified`, and `name` to the id.
    ///
    /// # Errors
    ///
    /// Returns a message for an unknown `type` or `source`; readers skip
    /// such an entry with a warning rather than guess.
    pub fn from_markdown(id: &str, text: &str) -> Result<Self, String> {
        let (mut fields, body) = frontmatter::parse(text);
        let ty = fields
            .remove("type")
            .or_else(|| fields.remove("metadata.type"));
        let kind = match ty.as_deref() {
            None | Some("") => MemoryKind::User,
            Some(t) => MemoryKind::parse(t).ok_or_else(|| format!("unknown type '{t}'"))?,
        };
        let source = match fields.remove("source").as_deref() {
            None | Some("") => None,
            Some(s) => Some(MemorySource::parse(s).ok_or_else(|| format!("unknown source '{s}'"))?),
        };
        let updated_at = fields
            .remove("updated_at")
            .or_else(|| fields.remove("metadata.modified"))
            .filter(|s| !s.is_empty());
        let name = fields
            .remove("name")
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| id.to_owned());
        let description = fields.remove("description").unwrap_or_default();
        Ok(Self {
            id: id.to_owned(),
            name,
            description,
            kind,
            source,
            body,
            updated_at,
            extra: fields,
        })
    }

    /// Renders the entry as `<id>.md` text.
    ///
    /// When [`MemoryEntry::extra`] holds `metadata.*` keys (a Claude Code
    /// entry), `type` and `updated_at` are written as `metadata.type` and
    /// `metadata.modified`, where Claude Code looks for them.
    pub fn to_markdown(&self) -> String {
        let nested = self.extra.keys().any(|k| k.starts_with("metadata."));
        let mut fields: Vec<(String, String)> = vec![
            ("name".into(), self.name.clone()),
            ("description".into(), self.description.replace('\n', " ")),
        ];
        let mut extra = self.extra.clone();
        if nested {
            extra.insert("metadata.type".into(), self.kind.as_str().into());
            if let Some(at) = &self.updated_at {
                extra.insert("metadata.modified".into(), at.clone());
            }
        } else {
            fields.push(("type".into(), self.kind.as_str().into()));
        }
        if let Some(s) = self.source {
            fields.push(("source".into(), s.as_str().into()));
        }
        if !nested {
            if let Some(at) = &self.updated_at {
                fields.push(("updated_at".into(), at.clone()));
            }
        }
        fields.extend(extra);
        frontmatter::render(&fields, &self.body)
    }
}

/// Whether `id` is usable as an entry id: 1 to [`MAX_ID_LEN`] characters
/// from `[A-Za-z0-9_-]`, and not the index's stem.
///
/// Ids end up in file paths, so this is what keeps an id from naming a file
/// outside the memory folder. Hyphens are allowed because Claude Code's
/// memory files use them; [`mint_id`] never produces one.
///
/// ```
/// use cosmos_llm_memory::valid_id;
///
/// assert!(valid_id("user_role"));
/// assert!(valid_id("prefer-irs-and-trongoscript"));
/// assert!(!valid_id("../etc/passwd"));
/// assert!(!valid_id("MEMORY"));
/// ```
pub fn valid_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= MAX_ID_LEN
        && id != "MEMORY"
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

/// The id for a new entry: `<kind>_<slug>`.
///
/// The slug is the lowercased name with every run of characters outside
/// `[a-z0-9]` replaced by `_`, trimmed of `_`, and cut to [`MAX_SLUG_LEN`]
/// characters. A name with nothing left (all CJK, say) gets `n` and the
/// base-36 FNV-1a hash of its UTF-16 code units instead, so two such names do
/// not collide on one fallback id. This matches open-design's
/// `deriveMemoryId`, so both mint the same ids.
///
/// ```
/// use cosmos_llm_memory::{mint_id, MemoryKind};
///
/// assert_eq!(mint_id(MemoryKind::User, "  Senior Rust dev! "), "user_senior_rust_dev");
/// let a = mint_id(MemoryKind::User, "设计师");
/// assert!(a.starts_with("user_n"));
/// assert_eq!(a, mint_id(MemoryKind::User, "设计师"));
/// assert_ne!(a, mint_id(MemoryKind::User, "工程师"));
/// ```
pub fn mint_id(kind: MemoryKind, name: &str) -> String {
    let lower = name.to_lowercase();
    let mut slug = String::new();
    let mut gap = false;
    for c in lower.chars() {
        if c.is_ascii_lowercase() || c.is_ascii_digit() {
            if gap && !slug.is_empty() {
                slug.push('_');
            }
            gap = false;
            slug.push(c);
        } else {
            gap = true;
        }
    }
    let slug: String = slug.chars().take(MAX_SLUG_LEN).collect();
    if !slug.is_empty() {
        return format!("{}_{slug}", kind.as_str());
    }
    format!("{}_n{}", kind.as_str(), base36(fnv1a_utf16(name)))
}

fn fnv1a_utf16(s: &str) -> u32 {
    let mut h: u32 = 0x811c_9dc5;
    for unit in s.encode_utf16() {
        h ^= u32::from(unit);
        h = h.wrapping_mul(0x0100_0193);
    }
    h
}

fn base36(mut n: u32) -> String {
    const DIGITS: &[u8; 36] = b"0123456789abcdefghijklmnopqrstuvwxyz";
    if n == 0 {
        return "0".into();
    }
    let mut out = Vec::new();
    while n > 0 {
        out.push(DIGITS[(n % 36) as usize]);
        n /= 36;
    }
    out.reverse();
    String::from_utf8(out).unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn slug_trims_collapses_and_cuts() {
        assert_eq!(mint_id(MemoryKind::Project, "--a  b--"), "project_a_b");
        let long = "x".repeat(100);
        assert_eq!(mint_id(MemoryKind::User, &long).len(), "user_".len() + 48);
        // Letters outside ASCII are gaps, like the JS regex.
        assert_eq!(
            mint_id(MemoryKind::User, "Café au lait"),
            "user_caf_au_lait"
        );
    }

    #[test]
    fn hash_matches_open_design() {
        // FNV-1a over UTF-16 code units, as JS `charCodeAt` sees them.
        // "设计师" = 0x8BBE 0x8BA1 0x5E08.
        let mut h: u32 = 0x811c_9dc5;
        for u in [0x8BBEu32, 0x8BA1, 0x5E08] {
            h = (h ^ u).wrapping_mul(0x0100_0193);
        }
        assert_eq!(fnv1a_utf16("设计师"), h);
        assert_eq!(base36(35), "z");
        assert_eq!(base36(36), "10");
        // An emoji is two code units, not one char.
        assert_ne!(fnv1a_utf16("😀"), {
            let mut h: u32 = 0x811c_9dc5;
            h = (h ^ 0x1F600).wrapping_mul(0x0100_0193);
            h
        });
    }
}
