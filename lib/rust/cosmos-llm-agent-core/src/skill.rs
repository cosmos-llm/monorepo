//! Skills (1105): `SKILL.md` folders found under several roots.
//!
//! A skill is a folder holding a `SKILL.md` (frontmatter plus a markdown
//! body) and any side files it refers to (`references/api.md`,
//! `scripts/check.sh`). Three IRs carry them:
//!
//! - [`SkillRegistry`]: where to look. Ordered [`SkillRoot`]s and rename
//!   aliases. Plain data, so it loads from `.trongo` or JSON.
//! - [`SkillSpec`]: one loaded skill, with its side files and pre-flight
//!   reads worked out at load time.
//! - [`SkillSet`]: what [`SkillRegistry::load`] found. The one value that
//!   feeds both the prompt index ([`SkillSet::lower`]) and the `load_skill`
//!   tool ([`load_skill_tool`]), so the two cannot disagree: the tool takes
//!   the set, never a path.
//!
//! ```text
//! <repo>/.cosmos/skills/review/SKILL.md     -> review (project, wins)
//! ~/.config/cosmos/skills/review/SKILL.md   -> shadowed
//! <builtin>/skills/deck/SKILL.md            -> deck   (builtin)
//! ```
//!
//! **Shadowing.** Roots are searched in order and the first skill with an id
//! claims it; later ones are recorded in [`SkillSet::shadowed`]. A skill
//! marked `hidden: true` is skipped *before* it claims its id, so hiding a
//! skill in one root never deletes the same-named skill in a later root.
//!
//! **Aliases.** [`SkillSet::resolve`] follows one alias hop (old id to new
//! id) and reports a [`Deprecation`], so saved references keep working after
//! a rename. Aliases come from the registry and from a skill's own
//! `aliases:` frontmatter; the registry wins a conflict.
//!
//! **Path preamble and pre-flight.** A skill with side files is lowered with
//! a preamble naming its folder (relative to the workspace, with the absolute
//! path as a fallback) and the side files. Its `preflight` reads come from
//! frontmatter when it sets the key, otherwise from the side files its body
//! names, and render as one line at the top.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use cosmos_llm_context::{
    BodyRef, Catalog, CatalogEntry, InlineBodies, PromptSection, RunProfile, SectionKind,
};
use cosmos_llm_tool::{ParameterType, ToolDefinition};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::config::LoadOptions;
use crate::defs::{listify, parse_frontmatter, read_text};
use crate::error::{CoreError, Result};

/// The name of the tool that reads a skill.
pub const LOAD_SKILL_TOOL: &str = "load_skill";

/// The file that makes a folder a skill.
pub const SKILL_FILE: &str = "SKILL.md";

/// The catalog name (and section label) of the skill index.
pub const SKILL_CATALOG: &str = "skills";

/// Most side files listed for one skill.
const MAX_SIDE_FILES: usize = 200;

/// Most bytes `load_skill` returns for one side file.
const MAX_SIDE_FILE_BYTES: usize = 256 * 1024;

/// Deepest a side file may sit under its skill folder.
const MAX_DEPTH: usize = 4;

/// Where a root's skills come from. Only informational: precedence is the
/// order of [`SkillRegistry::roots`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum SkillOrigin {
    /// `<repo>/.cosmos/skills`
    Project,
    /// `~/.config/cosmos/skills`
    User,
    /// Shipped with the host application.
    Builtin,
}

/// A directory whose subfolders are skills.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct SkillRoot {
    /// The directory.
    pub path: PathBuf,
    /// Where it comes from.
    pub origin: SkillOrigin,
}

impl SkillRoot {
    /// A root.
    pub fn new(path: impl Into<PathBuf>, origin: SkillOrigin) -> Self {
        Self {
            path: path.into(),
            origin,
        }
    }
}

/// Where to look for skills, and what old ids forward to.
///
/// # Examples
///
/// ```rust
/// use cosmos_llm_agent_core::{SkillOrigin, SkillRegistry};
///
/// let reg = SkillRegistry::new()
///     .with_root("/repo/.cosmos/skills", SkillOrigin::Project)
///     .with_root("/opt/app/skills", SkillOrigin::Builtin)
///     .with_alias("slides", "deck");
/// assert_eq!(reg.roots.len(), 2);
/// ```
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct SkillRegistry {
    /// Searched in order; the first skill with an id wins.
    #[serde(default)]
    pub roots: Vec<SkillRoot>,
    /// Deprecated id to current id. Followed one hop.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub aliases: BTreeMap<String, String>,
}

impl SkillRegistry {
    /// No roots, no aliases.
    pub fn new() -> Self {
        Self::default()
    }

    /// The project's `skills/` directory, then the user's. Append builtin
    /// roots with [`SkillRegistry::with_root`].
    pub fn standard(opts: &LoadOptions) -> Self {
        let mut reg = Self::new().with_root(
            opts.resolved_project_dir().join("skills"),
            SkillOrigin::Project,
        );
        if let Some(u) = opts.resolved_user_dir() {
            reg = reg.with_root(u.join("skills"), SkillOrigin::User);
        }
        reg
    }

    /// Appends a root, searched after the ones before it.
    #[must_use]
    pub fn with_root(mut self, path: impl Into<PathBuf>, origin: SkillOrigin) -> Self {
        self.roots.push(SkillRoot::new(path, origin));
        self
    }

    /// Forwards the deprecated id `from` to `to`.
    #[must_use]
    pub fn with_alias(mut self, from: impl Into<String>, to: impl Into<String>) -> Self {
        self.aliases.insert(from.into(), to.into());
        self
    }

    /// Loads every root. A missing root is skipped silently; a skill that
    /// fails to load is a warning. `workspace` is what skill folders are
    /// shown relative to.
    pub fn load(&self, workspace: Option<&Path>) -> LoadedSkills {
        let mut set = SkillSet::new();
        set.workspace = workspace.map(Path::to_path_buf);
        let mut warnings = Vec::new();
        for root in &self.roots {
            for dir in skill_dirs(&root.path) {
                let id = dir
                    .file_name()
                    .and_then(|n| n.to_str())
                    .unwrap_or_default()
                    .to_owned();
                let file = dir.join(SKILL_FILE);
                let loaded = read_text(&file).and_then(|text| {
                    SkillSpec::from_markdown(&id, &dir, root.origin, &text, scan_side_files(&dir))
                });
                match loaded {
                    // Hidden skills never claim their id.
                    Ok(spec) if spec.hidden => {}
                    Ok(spec) => {
                        set.insert(spec);
                    }
                    Err(e) => warnings.push(format!("{}: {e}", file.display())),
                }
            }
        }
        // Frontmatter aliases first, so the registry's win.
        let mut aliases = BTreeMap::new();
        for s in &set.skills {
            for a in &s.aliases {
                aliases.insert(a.clone(), s.id.clone());
            }
        }
        aliases.extend(self.aliases.clone());
        for (from, to) in aliases {
            if set.get(&from).is_some() {
                warnings.push(format!(
                    "skill alias {from:?} -> {to:?} ignored: a skill named {from:?} exists"
                ));
            } else {
                set.aliases.insert(from, to);
            }
        }
        LoadedSkills { set, warnings }
    }
}

/// What [`SkillRegistry::load`] returns.
#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub struct LoadedSkills {
    /// The skills found.
    pub set: SkillSet,
    /// Skill files that did not load, and ignored aliases.
    pub warnings: Vec<String>,
}

/// One skill: the IR a `SKILL.md` lowers into.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct SkillSpec {
    /// The id the model loads it by: the folder name.
    pub id: String,
    /// One line for the index.
    pub description: String,
    /// The markdown body.
    pub body: String,
    /// The root it came from.
    pub origin: SkillOrigin,
    /// The skill's folder.
    pub root: PathBuf,
    /// Files in the folder other than `SKILL.md`, relative to it, `/`
    /// separated and sorted. Computed at load time.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub side_files: Vec<String>,
    /// Files to read before any other tool call, relative to the folder.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub preflight: Vec<String>,
    /// Old ids that forward to this one.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub aliases: Vec<String>,
    /// Tools the skill expects. Carried for frontends; the policy decides.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub allowed_tools: Vec<String>,
    /// Skipped at load, without claiming the id.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub hidden: bool,
}

/// The frontmatter keys a `SKILL.md` may set. Unknown keys (`license`,
/// `metadata`, ...) are ignored.
#[derive(Deserialize, Default)]
#[serde(default)]
struct Front {
    description: String,
    preflight: Option<Vec<String>>,
    aliases: Vec<String>,
    allowed_tools: Vec<String>,
    hidden: bool,
}

impl SkillSpec {
    /// A skill with an id, a description and a body; no folder contents.
    pub fn new(
        id: impl Into<String>,
        description: impl Into<String>,
        body: impl Into<String>,
    ) -> Self {
        Self {
            id: id.into(),
            description: description.into(),
            body: body.into(),
            origin: SkillOrigin::Builtin,
            root: PathBuf::new(),
            side_files: Vec::new(),
            preflight: Vec::new(),
            aliases: Vec::new(),
            allowed_tools: Vec::new(),
            hidden: false,
        }
    }

    /// Lowers a `SKILL.md` in folder `root`, whose `side_files` the caller
    /// has listed. `preflight` is the frontmatter's when it sets the key (an
    /// empty value turns it off), else every side file the body names.
    ///
    /// # Errors
    ///
    /// [`CoreError::Config`] when the frontmatter does not match or the
    /// description is empty.
    pub fn from_markdown(
        id: &str,
        root: &Path,
        origin: SkillOrigin,
        text: &str,
        side_files: Vec<String>,
    ) -> Result<Self> {
        let (mut map, body) = parse_frontmatter(text);
        for key in ["preflight", "aliases", "allowed_tools"] {
            listify(&mut map, key);
        }
        let front: Front = serde_json::from_value(Value::Object(map))
            .map_err(|e| CoreError::Config(format!("frontmatter does not match a skill: {e}")))?;
        let description = front.description.trim().to_owned();
        if description.is_empty() && !front.hidden {
            return Err(CoreError::Config(
                "a skill needs a `description` in its frontmatter".to_owned(),
            ));
        }
        let mut spec = Self::new(id, description, body);
        spec.origin = origin;
        spec.root = root.to_path_buf();
        spec.aliases = front.aliases;
        spec.allowed_tools = front.allowed_tools;
        spec.hidden = front.hidden;
        spec.side_files = side_files;
        spec.preflight = match front.preflight {
            Some(p) => p,
            None => spec.named_side_files(),
        };
        Ok(spec)
    }

    /// Sets the side files and, when `preflight` is empty, derives it: every
    /// side file the body names, in side-file order.
    #[must_use]
    pub fn with_side_files(mut self, side_files: Vec<String>) -> Self {
        self.side_files = side_files;
        if self.preflight.is_empty() {
            self.preflight = self.named_side_files();
        }
        self
    }

    /// Sets the pre-flight reads.
    #[must_use]
    pub fn with_preflight(mut self, preflight: Vec<String>) -> Self {
        self.preflight = preflight;
        self
    }

    fn named_side_files(&self) -> Vec<String> {
        self.side_files
            .iter()
            .filter(|f| names_file(&self.body, f))
            .cloned()
            .collect()
    }

    /// Sets the folder.
    #[must_use]
    pub fn with_root(mut self, root: impl Into<PathBuf>, origin: SkillOrigin) -> Self {
        self.root = root.into();
        self.origin = origin;
        self
    }

    /// The folder as shown to the model: relative to `workspace` when inside
    /// it, else absolute.
    fn shown_root(&self, workspace: Option<&Path>) -> String {
        workspace
            .and_then(|w| self.root.strip_prefix(w).ok())
            .filter(|rel| !rel.as_os_str().is_empty())
            .unwrap_or(&self.root)
            .display()
            .to_string()
    }

    /// The pre-flight line, or `None` when there is nothing to read first.
    pub fn preflight_line(&self, workspace: Option<&Path>) -> Option<String> {
        if self.preflight.is_empty() {
            return None;
        }
        let root = self.shown_root(workspace);
        let paths: Vec<String> = self
            .preflight
            .iter()
            .map(|f| format!("{root}/{f}"))
            .collect();
        Some(format!(
            "Pre-flight (do this before any other tool): Read {}.",
            paths.join(", ")
        ))
    }

    /// The path preamble, or `None` when the folder has no side files.
    pub fn preamble(&self, workspace: Option<&Path>) -> Option<String> {
        if self.side_files.is_empty() {
            return None;
        }
        let shown = self.shown_root(workspace);
        let root = if shown == self.root.display().to_string() {
            format!("Skill folder: {shown}")
        } else {
            format!("Skill folder: {shown} (absolute: {})", self.root.display())
        };
        Some(format!(
            "{root}. Paths in this skill are relative to it.\nKnown side files: {}",
            self.side_files.join(", ")
        ))
    }

    /// The text the model sees: the pre-flight line, the preamble, then the
    /// body.
    ///
    /// # Examples
    ///
    /// ```rust
    /// use cosmos_llm_agent_core::{SkillOrigin, SkillSpec};
    ///
    /// let s = SkillSpec::new("api", "Call the API", "Read references/api.md first.")
    ///     .with_root("/repo/skills/api", SkillOrigin::Project)
    ///     .with_side_files(vec!["references/api.md".into()]);
    /// let text = s.lowered(Some("/repo".as_ref()));
    /// assert!(text.starts_with(
    ///     "Pre-flight (do this before any other tool): Read skills/api/references/api.md."
    /// ));
    /// ```
    pub fn lowered(&self, workspace: Option<&Path>) -> String {
        let head: Vec<String> = self
            .preflight_line(workspace)
            .into_iter()
            .chain(self.preamble(workspace))
            .collect();
        if head.is_empty() {
            self.body.clone()
        } else {
            format!("{}\n\n{}", head.join("\n"), self.body)
        }
    }

    /// The skill in use as a [`SectionKind::Skill`] section, labelled with
    /// its id.
    pub fn to_section(&self, workspace: Option<&Path>) -> PromptSection {
        let mut s = PromptSection::text(SectionKind::Skill, self.lowered(workspace))
            .with_label(self.id.clone());
        if !self.root.as_os_str().is_empty() {
            s = s.with_source(self.root.join(SKILL_FILE));
        }
        s
    }
}

/// Whether `body` names `file` as a whole path: not as the tail of a longer
/// name (`data.md` does not name `a.md`).
fn names_file(body: &str, file: &str) -> bool {
    let before_ok = |c: char| !(c.is_alphanumeric() || matches!(c, '-' | '_' | '.'));
    let after_ok = |c: char| !(c.is_alphanumeric() || matches!(c, '-' | '_' | '/'));
    body.match_indices(file).any(|(i, _)| {
        body[..i].chars().next_back().map_or(true, before_ok)
            && body[i + file.len()..].chars().next().map_or(true, after_ok)
    })
}

/// Subfolders of `root` that hold a `SKILL.md`, sorted. Hidden folders are
/// skipped.
fn skill_dirs(root: &Path) -> Vec<PathBuf> {
    let Ok(rd) = std::fs::read_dir(root) else {
        return Vec::new();
    };
    let mut out: Vec<PathBuf> = rd
        .flatten()
        .filter(|e| !e.file_name().to_string_lossy().starts_with('.'))
        .filter(|e| e.file_type().is_ok_and(|t| t.is_dir()))
        .map(|e| e.path())
        .filter(|p| p.join(SKILL_FILE).is_file())
        .collect();
    out.sort();
    out
}

/// Regular files under `dir` other than its `SKILL.md`, relative, sorted.
/// Hidden entries and symlinks are skipped, so nothing listed leaves the
/// folder.
fn scan_side_files(dir: &Path) -> Vec<String> {
    fn walk(dir: &Path, prefix: &str, depth: usize, out: &mut Vec<String>) {
        let Ok(rd) = std::fs::read_dir(dir) else {
            return;
        };
        for e in rd.flatten() {
            let name = e.file_name().to_string_lossy().into_owned();
            if name.starts_with('.') {
                continue;
            }
            let Ok(ft) = e.file_type() else { continue };
            let rel = if prefix.is_empty() {
                name.clone()
            } else {
                format!("{prefix}/{name}")
            };
            if ft.is_dir() && depth < MAX_DEPTH {
                walk(&e.path(), &rel, depth + 1, out);
            } else if ft.is_file() && !(depth == 0 && name == SKILL_FILE) {
                out.push(rel);
            }
        }
    }
    let mut out = Vec::new();
    walk(dir, "", 0, &mut out);
    out.sort();
    out.truncate(MAX_SIDE_FILES);
    out
}

/// A skill that lost its id to one in an earlier root.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct ShadowedSkill {
    /// The id.
    pub id: String,
    /// The folder that lost.
    pub path: PathBuf,
    /// Its origin.
    pub origin: SkillOrigin,
    /// The origin of the skill that won.
    pub by: SkillOrigin,
}

/// A deprecated id that [`SkillSet::resolve`] forwarded.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Deprecation {
    /// The id asked for.
    pub from: String,
    /// The id it forwards to.
    pub to: String,
}

impl std::fmt::Display for Deprecation {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "skill {:?} was renamed to {:?}; use the new id",
            self.from, self.to
        )
    }
}

/// A skill found by [`SkillSet::resolve`].
#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub struct Resolved<'a> {
    /// The skill.
    pub skill: &'a SkillSpec,
    /// Set when the id asked for was an alias.
    pub deprecated: Option<Deprecation>,
}

/// An id or file [`SkillSet`] cannot return.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[non_exhaustive]
pub enum SkillError {
    /// No skill or alias has this id.
    #[error("no skill {id:?}; valid ids: {}", valid.join(", "))]
    Unknown {
        /// The id asked for.
        id: String,
        /// Every skill id.
        valid: Vec<String>,
    },
    /// An alias points at an id that is not a skill (aliases are followed
    /// one hop only).
    #[error("skill alias {from:?} points at {to:?}, which is not a skill")]
    DanglingAlias {
        /// The alias.
        from: String,
        /// Its target.
        to: String,
    },
    /// The file is not one of the skill's side files.
    #[error("skill {skill:?} has no file {file:?}; its files: {}", valid.join(", "))]
    UnknownFile {
        /// The skill.
        skill: String,
        /// The file asked for.
        file: String,
        /// The skill's side files.
        valid: Vec<String>,
    },
    /// The side file is listed but could not be read.
    #[error("skill {skill:?}: {file:?} could not be read: {reason}")]
    Unreadable {
        /// The skill.
        skill: String,
        /// The file.
        file: String,
        /// Why.
        reason: String,
    },
}

/// The skills a run offers. One instance feeds the prompt index and the
/// `load_skill` tool.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct SkillSet {
    /// The skills, sorted by id.
    #[serde(default)]
    pub skills: Vec<SkillSpec>,
    /// Deprecated id to current id.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub aliases: BTreeMap<String, String>,
    /// Skills that lost their id to an earlier root, in load order.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub shadowed: Vec<ShadowedSkill>,
    /// What skill folders are shown relative to.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub workspace: Option<PathBuf>,
}

impl SkillSet {
    /// An empty set.
    pub fn new() -> Self {
        Self::default()
    }

    /// Adds `spec` unless its id is taken, in which case it is recorded as
    /// shadowed. Returns whether it claimed the id.
    pub fn insert(&mut self, spec: SkillSpec) -> bool {
        match self.skills.binary_search_by(|s| s.id.cmp(&spec.id)) {
            Ok(i) => {
                self.shadowed.push(ShadowedSkill {
                    id: spec.id,
                    path: spec.root,
                    origin: spec.origin,
                    by: self.skills[i].origin,
                });
                false
            }
            Err(i) => {
                self.skills.insert(i, spec);
                true
            }
        }
    }

    /// Adds `spec` and returns the set.
    #[must_use]
    pub fn with_skill(mut self, spec: SkillSpec) -> Self {
        self.insert(spec);
        self
    }

    /// Forwards `from` to `to` and returns the set.
    #[must_use]
    pub fn with_alias(mut self, from: impl Into<String>, to: impl Into<String>) -> Self {
        self.aliases.insert(from.into(), to.into());
        self
    }

    /// The skill with exactly this id. Aliases are not followed.
    pub fn get(&self, id: &str) -> Option<&SkillSpec> {
        self.skills
            .binary_search_by(|s| s.id.as_str().cmp(id))
            .ok()
            .map(|i| &self.skills[i])
    }

    /// Every skill id, sorted.
    pub fn ids(&self) -> Vec<String> {
        self.skills.iter().map(|s| s.id.clone()).collect()
    }

    /// Whether there are no skills.
    pub fn is_empty(&self) -> bool {
        self.skills.is_empty()
    }

    /// The skill `id`, following one alias hop.
    ///
    /// # Errors
    ///
    /// [`SkillError::Unknown`] (listing the valid ids) or
    /// [`SkillError::DanglingAlias`].
    pub fn resolve(&self, id: &str) -> std::result::Result<Resolved<'_>, SkillError> {
        if let Some(skill) = self.get(id) {
            return Ok(Resolved {
                skill,
                deprecated: None,
            });
        }
        let Some(to) = self.aliases.get(id) else {
            return Err(SkillError::Unknown {
                id: id.to_owned(),
                valid: self.ids(),
            });
        };
        let skill = self.get(to).ok_or_else(|| SkillError::DanglingAlias {
            from: id.to_owned(),
            to: to.clone(),
        })?;
        Ok(Resolved {
            skill,
            deprecated: Some(Deprecation {
                from: id.to_owned(),
                to: to.clone(),
            }),
        })
    }

    /// Reads side file `file` of `skill`. Only listed side files are read,
    /// and only when they still resolve inside the skill folder. Text over
    /// 256 KiB is cut.
    ///
    /// # Errors
    ///
    /// [`SkillError::UnknownFile`] for a file not listed, and
    /// [`SkillError::Unreadable`] when it cannot be read.
    pub fn read_side_file(
        &self,
        skill: &SkillSpec,
        file: &str,
    ) -> std::result::Result<String, SkillError> {
        let file = file.trim_start_matches("./");
        if !skill.side_files.iter().any(|f| f == file) {
            return Err(SkillError::UnknownFile {
                skill: skill.id.clone(),
                file: file.to_owned(),
                valid: skill.side_files.clone(),
            });
        }
        let unreadable = |reason: String| SkillError::Unreadable {
            skill: skill.id.clone(),
            file: file.to_owned(),
            reason,
        };
        let root = skill
            .root
            .canonicalize()
            .map_err(|e| unreadable(e.to_string()))?;
        let path = root
            .join(file)
            .canonicalize()
            .map_err(|e| unreadable(e.to_string()))?;
        if !path.starts_with(&root) {
            return Err(unreadable("it resolves outside the skill folder".into()));
        }
        let bytes = std::fs::read(&path).map_err(|e| unreadable(e.to_string()))?;
        let mut text = String::from_utf8(bytes).map_err(|_| unreadable("not text".into()))?;
        if text.len() > MAX_SIDE_FILE_BYTES {
            let mut cut = MAX_SIDE_FILE_BYTES;
            while !text.is_char_boundary(cut) {
                cut -= 1;
            }
            text.truncate(cut);
            text.push_str("\n[truncated]");
        }
        Ok(text)
    }

    /// The set as a [`Catalog`] named [`SKILL_CATALOG`]: one entry per skill,
    /// labelled with its description, body inline (already lowered), and an
    /// instruction to call `load_skill`.
    pub fn catalog(&self) -> Catalog {
        let ws = self.workspace.as_deref();
        self.skills
            .iter()
            .fold(Catalog::new(SKILL_CATALOG), |c, s| {
                c.with_entry(CatalogEntry::new(
                    s.id.clone(),
                    s.description.clone(),
                    BodyRef::inline(s.lowered(ws)),
                ))
            })
            .with_fetch_hint(format!(
                "Before following a skill, call `{LOAD_SKILL_TOOL}` with its id to read it in \
                 full. Do not work from the description alone."
            ))
    }

    /// The prompt sections for a run: an index of ids and descriptions with
    /// tools, every lowered body inline without (see
    /// [`Catalog::lower`](cosmos_llm_context::Catalog::lower)). Empty for an
    /// empty set.
    pub fn lower(&self, profile: &RunProfile) -> Vec<PromptSection> {
        self.catalog()
            .lower(profile, &InlineBodies)
            .map(|l| l.sections)
            .unwrap_or_default()
    }
}

/// Creates the `load_skill` tool over `skills`.
///
/// The model passes `skill` (an id from the index; deprecated ids forward
/// with a `warning`) and optionally `file`, one of the skill's side files.
/// Without `file` it gets the lowered skill text; with it, the file. Ids and
/// files are checked against the set, so a path from the model is only read
/// when the loader already listed it.
///
/// # Examples
///
/// ```rust
/// use std::sync::Arc;
///
/// use cosmos_llm_agent_core::{load_skill_tool, SkillSet, SkillSpec};
/// use serde_json::json;
///
/// let set = SkillSet::new()
///     .with_skill(SkillSpec::new("deck", "Slide decks", "Use 16:9."))
///     .with_alias("slides", "deck");
/// let tool = load_skill_tool(Arc::new(set));
///
/// let out = tool.call(&json!({ "skill": "slides" })).unwrap();
/// assert_eq!(out["content"], "Use 16:9.");
/// assert!(out["warning"].as_str().unwrap().contains("renamed"));
/// ```
pub fn load_skill_tool(skills: Arc<SkillSet>) -> ToolDefinition {
    ToolDefinition::new(LOAD_SKILL_TOOL)
        .description(format!(
            "Read a skill's instructions in full, or one of its side files. Skills: {}. The \
             index in the system prompt says what each is for.",
            skills.ids().join(", ")
        ))
        .param(
            "skill",
            ParameterType::String,
            true,
            "The skill id, as listed in the index",
        )
        .param(
            "file",
            ParameterType::String,
            false,
            "A side file of the skill, relative to its folder. Omit for the instructions.",
        )
        .read_only(true)
        .idempotent(true)
        .handler(move |params| {
            let id = params["skill"].as_str().ok_or("skill must be a string")?;
            let found = skills.resolve(id).map_err(|e| e.to_string())?;
            let skill = found.skill;
            let mut out = json!({
                "skill": skill.id,
                "description": skill.description,
            });
            match params["file"].as_str().filter(|f| !f.is_empty()) {
                Some(file) => {
                    out["file"] = json!(file);
                    out["content"] = json!(skills
                        .read_side_file(skill, file)
                        .map_err(|e| e.to_string())?);
                }
                None => out["content"] = json!(skill.lowered(skills.workspace.as_deref())),
            }
            if let Some(d) = found.deprecated {
                out["warning"] = json!(d.to_string());
            }
            Ok(out)
        })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn names_file_matches_whole_paths_only() {
        assert!(names_file("See references/api.md.", "references/api.md"));
        assert!(names_file("`references/api.md`", "references/api.md"));
        assert!(names_file(
            "skills/x/references/api.md",
            "references/api.md"
        ));
        assert!(!names_file("see data.md", "a.md"));
        assert!(!names_file("references/api.md.bak", "references/api.md.b"));
        assert!(!names_file("references/api.mdx", "references/api.md"));
    }

    #[test]
    fn frontmatter_preflight_wins_even_when_empty() {
        let s = SkillSpec::from_markdown(
            "x",
            Path::new("/s/x"),
            SkillOrigin::User,
            "---\ndescription: X\npreflight:\n---\nRead notes.md.\n",
            vec!["notes.md".into()],
        )
        .unwrap();
        assert!(s.preflight.is_empty());
        let s = SkillSpec::from_markdown(
            "x",
            Path::new("/s/x"),
            SkillOrigin::User,
            "---\ndescription: X\n---\nRead notes.md.\n",
            vec!["notes.md".into(), "other.md".into()],
        )
        .unwrap();
        assert_eq!(s.preflight, ["notes.md"]);
    }

    #[test]
    fn description_is_required() {
        let err = SkillSpec::from_markdown("x", Path::new("/x"), SkillOrigin::User, "body", vec![])
            .unwrap_err();
        assert!(err.to_string().contains("description"));
    }

    #[test]
    fn preamble_falls_back_to_the_absolute_path() {
        let s = SkillSpec::new("x", "X", "Body.")
            .with_root("/elsewhere/x", SkillOrigin::Builtin)
            .with_side_files(vec!["a.md".into()]);
        assert_eq!(
            s.lowered(Some(Path::new("/repo"))),
            "Skill folder: /elsewhere/x. Paths in this skill are relative to it.\n\
             Known side files: a.md\n\nBody."
        );
        let s = s.with_root("/repo/skills/x", SkillOrigin::Project);
        assert!(s
            .lowered(Some(Path::new("/repo")))
            .starts_with("Skill folder: skills/x (absolute: /repo/skills/x)."));
        assert_eq!(
            SkillSpec::new("y", "Y", "Plain.").lowered(None),
            "Plain.",
            "no side files, no preamble"
        );
    }

    #[test]
    fn dangling_alias_is_an_error() {
        let set = SkillSet::new()
            .with_skill(SkillSpec::new("a", "A", "a"))
            .with_alias("old", "gone");
        assert_eq!(
            set.resolve("old").unwrap_err(),
            SkillError::DanglingAlias {
                from: "old".into(),
                to: "gone".into()
            }
        );
        assert_eq!(
            set.resolve("zzz").unwrap_err().to_string(),
            "no skill \"zzz\"; valid ids: a"
        );
    }
}
