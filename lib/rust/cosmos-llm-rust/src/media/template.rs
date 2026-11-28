//! Prompt templates for media generation, with slots and attribution.
//!
//! A [`PromptTemplate`] is a curated prompt for one surface (image or
//! video) with a [`TemplateSource`] saying where it came from and under what
//! license. Its prompt may hold slots, written inline:
//!
//! ```text
//! A {argument name="subject" default="red fox"} in falling snow, 35mm film
//! ```
//!
//! [`PromptTemplate::render`] fills each slot from the arguments, falling
//! back to its default. A slot with neither is an error, and so is an
//! argument that names no slot, which is usually a typo.
//!
//! [`PromptTemplate::validate`] applies the checks a template library runs
//! on load: an id (matching its file name when loaded from one), a title,
//! a prompt of at least [`MIN_PROMPT_CHARS`] characters, the surface its
//! folder says, a source with a repo and a license, and well-formed slots.
//! [`load_dir`] reads `<root>/image/*.json` and `<root>/video/*.json` and
//! reports every rejected file with its reason instead of failing.
//!
//! ```
//! use std::collections::BTreeMap;
//! use cosmos_llm::media::{MediaKind, PromptTemplate, TemplateSource};
//!
//! let t = PromptTemplate::new(
//!     "snow-fox",
//!     MediaKind::Image,
//!     "Snow fox",
//!     r#"A {argument name="subject" default="red fox"} in falling snow, 35mm film"#,
//!     TemplateSource::new("github.com/example/prompts", "CC-BY-4.0"),
//! );
//! t.validate(Some(MediaKind::Image), Some("snow-fox")).unwrap();
//! assert_eq!(t.render(&BTreeMap::new()).unwrap(), "A red fox in falling snow, 35mm film");
//! let args = BTreeMap::from([("subject".to_owned(), "hare".to_owned())]);
//! assert_eq!(t.render(&args).unwrap(), "A hare in falling snow, 35mm film");
//! ```

use std::collections::BTreeMap;
use std::fmt;
use std::fs;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use super::capability::MediaKind;

/// The shortest prompt a template may have, in characters after trimming.
pub const MIN_PROMPT_CHARS: usize = 20;

/// Where a template came from.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct TemplateSource {
    /// The repository or collection.
    pub repo: String,
    /// The license, e.g. `CC-BY-4.0`.
    pub license: String,
    /// The author, when credited.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub author: Option<String>,
    /// A link to the original.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub url: Option<String>,
}

impl TemplateSource {
    /// A source with a repo and license.
    pub fn new(repo: impl Into<String>, license: impl Into<String>) -> Self {
        Self {
            repo: repo.into(),
            license: license.into(),
            author: None,
            url: None,
        }
    }

    /// Sets the author.
    #[must_use]
    pub fn with_author(mut self, author: impl Into<String>) -> Self {
        self.author = Some(author.into());
        self
    }

    /// Sets the link.
    #[must_use]
    pub fn with_url(mut self, url: impl Into<String>) -> Self {
        self.url = Some(url.into());
        self
    }
}

fn general() -> String {
    "General".to_owned()
}

/// A curated media prompt. See the [module docs](self).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct PromptTemplate {
    /// Stable id; the file stem when loaded from a file.
    pub id: String,
    /// The surface it is for.
    pub surface: MediaKind,
    /// A display title.
    pub title: String,
    /// One line on what it makes.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub summary: String,
    /// A gallery category.
    #[serde(default = "general")]
    pub category: String,
    /// Search tags.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub tags: Vec<String>,
    /// The model it was written for, if any.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    /// The aspect ratio it was written for, if any.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub aspect: Option<String>,
    /// The prompt, with slots.
    pub prompt: String,
    /// Attribution.
    pub source: TemplateSource,
}

/// One slot in a template's prompt.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Slot {
    /// The argument name.
    pub name: String,
    /// Its default, if any.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default: Option<String>,
}

/// Why a template was rejected or could not be rendered.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum TemplateError {
    /// The id is empty.
    MissingId,
    /// The id differs from the file it was loaded from.
    IdMismatch {
        /// The template's id.
        id: String,
        /// The file stem.
        file: String,
    },
    /// The template is filed under the wrong surface.
    WrongSurface {
        /// The folder's surface.
        expected: MediaKind,
        /// The template's own.
        found: MediaKind,
    },
    /// The title is empty.
    EmptyTitle,
    /// The prompt is shorter than [`MIN_PROMPT_CHARS`].
    PromptTooShort {
        /// Its length, in characters.
        chars: usize,
        /// The minimum.
        min: usize,
    },
    /// The source has no repo or no license.
    MissingSource,
    /// A slot could not be read.
    BadSlot {
        /// Byte offset of the slot in the prompt.
        offset: usize,
        /// What is wrong.
        detail: String,
    },
    /// A slot has no argument and no default.
    MissingArgument {
        /// The slot.
        name: String,
    },
    /// An argument names no slot.
    UnknownArgument {
        /// The argument.
        name: String,
    },
    /// The file could not be read or parsed.
    Unreadable {
        /// What went wrong.
        detail: String,
    },
}

impl fmt::Display for TemplateError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::MissingId => f.write_str("template has no id"),
            Self::IdMismatch { id, file } => write!(f, "template id {id} differs from file {file}"),
            Self::WrongSurface { expected, found } => {
                write!(f, "template is for {found} but filed under {expected}")
            }
            Self::EmptyTitle => f.write_str("template has no title"),
            Self::PromptTooShort { chars, min } => {
                write!(
                    f,
                    "template prompt has {chars} characters; at least {min} needed"
                )
            }
            Self::MissingSource => f.write_str("template source needs a repo and a license"),
            Self::BadSlot { offset, detail } => write!(f, "bad slot at byte {offset}: {detail}"),
            Self::MissingArgument { name } => {
                write!(f, "slot {name} has no argument and no default")
            }
            Self::UnknownArgument { name } => write!(f, "argument {name} names no slot"),
            Self::Unreadable { detail } => write!(f, "template unreadable: {detail}"),
        }
    }
}

impl std::error::Error for TemplateError {}

const SLOT_OPEN: &str = "{argument";

/// A parsed piece of a prompt.
enum Piece<'a> {
    Text(&'a str),
    Slot(Slot),
}

/// Reads `name="value"` pairs from a slot body.
fn slot_attributes(body: &str, offset: usize) -> Result<Slot, TemplateError> {
    let bad = |detail: &str| TemplateError::BadSlot {
        offset,
        detail: detail.to_owned(),
    };
    let mut name = None;
    let mut default = None;
    let mut rest = body.trim_start();
    while !rest.is_empty() {
        let (key, after) = rest
            .split_once('=')
            .ok_or_else(|| bad("expected key=\"value\""))?;
        let key = key.trim();
        let after = after
            .trim_start()
            .strip_prefix('"')
            .ok_or_else(|| bad("expected a quoted value"))?;
        let (value, tail) = after
            .split_once('"')
            .ok_or_else(|| bad("unterminated value"))?;
        match key {
            "name" => name = Some(value.to_owned()),
            "default" => default = Some(value.to_owned()),
            other => return Err(bad(&format!("unknown attribute {other}"))),
        }
        rest = tail.trim_start();
    }
    let name = name
        .filter(|n| !n.trim().is_empty())
        .ok_or_else(|| bad("slot has no name"))?;
    Ok(Slot { name, default })
}

fn parse(prompt: &str) -> Result<Vec<Piece<'_>>, TemplateError> {
    let mut pieces = Vec::new();
    let mut rest = prompt;
    let mut consumed = 0;
    while let Some(start) = rest.find(SLOT_OPEN) {
        let after = &rest[start + SLOT_OPEN.len()..];
        // `{arguments}` or `{argumentX` is text, not a slot.
        if !after.starts_with(char::is_whitespace) && !after.starts_with('}') {
            pieces.push(Piece::Text(&rest[..start + SLOT_OPEN.len()]));
            consumed += start + SLOT_OPEN.len();
            rest = after;
            continue;
        }
        let offset = consumed + start;
        // Find the closing brace outside quotes.
        let mut in_quotes = false;
        let close = after.char_indices().find_map(|(i, c)| match c {
            '"' => {
                in_quotes = !in_quotes;
                None
            }
            '}' if !in_quotes => Some(i),
            _ => None,
        });
        let Some(close) = close else {
            return Err(TemplateError::BadSlot {
                offset,
                detail: "slot is not closed".into(),
            });
        };
        if start > 0 {
            pieces.push(Piece::Text(&rest[..start]));
        }
        pieces.push(Piece::Slot(slot_attributes(&after[..close], offset)?));
        let used = start + SLOT_OPEN.len() + close + 1;
        consumed += used;
        rest = &rest[used..];
    }
    if !rest.is_empty() {
        pieces.push(Piece::Text(rest));
    }
    Ok(pieces)
}

impl PromptTemplate {
    /// A template with the required fields.
    pub fn new(
        id: impl Into<String>,
        surface: MediaKind,
        title: impl Into<String>,
        prompt: impl Into<String>,
        source: TemplateSource,
    ) -> Self {
        Self {
            id: id.into(),
            surface,
            title: title.into(),
            summary: String::new(),
            category: general(),
            tags: Vec::new(),
            model: None,
            aspect: None,
            prompt: prompt.into(),
            source,
        }
    }

    /// The prompt's slots, in order. A name used twice appears once, with
    /// the first default given.
    ///
    /// # Errors
    ///
    /// [`TemplateError::BadSlot`] for a malformed slot.
    pub fn slots(&self) -> Result<Vec<Slot>, TemplateError> {
        let mut out: Vec<Slot> = Vec::new();
        for piece in parse(&self.prompt)? {
            if let Piece::Slot(slot) = piece {
                match out.iter_mut().find(|s| s.name == slot.name) {
                    Some(seen) => {
                        if seen.default.is_none() {
                            seen.default = slot.default;
                        }
                    }
                    None => out.push(slot),
                }
            }
        }
        Ok(out)
    }

    /// Fills the slots from `args`, falling back to defaults.
    ///
    /// # Errors
    ///
    /// [`TemplateError::BadSlot`], [`TemplateError::MissingArgument`], or
    /// [`TemplateError::UnknownArgument`].
    pub fn render(&self, args: &BTreeMap<String, String>) -> Result<String, TemplateError> {
        let slots = self.slots()?;
        if let Some(name) = args.keys().find(|k| !slots.iter().any(|s| &s.name == *k)) {
            return Err(TemplateError::UnknownArgument { name: name.clone() });
        }
        let mut out = String::with_capacity(self.prompt.len());
        for piece in parse(&self.prompt)? {
            match piece {
                Piece::Text(t) => out.push_str(t),
                Piece::Slot(slot) => {
                    let fallback = slots
                        .iter()
                        .find(|s| s.name == slot.name)
                        .and_then(|s| s.default.as_ref());
                    let value = args
                        .get(&slot.name)
                        .or(fallback)
                        .ok_or(TemplateError::MissingArgument { name: slot.name })?;
                    out.push_str(value);
                }
            }
        }
        Ok(out)
    }

    /// Checks the template. `surface` is the folder it was filed under and
    /// `file_stem` the file it came from, when there is one.
    ///
    /// # Errors
    ///
    /// The first problem found.
    pub fn validate(
        &self,
        surface: Option<MediaKind>,
        file_stem: Option<&str>,
    ) -> Result<(), TemplateError> {
        if self.id.trim().is_empty() {
            return Err(TemplateError::MissingId);
        }
        if let Some(file) = file_stem {
            if file != self.id {
                return Err(TemplateError::IdMismatch {
                    id: self.id.clone(),
                    file: file.to_owned(),
                });
            }
        }
        if let Some(expected) = surface {
            if expected != self.surface {
                return Err(TemplateError::WrongSurface {
                    expected,
                    found: self.surface,
                });
            }
        }
        if self.title.trim().is_empty() {
            return Err(TemplateError::EmptyTitle);
        }
        let chars = self.prompt.trim().chars().count();
        if chars < MIN_PROMPT_CHARS {
            return Err(TemplateError::PromptTooShort {
                chars,
                min: MIN_PROMPT_CHARS,
            });
        }
        if self.source.repo.trim().is_empty() || self.source.license.trim().is_empty() {
            return Err(TemplateError::MissingSource);
        }
        self.slots().map(|_| ())
    }

    /// One attribution line: `"<title>" from <repo> by <author>, <license>`.
    pub fn attribution(&self) -> String {
        let by = self
            .source
            .author
            .as_deref()
            .map(|a| format!(" by {a}"))
            .unwrap_or_default();
        format!(
            "\"{}\" from {}{by}, {}",
            self.title, self.source.repo, self.source.license
        )
    }
}

/// A file [`load_dir`] skipped, and why.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub struct Rejected {
    /// The file.
    pub path: PathBuf,
    /// Why.
    pub reason: TemplateError,
}

/// What [`load_dir`] found.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
#[non_exhaustive]
pub struct TemplateScan {
    /// Valid templates, image first, then by title.
    pub templates: Vec<PromptTemplate>,
    /// Files skipped.
    pub rejected: Vec<Rejected>,
}

/// Reads `<root>/image/*.json` and `<root>/video/*.json`. A missing folder
/// is skipped; a bad file is reported in [`TemplateScan::rejected`].
pub fn load_dir(root: &Path) -> TemplateScan {
    let mut scan = TemplateScan::default();
    for surface in [MediaKind::Image, MediaKind::Video] {
        let Ok(entries) = fs::read_dir(root.join(surface.as_str())) else {
            continue;
        };
        let mut paths: Vec<PathBuf> = entries
            .filter_map(Result::ok)
            .map(|e| e.path())
            .filter(|p| p.is_file() && p.extension().is_some_and(|e| e == "json"))
            .collect();
        paths.sort();
        for path in paths {
            let stem = path
                .file_stem()
                .and_then(|s| s.to_str())
                .unwrap_or_default()
                .to_owned();
            let loaded = fs::read_to_string(&path)
                .map_err(|e| e.to_string())
                .and_then(|text| {
                    serde_json::from_str::<PromptTemplate>(&text).map_err(|e| e.to_string())
                })
                .map_err(|detail| TemplateError::Unreadable { detail })
                .and_then(|t| t.validate(Some(surface), Some(&stem)).map(|()| t));
            match loaded {
                Ok(t) => scan.templates.push(t),
                Err(reason) => scan.rejected.push(Rejected { path, reason }),
            }
        }
    }
    scan.templates.sort_by(|a, b| {
        (a.surface != MediaKind::Image)
            .cmp(&(b.surface != MediaKind::Image))
            .then_with(|| a.title.cmp(&b.title))
    });
    scan
}

#[cfg(test)]
mod tests {
    use super::*;

    fn template(prompt: &str) -> PromptTemplate {
        PromptTemplate::new(
            "t",
            MediaKind::Video,
            "T",
            prompt,
            TemplateSource::new("repo", "MIT"),
        )
    }

    #[test]
    fn slots_parse_in_order_and_dedupe() {
        let t = template(
            r#"{argument name="a" default="1"} and {argument default="x" name="b"} then {argument name="a"}"#,
        );
        let slots = t.slots().unwrap();
        assert_eq!(slots.len(), 2);
        assert_eq!(slots[1].name, "b");
        assert_eq!(slots[1].default.as_deref(), Some("x"));
        assert_eq!(t.render(&BTreeMap::new()).unwrap(), "1 and x then 1");
    }

    #[test]
    fn a_slot_without_a_default_needs_an_argument() {
        let t = template(r#"A slow dolly shot of {argument name="place"} at night"#);
        assert_eq!(
            t.render(&BTreeMap::new()),
            Err(TemplateError::MissingArgument {
                name: "place".into()
            })
        );
        let typo = BTreeMap::from([("plcae".to_owned(), "Lisbon".to_owned())]);
        assert_eq!(
            t.render(&typo),
            Err(TemplateError::UnknownArgument {
                name: "plcae".into()
            })
        );
    }

    #[test]
    fn braces_inside_quotes_and_lookalike_words_are_text() {
        let t = template(r#"{argumentative} tone, {argument name="x" default="a}b"} done"#);
        assert_eq!(
            t.render(&BTreeMap::new()).unwrap(),
            "{argumentative} tone, a}b done"
        );
    }

    #[test]
    fn malformed_slots_are_rejected_with_their_offset() {
        for (prompt, offset) in [
            (r#"twenty-plus characters {argument name="x""#, 23),
            (r#"twenty-plus characters {argument default="x"}"#, 23),
            (r#"twenty-plus characters {argument name=x}"#, 23),
            (r#"twenty-plus characters {argument color="x"}"#, 23),
        ] {
            match template(prompt).validate(None, None) {
                Err(TemplateError::BadSlot { offset: o, .. }) => assert_eq!(o, offset, "{prompt}"),
                other => panic!("{prompt}: {other:?}"),
            }
        }
    }

    #[test]
    fn validation_rejects_short_prompts_and_the_wrong_surface() {
        let short = template("too short");
        assert_eq!(
            short.validate(None, None),
            Err(TemplateError::PromptTooShort { chars: 9, min: 20 })
        );
        let t = template("A long enough prompt for a video clip");
        assert_eq!(
            t.validate(Some(MediaKind::Image), None),
            Err(TemplateError::WrongSurface {
                expected: MediaKind::Image,
                found: MediaKind::Video
            })
        );
        assert!(matches!(
            t.validate(None, Some("other")),
            Err(TemplateError::IdMismatch { .. })
        ));
        let mut unsourced = t.clone();
        unsourced.source.license = " ".into();
        assert_eq!(
            unsourced.validate(None, None),
            Err(TemplateError::MissingSource)
        );
        assert!(t.validate(Some(MediaKind::Video), Some("t")).is_ok());
    }

    #[test]
    fn attribution_credits_the_author_when_known() {
        let mut t = template("A long enough prompt for a video clip");
        assert_eq!(t.attribution(), "\"T\" from repo, MIT");
        t.source = t.source.with_author("Ada");
        assert_eq!(t.attribution(), "\"T\" from repo by Ada, MIT");
    }

    #[test]
    fn load_dir_keeps_good_files_and_reports_bad_ones() {
        let root = std::env::temp_dir().join(format!(
            "cosmos-media-templates-{}-{}",
            std::process::id(),
            super::super::job::now_unix_ms()
        ));
        let write = |rel: &str, body: &str| {
            let p = root.join(rel);
            fs::create_dir_all(p.parent().unwrap()).unwrap();
            fs::write(p, body).unwrap();
        };
        let good = |id: &str, surface: &str, title: &str| {
            format!(
                r#"{{"id":"{id}","surface":"{surface}","title":"{title}",
                    "prompt":"A long enough prompt with a {{argument name=\"x\" default=\"y\"}}",
                    "source":{{"repo":"r","license":"MIT"}}}}"#
            )
        };
        write("image/b.json", &good("b", "image", "Bravo"));
        write("image/a.json", &good("a", "image", "Alpha"));
        write("video/v.json", &good("v", "video", "Aardvark"));
        write("video/wrong.json", &good("wrong", "image", "Misfiled"));
        write("video/broken.json", "{");
        write("video/notes.txt", "ignored");

        let scan = load_dir(&root);
        let titles: Vec<_> = scan.templates.iter().map(|t| t.title.as_str()).collect();
        assert_eq!(titles, ["Alpha", "Bravo", "Aardvark"]);
        assert_eq!(scan.rejected.len(), 2);
        assert!(scan
            .rejected
            .iter()
            .any(|r| matches!(r.reason, TemplateError::WrongSurface { .. })));
        assert!(scan
            .rejected
            .iter()
            .any(|r| matches!(r.reason, TemplateError::Unreadable { .. })));
        fs::remove_dir_all(&root).unwrap();
    }
}
