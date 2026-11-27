//! Active entries rendered into a prompt section.

use cosmos_llm_context::{PromptSection, SectionKind, Stability};
use serde::{Deserialize, Serialize};

use crate::entry::{MemoryEntry, MemoryKind};
use crate::store::MemorySnapshot;

/// The label the rendered section carries in digests and drift reports.
pub const SECTION_LABEL: &str = "memory";

/// How active memory is rendered.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct RenderOptions {
    /// The buckets, in order. A kind left out is not rendered. Defaults to
    /// [`MemoryKind::ALL`]: the profile first, rules last.
    #[serde(default = "default_order")]
    pub order: Vec<MemoryKind>,
}

fn default_order() -> Vec<MemoryKind> {
    MemoryKind::ALL.to_vec()
}

impl Default for RenderOptions {
    fn default() -> Self {
        Self {
            order: default_order(),
        }
    }
}

impl RenderOptions {
    /// Options with this bucket order.
    pub fn with_order(order: impl Into<Vec<MemoryKind>>) -> Self {
        Self {
            order: order.into(),
        }
    }
}

/// The active entries of `snapshot` as markdown, or an empty string when
/// none would render.
///
/// Within a bucket, entries keep index order. The profile renders its body
/// lines under `### Profile`; every other bucket renders `- **name** —
/// description` with the body indented below; rules go under
/// `### Verified rules` so a checker can read them as a rubric.
pub fn render_text(snapshot: &MemorySnapshot, options: &RenderOptions) -> String {
    let active = snapshot.active();
    let mut parts: Vec<String> = Vec::new();
    for kind in &options.order {
        let bucket: Vec<&MemoryEntry> =
            active.iter().copied().filter(|e| e.kind == *kind).collect();
        if bucket.is_empty() {
            continue;
        }
        let mut out = vec![format!("### {}", heading(*kind))];
        for e in &bucket {
            if *kind == MemoryKind::Profile {
                out.extend(
                    e.body
                        .lines()
                        .filter(|l| !l.trim().is_empty())
                        .map(|l| l.trim_end().to_owned()),
                );
                continue;
            }
            let desc = if e.description.trim().is_empty() {
                "(no description)"
            } else {
                e.description.trim()
            };
            out.push(format!("- **{}** — {desc}", e.name.trim()));
            out.extend(
                e.body
                    .trim()
                    .lines()
                    .map(|l| format!("  {l}").trim_end().to_owned()),
            );
        }
        if out.len() > 1 {
            parts.push(out.join("\n"));
        }
    }
    parts.join("\n\n")
}

/// The active entries of `snapshot` as a [`SectionKind::Memory`] section
/// with [`Stability::Conversation`], labelled [`SECTION_LABEL`], or `None`
/// when nothing would render.
pub fn render_section(snapshot: &MemorySnapshot, options: &RenderOptions) -> Option<PromptSection> {
    let text = render_text(snapshot, options);
    (!text.is_empty()).then(|| {
        PromptSection::text(SectionKind::Memory, text)
            .with_stability(Stability::Conversation)
            .with_label(SECTION_LABEL)
    })
}

fn heading(kind: MemoryKind) -> &'static str {
    match kind {
        MemoryKind::Profile => "Profile",
        MemoryKind::User => "User",
        MemoryKind::Feedback => "Feedback",
        MemoryKind::Project => "Project",
        MemoryKind::Reference => "Reference",
        MemoryKind::Rule => "Verified rules",
    }
}
