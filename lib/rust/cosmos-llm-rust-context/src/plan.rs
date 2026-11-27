//! The prompt plan: the IR between the instruction/environment producers and
//! whatever renders the system prompt (doc 190).
//!
//! Producers do not emit text. They emit a [`PromptPlan`], an ordered list of
//! typed [`PromptSection`]s, and rendering to a string happens last. Caching,
//! token estimates and compaction all read the plan, where the section
//! boundaries are still visible.
//!
//! Two passes run before rendering, both `PromptPlan -> PromptPlan`:
//!
//! - [`PromptPlan::for_profile`] drops the sections whose
//!   [`ProfilePredicate`] does not hold for the run's [`RunProfile`] (a
//!   text-only run gets no tool guidance, say).
//! - [`PromptPlan::ordered`] sorts the sections into cache order: every
//!   [`Position::Head`] section, then the [`Stability`] tiers from most to
//!   least stable, then every [`Position::Tail`] section. The sort is stable,
//!   so insertion order is kept within a tier.
//!
//! [`PromptPlan::prepare`] runs both.

use std::collections::BTreeSet;
use std::path::PathBuf;

use serde::{Deserialize, Serialize};

use crate::environment::EnvironmentFacts;
use crate::instructions::Instructions;

/// What a section is for.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum SectionKind {
    /// The base agent prompt.
    Base,
    /// How to use the available tools.
    ToolGuidance,
    /// Project and user instructions (`AGENTS.md` and friends).
    Instructions,
    /// Facts about the working environment.
    Environment,
    /// A short note injected mid-session.
    Reminder,
    /// Remembered facts about the user or project.
    Memory,
    /// The body of a skill in use.
    Skill,
    /// A resolved set of rule fragments.
    RulePack,
    /// An index of fetchable catalog entries.
    CatalogIndex,
    /// The current mode (ask, plan, agent, ...).
    Mode,
    /// A rule that overrides the sections after it. Placed at the head by
    /// default, above what it overrides.
    Override,
}

/// How often a section's text changes, which drives where cache breakpoints go.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum Stability {
    /// Fixed for a given build and toolset.
    Static,
    /// Stable within a session.
    Session,
    /// Stable within one conversation, but not across the conversations of
    /// a session.
    Conversation,
    /// May change every turn.
    Turn,
}

/// Where a section sits relative to the stability tiers.
///
/// Authority goes by position: an override must sit above the rules it
/// overrides, and the most binding rules go last.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum Position {
    /// Above every tier. Not allowed with [`Stability::Turn`], which would
    /// break the cache on every turn.
    Head,
    /// In its stability tier.
    #[default]
    Normal,
    /// Below every tier.
    Tail,
}

impl Position {
    fn is_normal(&self) -> bool {
        *self == Position::Normal
    }
}

/// What a run can do, which decides the sections it gets.
///
/// # Examples
///
/// ```rust
/// use cosmos_llm_context::{ProfilePredicate, RunProfile};
///
/// let ask = RunProfile::text_only().with_mode("ask");
/// assert!(!ProfilePredicate::Tools.holds(&ask));
/// assert!(ProfilePredicate::mode("ask").holds(&ask));
/// ```
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct RunProfile {
    /// Whether the model is offered tools.
    pub tools: bool,
    /// The run mode (`"ask"`, `"plan"`, `"agent"`, ...), if any.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mode: Option<String>,
    /// Output modalities the run accepts (`"text"`, `"image"`, ...).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub modalities: Vec<String>,
    /// Intent signals latched for the conversation (see
    /// [`crate::SignalLatch`]).
    #[serde(default, skip_serializing_if = "BTreeSet::is_empty")]
    pub signals: BTreeSet<String>,
}

impl RunProfile {
    /// A run with tools.
    pub fn with_tools() -> Self {
        Self {
            tools: true,
            mode: None,
            modalities: Vec::new(),
            signals: BTreeSet::new(),
        }
    }

    /// A run without tools.
    pub fn text_only() -> Self {
        Self {
            tools: false,
            ..Self::with_tools()
        }
    }

    /// Sets the mode.
    pub fn with_mode(mut self, mode: impl Into<String>) -> Self {
        self.mode = Some(mode.into());
        self
    }

    /// Adds an output modality.
    pub fn with_modality(mut self, modality: impl Into<String>) -> Self {
        self.modalities.push(modality.into());
        self
    }

    /// Adds a fired intent signal.
    pub fn with_signal(mut self, signal: impl Into<String>) -> Self {
        self.signals.insert(signal.into());
        self
    }

    /// Adds fired intent signals, such as a [`crate::SignalLatch`]'s
    /// `fired` set.
    pub fn with_signals<I, S>(mut self, signals: I) -> Self
    where
        I: IntoIterator<Item = S>,
        S: Into<String>,
    {
        self.signals.extend(signals.into_iter().map(Into::into));
        self
    }
}

/// A condition on the [`RunProfile`] that a section needs to be included.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ProfilePredicate {
    /// Every run.
    #[default]
    Always,
    /// Runs with tools.
    Tools,
    /// Runs without tools.
    NoTools,
    /// Runs in this mode.
    Mode {
        /// The mode.
        mode: String,
    },
    /// Runs that accept this output modality.
    Modality {
        /// The modality.
        modality: String,
    },
    /// Runs in a conversation where this intent signal has fired.
    Signal {
        /// The signal's name.
        name: String,
    },
    /// Every predicate holds.
    All {
        /// The predicates.
        of: Vec<ProfilePredicate>,
    },
    /// At least one predicate holds.
    Any {
        /// The predicates.
        of: Vec<ProfilePredicate>,
    },
    /// The predicate does not hold.
    Not {
        /// The predicate.
        of: Box<ProfilePredicate>,
    },
}

impl ProfilePredicate {
    /// Runs in `mode`.
    pub fn mode(mode: impl Into<String>) -> Self {
        Self::Mode { mode: mode.into() }
    }

    /// Runs that accept `modality`.
    pub fn modality(modality: impl Into<String>) -> Self {
        Self::Modality {
            modality: modality.into(),
        }
    }

    /// Runs where intent signal `name` has fired.
    pub fn signal(name: impl Into<String>) -> Self {
        Self::Signal { name: name.into() }
    }

    /// The negation of `p`.
    pub fn negate(p: ProfilePredicate) -> Self {
        Self::Not { of: Box::new(p) }
    }

    /// Whether the predicate holds for `profile`.
    pub fn holds(&self, profile: &RunProfile) -> bool {
        match self {
            Self::Always => true,
            Self::Tools => profile.tools,
            Self::NoTools => !profile.tools,
            Self::Mode { mode } => profile.mode.as_deref() == Some(mode.as_str()),
            Self::Modality { modality } => profile.modalities.iter().any(|m| m == modality),
            Self::Signal { name } => profile.signals.contains(name),
            Self::All { of } => of.iter().all(|p| p.holds(profile)),
            Self::Any { of } => of.iter().any(|p| p.holds(profile)),
            Self::Not { of } => !of.holds(profile),
        }
    }

    fn is_always(&self) -> bool {
        *self == Self::Always
    }
}

/// A plan that cannot be ordered.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[non_exhaustive]
pub enum PlanError {
    /// A [`Position::Head`] section has [`Stability::Turn`]: it would sit in
    /// front of the cached prefix and change it every turn.
    #[error("section {index} ({kind:?}) is at the head but changes every turn")]
    TurnStableHead {
        /// The section's index in the plan.
        index: usize,
        /// Its kind.
        kind: SectionKind,
    },
}

/// A request that the provider cache the prompt up to and including a section.
///
/// A local stand-in until the client crate's cache hint (doc 030) lands; the
/// serde shape is the same tagged form.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum CacheHint {
    /// A short-lived cache breakpoint.
    Ephemeral,
}

/// One piece of a section's content.
///
/// Prompt text only needs text today; the tag leaves room for more (images in
/// instructions, say) without breaking the shape.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum PromptBlock {
    /// Plain text.
    Text {
        /// The text.
        text: String,
    },
}

impl PromptBlock {
    /// A text block.
    pub fn text(text: impl Into<String>) -> Self {
        Self::Text { text: text.into() }
    }
}

/// A typed, ordered piece of the system prompt.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct PromptSection {
    /// What the section is for.
    pub kind: SectionKind,
    /// Where it came from, for `/context` and debugging.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source: Option<PathBuf>,
    /// A stable name that tells sections of the same kind apart in digests
    /// and drift reports. Falls back to `source` when unset.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    /// The content.
    pub content: Vec<PromptBlock>,
    /// Cache breakpoint after this section, if any.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cache: Option<CacheHint>,
    /// How often the section changes.
    pub stability: Stability,
    /// One sentence saying who wins a conflict with other sections. Rendered
    /// as the section's first line, so the rule travels with the section.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub precedence: Option<String>,
    /// Head, tail, or in its tier.
    #[serde(default, skip_serializing_if = "Position::is_normal")]
    pub position: Position,
    /// The runs that get this section.
    #[serde(default, skip_serializing_if = "ProfilePredicate::is_always")]
    pub requires: ProfilePredicate,
}

impl PromptSection {
    /// A one-block text section with the defaults for `kind`.
    ///
    /// | Kind | Stability | Position | Requires |
    /// |---|---|---|---|
    /// | `base`, `rule_pack` | static | normal | always |
    /// | `tool_guidance` | static | normal | tools |
    /// | `override` | static | head | always |
    /// | `instructions`, `environment`, `memory`, `skill`, `catalog_index` | session | normal | always |
    /// | `mode` | conversation | normal | always |
    /// | `reminder` | turn | normal | always |
    ///
    /// # Examples
    ///
    /// ```rust
    /// use cosmos_llm_context::{PromptSection, SectionKind};
    ///
    /// let s = PromptSection::text(SectionKind::Base, "You are a coding agent.");
    /// assert_eq!(s.rendered(), "You are a coding agent.");
    /// ```
    pub fn text(kind: SectionKind, text: impl Into<String>) -> Self {
        let stability = match kind {
            SectionKind::Base
            | SectionKind::ToolGuidance
            | SectionKind::RulePack
            | SectionKind::Override => Stability::Static,
            SectionKind::Instructions
            | SectionKind::Environment
            | SectionKind::Memory
            | SectionKind::Skill
            | SectionKind::CatalogIndex => Stability::Session,
            SectionKind::Mode => Stability::Conversation,
            SectionKind::Reminder => Stability::Turn,
        };
        let position = match kind {
            SectionKind::Override => Position::Head,
            _ => Position::Normal,
        };
        let requires = match kind {
            SectionKind::ToolGuidance => ProfilePredicate::Tools,
            _ => ProfilePredicate::Always,
        };
        Self {
            kind,
            source: None,
            label: None,
            content: vec![PromptBlock::text(text)],
            cache: None,
            stability,
            precedence: None,
            position,
            requires,
        }
    }

    /// Sets the source path.
    pub fn with_source(mut self, source: impl Into<PathBuf>) -> Self {
        self.source = Some(source.into());
        self
    }

    /// Sets the label.
    pub fn with_label(mut self, label: impl Into<String>) -> Self {
        self.label = Some(label.into());
        self
    }

    /// Sets the cache hint.
    pub fn with_cache(mut self, cache: CacheHint) -> Self {
        self.cache = Some(cache);
        self
    }

    /// Sets the stability.
    pub fn with_stability(mut self, stability: Stability) -> Self {
        self.stability = stability;
        self
    }

    /// Sets the precedence sentence.
    pub fn with_precedence(mut self, precedence: impl Into<String>) -> Self {
        self.precedence = Some(precedence.into());
        self
    }

    /// Sets the position.
    pub fn with_position(mut self, position: Position) -> Self {
        self.position = position;
        self
    }

    /// Sets the profile predicate.
    pub fn with_requires(mut self, requires: ProfilePredicate) -> Self {
        self.requires = requires;
        self
    }

    /// The section's text: the precedence sentence, if any, then the blocks,
    /// joined by newlines.
    ///
    /// # Examples
    ///
    /// ```rust
    /// use cosmos_llm_context::{PromptSection, SectionKind};
    ///
    /// let s = PromptSection::text(SectionKind::Skill, "Use tokens.")
    ///     .with_precedence("Project instructions win over this skill.");
    /// assert_eq!(s.rendered(), "Project instructions win over this skill.\nUse tokens.");
    /// ```
    pub fn rendered(&self) -> String {
        self.precedence
            .iter()
            .map(String::as_str)
            .chain(self.content.iter().map(|b| match b {
                PromptBlock::Text { text } => text.as_str(),
            }))
            .collect::<Vec<_>>()
            .join("\n")
    }

    /// Sort key for [`PromptPlan::ordered`]: position, then stability.
    fn order_key(&self) -> (Position, Stability) {
        (self.position, self.stability)
    }
}

/// An ordered list of sections: the system prompt before it is text.
///
/// # Examples
///
/// ```rust
/// use cosmos_llm_context::{PromptPlan, PromptSection, SectionKind};
///
/// let plan = PromptPlan::new()
///     .with_section(PromptSection::text(SectionKind::Base, "Base."))
///     .with_section(PromptSection::text(SectionKind::Environment, "cwd: /x"));
/// assert_eq!(plan.render(), "Base.\n\ncwd: /x");
/// ```
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct PromptPlan {
    /// The sections, in prompt order.
    pub sections: Vec<PromptSection>,
}

impl PromptPlan {
    /// An empty plan.
    pub fn new() -> Self {
        Self::default()
    }

    /// Appends a section.
    pub fn with_section(mut self, section: PromptSection) -> Self {
        self.sections.push(section);
        self
    }

    /// Appends a section in place.
    pub fn push(&mut self, section: PromptSection) {
        self.sections.push(section);
    }

    /// Builds the default plan: base prompt, tool guidance, instructions,
    /// then the environment.
    ///
    /// The last instructions section carries the cache breakpoint, so the
    /// environment, which changes more often, sits after the cached prefix.
    /// Empty `base`/`tool_guidance` are left out.
    ///
    /// # Examples
    ///
    /// ```rust
    /// use cosmos_llm_context::{Instructions, PromptPlan, SectionKind};
    ///
    /// let plan = PromptPlan::assemble("Base.", "", &Instructions::default(), None);
    /// assert_eq!(plan.sections.len(), 1);
    /// assert_eq!(plan.sections[0].kind, SectionKind::Base);
    /// ```
    pub fn assemble(
        base: &str,
        tool_guidance: &str,
        instructions: &Instructions,
        environment: Option<&EnvironmentFacts>,
    ) -> Self {
        let mut plan = Self::new();
        if !base.trim().is_empty() {
            plan.push(PromptSection::text(SectionKind::Base, base));
        }
        if !tool_guidance.trim().is_empty() {
            plan.push(PromptSection::text(
                SectionKind::ToolGuidance,
                tool_guidance,
            ));
        }
        plan.sections.extend(instructions.to_sections());
        if let Some(env) = environment {
            plan.push(PromptSection::text(SectionKind::Environment, env.render()));
        }
        plan
    }

    /// Keeps only the sections whose [`ProfilePredicate`] holds for
    /// `profile`. Order is unchanged.
    ///
    /// # Examples
    ///
    /// ```rust
    /// use cosmos_llm_context::{PromptPlan, PromptSection, RunProfile, SectionKind};
    ///
    /// let plan = PromptPlan::new()
    ///     .with_section(PromptSection::text(SectionKind::ToolGuidance, "Read first."))
    ///     .with_section(PromptSection::text(SectionKind::Memory, "Prefers tabs."));
    /// assert_eq!(plan.for_profile(&RunProfile::text_only()).render(), "Prefers tabs.");
    /// ```
    pub fn for_profile(&self, profile: &RunProfile) -> Self {
        Self {
            sections: self
                .sections
                .iter()
                .filter(|s| s.requires.holds(profile))
                .cloned()
                .collect(),
        }
    }

    /// Checks that the plan can be ordered: no [`Position::Head`] section has
    /// [`Stability::Turn`].
    ///
    /// # Errors
    ///
    /// [`PlanError::TurnStableHead`] for the first such section.
    pub fn validate(&self) -> Result<(), PlanError> {
        match self
            .sections
            .iter()
            .position(|s| s.position == Position::Head && s.stability == Stability::Turn)
        {
            Some(index) => Err(PlanError::TurnStableHead {
                index,
                kind: self.sections[index].kind,
            }),
            None => Ok(()),
        }
    }

    /// The plan in cache order: head sections, then the stability tiers
    /// (static, session, conversation, turn), then tail sections. Head and
    /// tail are sorted by stability too. The sort is stable, so insertion
    /// order is kept within a tier.
    ///
    /// # Errors
    ///
    /// As [`PromptPlan::validate`].
    ///
    /// # Examples
    ///
    /// ```rust
    /// use cosmos_llm_context::{PromptPlan, PromptSection, SectionKind};
    ///
    /// let plan = PromptPlan::new()
    ///     .with_section(PromptSection::text(SectionKind::Reminder, "turn"))
    ///     .with_section(PromptSection::text(SectionKind::Base, "static"))
    ///     .with_section(PromptSection::text(SectionKind::Override, "head"));
    /// assert_eq!(plan.ordered().unwrap().render(), "head\n\nstatic\n\nturn");
    /// ```
    pub fn ordered(&self) -> Result<Self, PlanError> {
        self.validate()?;
        let mut sections = self.sections.clone();
        sections.sort_by_key(PromptSection::order_key);
        Ok(Self { sections })
    }

    /// [`PromptPlan::for_profile`], then [`PromptPlan::ordered`]: the plan as
    /// it goes to the renderer.
    ///
    /// # Errors
    ///
    /// As [`PromptPlan::validate`], for the sections that remain.
    pub fn prepare(&self, profile: &RunProfile) -> Result<Self, PlanError> {
        self.for_profile(profile).ordered()
    }

    /// Renders the plan to text: section texts separated by blank lines, in
    /// the order they are stored. Run [`PromptPlan::prepare`] (or
    /// [`PromptPlan::ordered`]) first for cache order.
    pub fn render(&self) -> String {
        self.sections
            .iter()
            .map(PromptSection::rendered)
            .filter(|t| !t.is_empty())
            .collect::<Vec<_>>()
            .join("\n\n")
    }

    /// Indices of sections that end a cached prefix.
    pub fn cache_breakpoints(&self) -> Vec<usize> {
        self.sections
            .iter()
            .enumerate()
            .filter(|(_, s)| s.cache.is_some())
            .map(|(i, _)| i)
            .collect()
    }

    /// Rough size of the rendered plan in bytes, by section kind in order.
    /// Useful for `/context` before real token counts (doc 160) exist.
    pub fn section_sizes(&self) -> Vec<(SectionKind, usize)> {
        self.sections
            .iter()
            .map(|s| (s.kind, s.rendered().len()))
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn serde_shape_is_tagged_snake_case() {
        let plan = PromptPlan::new().with_section(
            PromptSection::text(SectionKind::ToolGuidance, "x").with_cache(CacheHint::Ephemeral),
        );
        let v = serde_json::to_value(&plan).unwrap();
        assert_eq!(v["sections"][0]["kind"], "tool_guidance");
        assert_eq!(v["sections"][0]["content"][0]["type"], "text");
        assert_eq!(v["sections"][0]["cache"]["type"], "ephemeral");
        assert_eq!(v["sections"][0]["stability"], "static");
        assert_eq!(serde_json::from_value::<PromptPlan>(v).unwrap(), plan);
    }

    #[test]
    fn render_skips_empty_sections() {
        let plan = PromptPlan::new()
            .with_section(PromptSection::text(SectionKind::Base, "a"))
            .with_section(PromptSection::text(SectionKind::Reminder, ""))
            .with_section(PromptSection::text(SectionKind::Base, "b"));
        assert_eq!(plan.render(), "a\n\nb");
    }

    fn texts(plan: &PromptPlan) -> Vec<String> {
        plan.sections.iter().map(PromptSection::rendered).collect()
    }

    #[test]
    fn ordered_sorts_by_stability_keeping_insertion_order() {
        let plan = PromptPlan::new()
            .with_section(PromptSection::text(SectionKind::Reminder, "turn"))
            .with_section(PromptSection::text(SectionKind::Mode, "conversation"))
            .with_section(PromptSection::text(SectionKind::Memory, "session 1"))
            .with_section(PromptSection::text(SectionKind::Base, "static 1"))
            .with_section(PromptSection::text(SectionKind::Instructions, "session 2"))
            .with_section(PromptSection::text(SectionKind::RulePack, "static 2"));
        assert_eq!(
            texts(&plan.ordered().unwrap()),
            [
                "static 1",
                "static 2",
                "session 1",
                "session 2",
                "conversation",
                "turn"
            ]
        );
    }

    #[test]
    fn head_goes_above_static_and_tail_goes_last() {
        let plan = PromptPlan::new()
            .with_section(PromptSection::text(SectionKind::Base, "base"))
            .with_section(
                PromptSection::text(SectionKind::Instructions, "binding")
                    .with_position(Position::Tail),
            )
            .with_section(PromptSection::text(SectionKind::Reminder, "turn"))
            .with_section(PromptSection::text(SectionKind::Override, "no tools"));
        let ordered = plan.ordered().unwrap();
        assert_eq!(texts(&ordered), ["no tools", "base", "turn", "binding"]);
        assert_eq!(ordered.sections[0].position, Position::Head);
    }

    #[test]
    fn head_with_turn_stability_is_an_error() {
        let plan = PromptPlan::new()
            .with_section(PromptSection::text(SectionKind::Base, "base"))
            .with_section(
                PromptSection::text(SectionKind::Override, "x").with_stability(Stability::Turn),
            );
        let err = PlanError::TurnStableHead {
            index: 1,
            kind: SectionKind::Override,
        };
        assert_eq!(plan.validate(), Err(err.clone()));
        assert_eq!(plan.ordered(), Err(err));
        // A tail section may change every turn.
        let tail = PromptPlan::new().with_section(
            PromptSection::text(SectionKind::Reminder, "x").with_position(Position::Tail),
        );
        assert!(tail.ordered().is_ok());
    }

    #[test]
    fn text_only_profile_drops_tool_sections_and_keeps_the_rest() {
        let plan = PromptPlan::new()
            .with_section(PromptSection::text(SectionKind::Base, "base"))
            .with_section(PromptSection::text(SectionKind::ToolGuidance, "tools"))
            .with_section(PromptSection::text(SectionKind::Memory, "memory"))
            .with_section(PromptSection::text(
                SectionKind::Instructions,
                "instructions",
            ))
            .with_section(
                PromptSection::text(SectionKind::Override, "no tools here")
                    .with_requires(ProfilePredicate::NoTools),
            );
        let text = plan.prepare(&RunProfile::text_only()).unwrap();
        assert_eq!(
            texts(&text),
            ["no tools here", "base", "memory", "instructions"]
        );
        let tools = plan.prepare(&RunProfile::with_tools()).unwrap();
        assert_eq!(texts(&tools), ["base", "tools", "memory", "instructions"]);
    }

    #[test]
    fn predicates_combine() {
        let ask = RunProfile::with_tools()
            .with_mode("ask")
            .with_modality("text");
        assert!(ProfilePredicate::Always.holds(&ask));
        assert!(ProfilePredicate::mode("ask").holds(&ask));
        assert!(!ProfilePredicate::mode("agent").holds(&ask));
        assert!(ProfilePredicate::modality("text").holds(&ask));
        assert!(!ProfilePredicate::modality("image").holds(&ask));
        let artifact = ProfilePredicate::All {
            of: vec![
                ProfilePredicate::Tools,
                ProfilePredicate::negate(ProfilePredicate::mode("ask")),
            ],
        };
        assert!(!artifact.holds(&ask));
        assert!(artifact.holds(&RunProfile::with_tools().with_mode("agent")));
        let any = ProfilePredicate::Any {
            of: vec![ProfilePredicate::NoTools, ProfilePredicate::mode("ask")],
        };
        assert!(any.holds(&ask));
        assert!(!any.holds(&RunProfile::with_tools()));
    }

    #[test]
    fn precedence_renders_as_the_first_line() {
        let s = PromptSection::text(SectionKind::Skill, "Use the skill's workflow.")
            .with_precedence("The design system wins tokens; the skill wins workflow.");
        assert_eq!(
            s.rendered(),
            "The design system wins tokens; the skill wins workflow.\nUse the skill's workflow."
        );
    }

    #[test]
    fn new_fields_are_omitted_at_their_defaults() {
        let v = serde_json::to_value(PromptSection::text(SectionKind::Base, "x")).unwrap();
        let keys: Vec<_> = v.as_object().unwrap().keys().cloned().collect();
        assert_eq!(keys, ["content", "kind", "stability"]);
        let v = serde_json::to_value(
            PromptSection::text(SectionKind::Override, "x")
                .with_precedence("This wins.")
                .with_requires(ProfilePredicate::negate(ProfilePredicate::Tools)),
        )
        .unwrap();
        assert_eq!(v["position"], "head");
        assert_eq!(v["precedence"], "This wins.");
        assert_eq!(v["requires"]["type"], "not");
        assert_eq!(v["requires"]["of"]["type"], "tools");
        let v = serde_json::to_value(RunProfile::text_only()).unwrap();
        assert_eq!(v, serde_json::json!({"tools": false}));
    }
}
