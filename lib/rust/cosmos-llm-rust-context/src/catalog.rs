//! Catalogs: put an index of reference material in the prompt, and let the
//! model pull each entry's full text when it needs it.
//!
//! A [`Catalog`] is data: a name and a list of [`CatalogEntry`]s, each an id,
//! a one-line label and a [`BodyRef`] saying where the full text lives.
//! [`Catalog::lower`] turns it into prompt sections for a run:
//!
//! - With tools, an index of `- id: label` lines and an instruction to read
//!   the entry with the `catalog_fetch` tool before using it.
//! - Without tools, the full bodies inline, because an index the model cannot
//!   dereference is no use. Over a byte cap, the first entries that fit are
//!   kept and the rest are listed as left out.
//!
//! Fetching goes through [`Catalog::fetch`], which looks the id up in the
//! catalog's own entry list before touching any [`BodySource`]. A path from
//! the model never reaches a filesystem: only the `body` refs written into
//! the catalog are ever read.
//!
//! # Examples
//!
//! ```rust
//! use cosmos_llm_context::{BodyRef, Catalog, CatalogEntry, InlineBodies, RunProfile};
//!
//! let catalog = Catalog::new("palettes")
//!     .with_entry(CatalogEntry::new("dusk", "Dusk: muted purples", BodyRef::inline("#2b2d42 ...")));
//!
//! let tools = catalog.lower(&RunProfile::with_tools(), &InlineBodies).unwrap();
//! assert!(tools.sections[0].rendered().contains("- dusk: Dusk: muted purples"));
//!
//! let text = catalog.lower(&RunProfile::text_only(), &InlineBodies).unwrap();
//! assert!(text.sections[0].rendered().contains("#2b2d42"));
//! ```

use std::collections::{BTreeMap, HashMap};

use cosmos_llm_virtual_filesystem::Filesystem;
use serde::{Deserialize, Serialize};

use crate::plan::{ProfilePredicate, PromptSection, RunProfile, SectionKind};

/// The name of the tool that fetches catalog entries.
pub const CATALOG_FETCH_TOOL: &str = "catalog_fetch";

/// The inline byte cap when a catalog sets none.
pub const DEFAULT_INLINE_CAP_BYTES: usize = 32 * 1024;

/// Where an entry's full text lives.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum BodyRef {
    /// The text itself.
    Inline {
        /// The text.
        text: String,
    },
    /// A file in a virtual filesystem.
    Vfs {
        /// The path, relative to the filesystem root.
        path: String,
    },
    /// A key in a key-value store.
    Store {
        /// The key.
        key: String,
    },
}

impl BodyRef {
    /// Inline text.
    pub fn inline(text: impl Into<String>) -> Self {
        Self::Inline { text: text.into() }
    }

    /// A virtual filesystem path.
    pub fn vfs(path: impl Into<String>) -> Self {
        Self::Vfs { path: path.into() }
    }

    /// A store key.
    pub fn store(key: impl Into<String>) -> Self {
        Self::Store { key: key.into() }
    }
}

/// Resolves the [`BodyRef`]s of a catalog. Inline bodies never reach it.
///
/// Implemented for [`Filesystem`] (`vfs` refs), for string maps (`store`
/// refs) and for [`InlineBodies`] (nothing).
pub trait BodySource {
    /// The text `body` points at, or `None` when this source has none.
    fn read(&self, body: &BodyRef) -> Option<String>;
}

/// A [`BodySource`] that resolves nothing: for catalogs whose bodies are all
/// inline.
#[derive(Debug, Clone, Copy, Default)]
pub struct InlineBodies;

impl BodySource for InlineBodies {
    fn read(&self, _: &BodyRef) -> Option<String> {
        None
    }
}

impl BodySource for Filesystem {
    fn read(&self, body: &BodyRef) -> Option<String> {
        match body {
            BodyRef::Vfs { path } => self.find_file(path)?.content.clone(),
            _ => None,
        }
    }
}

impl BodySource for BTreeMap<String, String> {
    fn read(&self, body: &BodyRef) -> Option<String> {
        match body {
            BodyRef::Store { key } => self.get(key).cloned(),
            _ => None,
        }
    }
}

impl BodySource for HashMap<String, String> {
    fn read(&self, body: &BodyRef) -> Option<String> {
        match body {
            BodyRef::Store { key } => self.get(key).cloned(),
            _ => None,
        }
    }
}

/// One fetchable entry.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct CatalogEntry {
    /// The id the model fetches it by.
    pub id: String,
    /// One line saying what it is. Shown in the index.
    pub label: String,
    /// Where the full text lives.
    pub body: BodyRef,
}

impl CatalogEntry {
    /// An entry.
    pub fn new(id: impl Into<String>, label: impl Into<String>, body: BodyRef) -> Self {
        Self {
            id: id.into(),
            label: label.into(),
            body,
        }
    }
}

/// A named collection of reference material.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Catalog {
    /// The name, as the fetch tool's `catalog` argument and the section label.
    pub name: String,
    /// The entries, in index order. Also the fetch allowlist.
    pub entries: Vec<CatalogEntry>,
    /// Replaces the default instruction under the index.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fetch_hint: Option<String>,
    /// Byte cap for the inline form. [`DEFAULT_INLINE_CAP_BYTES`] when unset.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub inline_cap_bytes: Option<usize>,
}

/// An id or a body that [`Catalog::fetch`] cannot return.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[non_exhaustive]
pub enum CatalogError {
    /// The id is not in the catalog.
    #[error("catalog {catalog:?} has no entry {id:?}; valid ids: {}", valid.join(", "))]
    UnknownEntry {
        /// The catalog.
        catalog: String,
        /// The id asked for.
        id: String,
        /// Every id the catalog has.
        valid: Vec<String>,
    },
    /// The entry is listed, but its body could not be read.
    #[error("catalog {catalog:?}: the body of {id:?} could not be read")]
    MissingBody {
        /// The catalog.
        catalog: String,
        /// The entry.
        id: String,
    },
}

/// The sections [`Catalog::lower`] produced, and what it left out.
#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub struct CatalogLowering {
    /// Zero or one sections: none for an empty catalog.
    pub sections: Vec<PromptSection>,
    /// Ids of entries left out of the inline form to fit the byte cap, in
    /// catalog order. Always empty for the index form.
    pub omitted: Vec<String>,
}

impl Catalog {
    /// An empty catalog.
    pub fn new(name: impl Into<String>) -> Self {
        Self {
            name: name.into(),
            entries: Vec::new(),
            fetch_hint: None,
            inline_cap_bytes: None,
        }
    }

    /// Appends an entry.
    pub fn with_entry(mut self, entry: CatalogEntry) -> Self {
        self.entries.push(entry);
        self
    }

    /// Sets the instruction shown under the index.
    pub fn with_fetch_hint(mut self, hint: impl Into<String>) -> Self {
        self.fetch_hint = Some(hint.into());
        self
    }

    /// Sets the inline byte cap.
    pub fn with_inline_cap(mut self, bytes: usize) -> Self {
        self.inline_cap_bytes = Some(bytes);
        self
    }

    /// The entry `id`. Reads nothing.
    ///
    /// # Errors
    ///
    /// [`CatalogError::UnknownEntry`], listing the valid ids.
    pub fn entry(&self, id: &str) -> Result<&CatalogEntry, CatalogError> {
        self.entries
            .iter()
            .find(|e| e.id == id)
            .ok_or_else(|| CatalogError::UnknownEntry {
                catalog: self.name.clone(),
                id: id.to_string(),
                valid: self.ids(),
            })
    }

    /// Every entry id, in order.
    pub fn ids(&self) -> Vec<String> {
        self.entries.iter().map(|e| e.id.clone()).collect()
    }

    /// The full text of entry `id`. The id is checked against the entry list
    /// first, so an unknown id reads nothing from `source`.
    ///
    /// # Errors
    ///
    /// [`CatalogError::UnknownEntry`] for an id not in the catalog;
    /// [`CatalogError::MissingBody`] when `source` cannot resolve its body.
    pub fn fetch(&self, id: &str, source: &dyn BodySource) -> Result<String, CatalogError> {
        let entry = self.entry(id)?;
        self.body(entry, source)
    }

    fn body(&self, entry: &CatalogEntry, source: &dyn BodySource) -> Result<String, CatalogError> {
        match &entry.body {
            BodyRef::Inline { text } => Some(text.clone()),
            other => source.read(other),
        }
        .ok_or_else(|| CatalogError::MissingBody {
            catalog: self.name.clone(),
            id: entry.id.clone(),
        })
    }

    /// The instruction under the index.
    pub fn hint(&self) -> String {
        self.fetch_hint.clone().unwrap_or_else(|| {
            format!(
                "Before using an entry, call `{CATALOG_FETCH_TOOL}` with catalog \"{}\" and its \
                 id to read it in full. Do not work from the label alone.",
                self.name
            )
        })
    }

    /// The index text: a header, one `- id: label` line per entry, then
    /// the fetch instruction.
    pub fn index_text(&self) -> String {
        let mut out = format!("Catalog \"{}\":\n", self.name);
        for e in &self.entries {
            out.push_str(&format!("- {}: {}\n", e.id, e.label));
        }
        out.push_str(&self.hint());
        out
    }

    /// The catalog as sections for a run with `profile`: the index when the
    /// run has tools, else the bodies inline, cut to the byte cap.
    ///
    /// The section is [`SectionKind::CatalogIndex`], labelled with the
    /// catalog's name, and requires [`ProfilePredicate::Tools`] or
    /// [`ProfilePredicate::NoTools`] to match the form chosen. The index form
    /// reads no bodies.
    ///
    /// The cap counts the header and the kept entries; the line naming what
    /// was left out comes on top.
    ///
    /// # Errors
    ///
    /// [`CatalogError::MissingBody`] when the inline form cannot read a body.
    pub fn lower(
        &self,
        profile: &RunProfile,
        source: &dyn BodySource,
    ) -> Result<CatalogLowering, CatalogError> {
        if self.entries.is_empty() {
            return Ok(CatalogLowering {
                sections: Vec::new(),
                omitted: Vec::new(),
            });
        }
        let (text, requires, omitted) = if profile.tools {
            (self.index_text(), ProfilePredicate::Tools, Vec::new())
        } else {
            let (text, omitted) = self.inline_text(source)?;
            (text, ProfilePredicate::NoTools, omitted)
        };
        let section = PromptSection::text(SectionKind::CatalogIndex, text)
            .with_label(self.name.clone())
            .with_requires(requires);
        Ok(CatalogLowering {
            sections: vec![section],
            omitted,
        })
    }

    fn inline_text(&self, source: &dyn BodySource) -> Result<(String, Vec<String>), CatalogError> {
        let cap = self.inline_cap_bytes.unwrap_or(DEFAULT_INLINE_CAP_BYTES);
        let mut out = format!("Catalog \"{}\", every entry in full:", self.name);
        let mut omitted = Vec::new();
        for e in &self.entries {
            if !omitted.is_empty() {
                omitted.push(e.id.clone());
                continue;
            }
            let chunk = format!("\n\n## {}: {}\n\n{}", e.id, e.label, self.body(e, source)?);
            if out.len() + chunk.len() > cap {
                omitted.push(e.id.clone());
            } else {
                out.push_str(&chunk);
            }
        }
        if !omitted.is_empty() {
            let n = omitted.len();
            out.push_str(&format!(
                "\n\n({n} more {} left out to stay under {cap} bytes: {}.)",
                if n == 1 { "entry" } else { "entries" },
                omitted.join(", ")
            ));
        }
        Ok((out, omitted))
    }
}

#[cfg(test)]
mod tests {
    use std::cell::Cell;

    use super::*;

    fn catalog() -> Catalog {
        Catalog::new("design-systems")
            .with_entry(CatalogEntry::new(
                "dusk",
                "Muted purples",
                BodyRef::vfs("systems/dusk.md"),
            ))
            .with_entry(CatalogEntry::new(
                "mono",
                "Black and white",
                BodyRef::store("mono"),
            ))
            .with_entry(CatalogEntry::new(
                "neon",
                "High contrast",
                BodyRef::inline("Neon: #39ff14 on #000."),
            ))
    }

    struct Both {
        fs: Filesystem,
        store: BTreeMap<String, String>,
    }

    impl BodySource for Both {
        fn read(&self, body: &BodyRef) -> Option<String> {
            self.fs.read(body).or_else(|| self.store.read(body))
        }
    }

    fn bodies() -> Both {
        Both {
            fs: Filesystem::build("/", |root| {
                root.directory("systems", |d| {
                    d.file(
                        "dusk.md",
                        Some("Dusk: #2b2d42, #8d99ae."),
                        Default::default(),
                    )
                    .unwrap();
                });
            }),
            store: BTreeMap::from([("mono".to_string(), "Mono: #000, #fff.".to_string())]),
        }
    }

    /// Counts reads, to show what touches the source.
    struct Counting(Cell<usize>);

    impl BodySource for Counting {
        fn read(&self, _: &BodyRef) -> Option<String> {
            self.0.set(self.0.get() + 1);
            Some("x".into())
        }
    }

    #[test]
    fn tools_profile_gets_an_index_and_reads_nothing() {
        let source = Counting(Cell::new(0));
        let out = catalog().lower(&RunProfile::with_tools(), &source).unwrap();
        assert_eq!(source.0.get(), 0);
        assert!(out.omitted.is_empty());
        let s = &out.sections[0];
        assert_eq!(s.kind, SectionKind::CatalogIndex);
        assert_eq!(s.label.as_deref(), Some("design-systems"));
        assert_eq!(s.requires, ProfilePredicate::Tools);
        assert_eq!(
            s.rendered(),
            "Catalog \"design-systems\":\n\
             - dusk: Muted purples\n\
             - mono: Black and white\n\
             - neon: High contrast\n\
             Before using an entry, call `catalog_fetch` with catalog \"design-systems\" and \
             its id to read it in full. Do not work from the label alone."
        );
    }

    #[test]
    fn tool_less_profile_gets_bodies_inline() {
        let out = catalog()
            .lower(&RunProfile::text_only(), &bodies())
            .unwrap();
        let s = &out.sections[0];
        assert_eq!(s.requires, ProfilePredicate::NoTools);
        assert_eq!(
            s.rendered(),
            "Catalog \"design-systems\", every entry in full:\n\n\
             ## dusk: Muted purples\n\nDusk: #2b2d42, #8d99ae.\n\n\
             ## mono: Black and white\n\nMono: #000, #fff.\n\n\
             ## neon: High contrast\n\nNeon: #39ff14 on #000."
        );
        assert!(out.omitted.is_empty());
    }

    #[test]
    fn inline_respects_the_cap_and_reports_omissions() {
        let full = catalog()
            .lower(&RunProfile::text_only(), &bodies())
            .unwrap()
            .sections[0]
            .rendered();
        // Room for the header and the first entry only.
        let cap = full.find("\n\n## mono").unwrap();
        let out = catalog()
            .with_inline_cap(cap)
            .lower(&RunProfile::text_only(), &bodies())
            .unwrap();
        assert_eq!(out.omitted, ["mono", "neon"]);
        let text = out.sections[0].rendered();
        assert!(text.starts_with(&full[..cap]));
        assert!(text.ends_with(&format!(
            "\n\n(2 more entries left out to stay under {cap} bytes: mono, neon.)"
        )));
        assert!(!text.contains("Mono:"));
    }

    #[test]
    fn unknown_id_lists_valid_ids_and_reads_nothing() {
        let source = Counting(Cell::new(0));
        let err = catalog().fetch("../etc/passwd", &source).unwrap_err();
        assert_eq!(source.0.get(), 0);
        assert_eq!(
            err.to_string(),
            "catalog \"design-systems\" has no entry \"../etc/passwd\"; valid ids: dusk, mono, neon"
        );
        assert_eq!(
            catalog().fetch("mono", &bodies()).unwrap(),
            "Mono: #000, #fff."
        );
    }

    #[test]
    fn missing_body_is_an_error() {
        let err = catalog().fetch("dusk", &InlineBodies).unwrap_err();
        assert!(matches!(err, CatalogError::MissingBody { .. }));
        assert!(catalog()
            .lower(&RunProfile::text_only(), &InlineBodies)
            .is_err());
    }

    #[test]
    fn empty_catalog_lowers_to_nothing() {
        let out = Catalog::new("x")
            .lower(&RunProfile::with_tools(), &InlineBodies)
            .unwrap();
        assert!(out.sections.is_empty());
    }
}
