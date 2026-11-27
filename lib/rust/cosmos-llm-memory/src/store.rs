//! The store trait, its snapshot and config IRs, and the markdown layout
//! over a directory or the virtual filesystem.

use std::fs;
use std::io::Write as _;
use std::path::{Path, PathBuf};

use cosmos_llm_context::PromptSection;
use cosmos_llm_virtual_filesystem::Filesystem;
use serde::{Deserialize, Serialize};

use crate::entry::{valid_id, MemoryEntry, INDEX_FILE};
use crate::error::MemoryError;
use crate::index::{self, MemoryIndex, DEFAULT_INDEX};
use crate::profile::{empty_profile, merge_profile, PROFILE_ID};
use crate::render::{render_section, RenderOptions};

/// The config file in a memory folder.
pub const CONFIG_FILE: &str = ".config.json";

/// Whether memory is read into prompts and whether extractors may write it.
///
/// Reading is on and writing is off by default: automatic extraction from
/// chat turned out to mint junk facts, so it proposes until the user opts in.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct MemoryConfig {
    /// Schema version, currently 1.
    #[serde(default = "one")]
    pub v: u32,
    /// Render active entries into prompts.
    #[serde(default = "yes")]
    pub read: bool,
    /// Let extractors write entries rather than only propose them.
    #[serde(default)]
    pub write: bool,
}

fn one() -> u32 {
    1
}

fn yes() -> bool {
    true
}

impl Default for MemoryConfig {
    fn default() -> Self {
        Self {
            v: 1,
            read: true,
            write: false,
        }
    }
}

impl MemoryConfig {
    /// Sets `read`.
    #[must_use]
    pub fn with_read(mut self, read: bool) -> Self {
        self.read = read;
        self
    }

    /// Sets `write`.
    #[must_use]
    pub fn with_write(mut self, write: bool) -> Self {
        self.write = write;
        self
    }
}

/// Every entry in a store, the index, and what could not be read.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct MemorySnapshot {
    /// Every readable entry, active or not, sorted by id.
    pub entries: Vec<MemoryEntry>,
    /// Which entries are active.
    pub index: MemoryIndex,
    /// Files skipped and index lines pointing nowhere, one line each.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub warnings: Vec<String>,
}

impl MemorySnapshot {
    /// A snapshot of these entries and index.
    pub fn new(mut entries: Vec<MemoryEntry>, index: MemoryIndex) -> Self {
        entries.sort_by(|a, b| a.id.cmp(&b.id));
        Self {
            entries,
            index,
            warnings: Vec::new(),
        }
    }

    /// The entry with this id.
    pub fn get(&self, id: &str) -> Option<&MemoryEntry> {
        self.entries.iter().find(|e| e.id == id)
    }

    /// The active entries, in index order. Index lines with no entry are
    /// skipped.
    pub fn active(&self) -> Vec<&MemoryEntry> {
        self.index
            .active
            .iter()
            .filter_map(|id| self.get(id))
            .collect()
    }
}

/// Where memory lives.
///
/// Writes keep the index honest: [`MemoryStore::put`] writes the entry
/// before it links it, and [`MemoryStore::remove`] unlinks it before it
/// deletes the file, so the index never links a file that is not there yet.
pub trait MemoryStore {
    /// The store's config, or the default when it has none.
    ///
    /// # Errors
    ///
    /// When the config cannot be read or does not parse.
    fn config(&self) -> Result<MemoryConfig, MemoryError>;

    /// Every entry and the index.
    ///
    /// # Errors
    ///
    /// When the store cannot be read. Single unreadable entries are skipped
    /// with a warning instead.
    fn snapshot(&self) -> Result<MemorySnapshot, MemoryError>;

    /// Writes `entry`, then links it from the index when `active` and
    /// unlinks it otherwise. An existing link line is rewritten with the
    /// entry's current name and description.
    ///
    /// # Errors
    ///
    /// [`MemoryError::InvalidId`] for an id [`valid_id`] rejects, and
    /// storage failures. When the entry write fails, the index is untouched.
    fn put(&mut self, entry: &MemoryEntry, active: bool) -> Result<(), MemoryError>;

    /// Links or unlinks an existing entry without touching its file.
    ///
    /// # Errors
    ///
    /// [`MemoryError::NotFound`] when linking an entry that does not exist.
    fn set_active(&mut self, id: &str, active: bool) -> Result<(), MemoryError>;

    /// Unlinks the entry, then deletes it. Returns whether a file was
    /// deleted.
    ///
    /// # Errors
    ///
    /// Storage failures.
    fn remove(&mut self, id: &str) -> Result<bool, MemoryError>;

    /// The entry with this id.
    ///
    /// # Errors
    ///
    /// As for [`MemoryStore::snapshot`].
    fn get(&self, id: &str) -> Result<Option<MemoryEntry>, MemoryError> {
        Ok(self.snapshot()?.get(id).cloned())
    }

    /// Active memory as a prompt section, or `None` when `read` is off or
    /// nothing is active.
    ///
    /// # Errors
    ///
    /// As for [`MemoryStore::config`] and [`MemoryStore::snapshot`].
    fn render(&self, options: &RenderOptions) -> Result<Option<PromptSection>, MemoryError> {
        if !self.config()?.read {
            return Ok(None);
        }
        Ok(render_section(&self.snapshot()?, options))
    }

    /// Merges `fields` into the profile entry ([`PROFILE_ID`]) by label and
    /// writes it, creating and activating it if it does not exist. An
    /// existing profile keeps its index state.
    ///
    /// # Errors
    ///
    /// As for [`MemoryStore::snapshot`] and [`MemoryStore::put`].
    fn merge_profile(&mut self, fields: &[(&str, &str)]) -> Result<MemoryEntry, MemoryError> {
        let snap = self.snapshot()?;
        let (base, active) = match snap.get(PROFILE_ID) {
            Some(e) => (e.clone(), snap.index.is_active(PROFILE_ID)),
            None => (empty_profile(), true),
        };
        let merged = merge_profile(&base, fields);
        self.put(&merged, active)?;
        Ok(merged)
    }
}

/// The files a [`MarkdownStore`] keeps: one flat folder.
///
/// Names are plain file names (`MEMORY.md`, `user_role.md`,
/// `.config.json`), never paths.
pub trait FileSet {
    /// The file's text, or `None` when it does not exist.
    ///
    /// # Errors
    ///
    /// When it exists but cannot be read.
    fn read(&self, name: &str) -> Result<Option<String>, MemoryError>;

    /// Creates or replaces a file. A reader sees the old or the new text,
    /// never a mix.
    ///
    /// # Errors
    ///
    /// When the write fails.
    fn write(&mut self, name: &str, text: &str) -> Result<(), MemoryError>;

    /// Deletes a file. Returns whether it existed.
    ///
    /// # Errors
    ///
    /// When it exists but cannot be deleted.
    fn remove(&mut self, name: &str) -> Result<bool, MemoryError>;

    /// The names of the files in the folder.
    ///
    /// # Errors
    ///
    /// When the folder exists but cannot be listed.
    fn list(&self) -> Result<Vec<String>, MemoryError>;
}

/// A folder on disk. Missing folders read as empty and are created on the
/// first write. Writes go to a temporary file that is renamed into place.
#[derive(Debug, Clone)]
pub struct DirFiles {
    root: PathBuf,
}

impl DirFiles {
    /// The folder at `root`.
    pub fn new(root: impl Into<PathBuf>) -> Self {
        Self { root: root.into() }
    }

    /// The folder.
    pub fn root(&self) -> &Path {
        &self.root
    }

    fn io(&self, name: &str, source: std::io::Error) -> MemoryError {
        MemoryError::Io {
            path: self.root.join(name),
            source,
        }
    }
}

impl FileSet for DirFiles {
    fn read(&self, name: &str) -> Result<Option<String>, MemoryError> {
        match fs::read_to_string(self.root.join(name)) {
            Ok(text) => Ok(Some(text)),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
            Err(e) => Err(self.io(name, e)),
        }
    }

    fn write(&mut self, name: &str, text: &str) -> Result<(), MemoryError> {
        fs::create_dir_all(&self.root).map_err(|e| self.io("", e))?;
        let tmp = self.root.join(format!(".{name}.tmp"));
        let mut f = fs::File::create(&tmp).map_err(|e| self.io(name, e))?;
        f.write_all(text.as_bytes())
            .and_then(|()| f.sync_all())
            .map_err(|e| self.io(name, e))?;
        drop(f);
        fs::rename(&tmp, self.root.join(name)).map_err(|e| {
            let _ = fs::remove_file(&tmp);
            self.io(name, e)
        })
    }

    fn remove(&mut self, name: &str) -> Result<bool, MemoryError> {
        match fs::remove_file(self.root.join(name)) {
            Ok(()) => Ok(true),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(false),
            Err(e) => Err(self.io(name, e)),
        }
    }

    fn list(&self) -> Result<Vec<String>, MemoryError> {
        let dir = match fs::read_dir(&self.root) {
            Ok(d) => d,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
            Err(e) => return Err(self.io("", e)),
        };
        let mut names = Vec::new();
        for item in dir {
            let item = item.map_err(|e| self.io("", e))?;
            if item.file_type().map(|t| t.is_file()).unwrap_or(false) {
                if let Some(n) = item.file_name().to_str() {
                    names.push(n.to_owned());
                }
            }
        }
        Ok(names)
    }
}

/// A folder in a [`Filesystem`].
#[derive(Debug, Clone)]
pub struct VfsFiles {
    fs: Filesystem,
    dir: String,
}

impl VfsFiles {
    /// The folder `dir` (e.g. `"memory"`, or `""` for the root) in `fs`.
    pub fn new(fs: Filesystem, dir: impl Into<String>) -> Self {
        Self {
            fs,
            dir: dir.into().trim_matches('/').to_owned(),
        }
    }

    /// The filesystem.
    pub fn filesystem(&self) -> &Filesystem {
        &self.fs
    }

    /// Returns the filesystem.
    pub fn into_filesystem(self) -> Filesystem {
        self.fs
    }

    fn path(&self, name: &str) -> String {
        if self.dir.is_empty() {
            name.to_owned()
        } else {
            format!("{}/{name}", self.dir)
        }
    }
}

impl FileSet for VfsFiles {
    fn read(&self, name: &str) -> Result<Option<String>, MemoryError> {
        Ok(self
            .fs
            .find_file(&self.path(name))
            .map(|f| f.content.clone().unwrap_or_default()))
    }

    fn write(&mut self, name: &str, text: &str) -> Result<(), MemoryError> {
        let path = self.path(name);
        self.fs
            .set_file(&path, text)
            .map_err(|e| MemoryError::Vfs(e.to_string()))
    }

    fn remove(&mut self, name: &str) -> Result<bool, MemoryError> {
        let path = self.path(name);
        Ok(self.fs.remove_file(&path))
    }

    fn list(&self) -> Result<Vec<String>, MemoryError> {
        Ok(self
            .fs
            .find_dir(&self.dir)
            .map(|d| d.files.iter().map(|f| f.name.clone()).collect())
            .unwrap_or_default())
    }
}

/// The open-design / Claude Code layout: `MEMORY.md`, one `<id>.md` per
/// entry, and `.config.json`, over any [`FileSet`].
///
/// ```
/// use cosmos_llm_memory::{MemoryEntry, MemoryKind, MemoryStore, RenderOptions, VfsStore};
///
/// let mut store = VfsStore::in_memory("memory");
/// let e = MemoryEntry::new(MemoryKind::Feedback, "Tabs", "Indent with tabs.")
///     .with_description("indentation");
/// store.put(&e, true).unwrap();
///
/// let section = store.render(&RenderOptions::default()).unwrap().unwrap();
/// assert!(section.rendered().contains("- **Tabs** — indentation\n  Indent with tabs."));
///
/// store.set_active(&e.id, false).unwrap();
/// assert!(store.render(&RenderOptions::default()).unwrap().is_none());
/// assert!(store.get(&e.id).unwrap().is_some());
/// ```
#[derive(Debug, Clone)]
pub struct MarkdownStore<F> {
    files: F,
}

/// A memory folder on disk.
pub type DirStore = MarkdownStore<DirFiles>;

/// A memory folder in the virtual filesystem.
pub type VfsStore = MarkdownStore<VfsFiles>;

impl MarkdownStore<DirFiles> {
    /// The memory folder at `root`.
    pub fn dir(root: impl Into<PathBuf>) -> Self {
        Self::new(DirFiles::new(root))
    }
}

impl MarkdownStore<VfsFiles> {
    /// The memory folder `dir` in `fs`.
    pub fn vfs(fs: Filesystem, dir: impl Into<String>) -> Self {
        Self::new(VfsFiles::new(fs, dir))
    }

    /// The memory folder `dir` in a new, empty filesystem.
    pub fn in_memory(dir: impl Into<String>) -> Self {
        Self::vfs(Filesystem::new("/"), dir)
    }
}

impl<F: FileSet> MarkdownStore<F> {
    /// A store over `files`.
    pub fn new(files: F) -> Self {
        Self { files }
    }

    /// The files.
    pub fn files(&self) -> &F {
        &self.files
    }

    /// Returns the files.
    pub fn into_files(self) -> F {
        self.files
    }

    /// Writes `.config.json`.
    ///
    /// # Errors
    ///
    /// When the write fails.
    pub fn set_config(&mut self, config: &MemoryConfig) -> Result<(), MemoryError> {
        let text =
            serde_json::to_string_pretty(config).map_err(|e| MemoryError::Config(e.to_string()))?;
        self.files.write(CONFIG_FILE, &(text + "\n"))
    }

    fn check(id: &str) -> Result<(), MemoryError> {
        if valid_id(id) {
            Ok(())
        } else {
            Err(MemoryError::InvalidId(id.to_owned()))
        }
    }

    fn link(&mut self, entry: &MemoryEntry) -> Result<(), MemoryError> {
        let current = self.files.read(INDEX_FILE)?;
        let base = current.as_deref().unwrap_or(DEFAULT_INDEX);
        let next = index::upsert(
            base,
            &entry.id,
            &index::line_for(&entry.id, &entry.name, &entry.description),
        );
        if current.as_deref() != Some(next.as_str()) {
            self.files.write(INDEX_FILE, &next)?;
        }
        Ok(())
    }

    fn unlink(&mut self, id: &str) -> Result<(), MemoryError> {
        let Some(current) = self.files.read(INDEX_FILE)? else {
            return Ok(());
        };
        let next = index::remove(&current, id);
        if next != current {
            self.files.write(INDEX_FILE, &next)?;
        }
        Ok(())
    }
}

impl<F: FileSet> MemoryStore for MarkdownStore<F> {
    fn config(&self) -> Result<MemoryConfig, MemoryError> {
        match self.files.read(CONFIG_FILE)? {
            None => Ok(MemoryConfig::default()),
            Some(text) => {
                serde_json::from_str(&text).map_err(|e| MemoryError::Config(e.to_string()))
            }
        }
    }

    fn snapshot(&self) -> Result<MemorySnapshot, MemoryError> {
        let mut names = self.files.list()?;
        names.sort();
        let mut entries = Vec::new();
        let mut warnings = Vec::new();
        for name in names {
            if name == INDEX_FILE || name.starts_with('.') {
                continue;
            }
            let Some(id) = name.strip_suffix(".md") else {
                continue;
            };
            if !valid_id(id) {
                warnings.push(format!("{name}: skipped, not a valid memory id"));
                continue;
            }
            let Some(text) = self.files.read(&name)? else {
                continue;
            };
            match MemoryEntry::from_markdown(id, &text) {
                Ok(e) => entries.push(e),
                Err(why) => warnings.push(format!("{name}: skipped, {why}")),
            }
        }
        let index = MemoryIndex::parse(&self.files.read(INDEX_FILE)?.unwrap_or_default());
        let mut snap = MemorySnapshot::new(entries, index);
        for id in &snap.index.active {
            if snap.get(id).is_none() {
                warnings.push(format!("{INDEX_FILE}: links {id}.md, which was not read"));
            }
        }
        snap.warnings = warnings;
        Ok(snap)
    }

    fn put(&mut self, entry: &MemoryEntry, active: bool) -> Result<(), MemoryError> {
        Self::check(&entry.id)?;
        self.files.write(&entry.file_name(), &entry.to_markdown())?;
        if active {
            self.link(entry)
        } else {
            self.unlink(&entry.id)
        }
    }

    fn set_active(&mut self, id: &str, active: bool) -> Result<(), MemoryError> {
        Self::check(id)?;
        if !active {
            return self.unlink(id);
        }
        let text = self
            .files
            .read(&format!("{id}.md"))?
            .ok_or_else(|| MemoryError::NotFound(id.to_owned()))?;
        let entry =
            MemoryEntry::from_markdown(id, &text).map_err(|reason| MemoryError::Unreadable {
                id: id.to_owned(),
                reason,
            })?;
        self.link(&entry)
    }

    fn remove(&mut self, id: &str) -> Result<bool, MemoryError> {
        Self::check(id)?;
        self.unlink(id)?;
        self.files.remove(&format!("{id}.md"))
    }
}
