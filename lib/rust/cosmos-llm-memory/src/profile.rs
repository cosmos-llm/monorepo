//! The profile: one entry of `- Label: value` lines, merged field by field.

use crate::entry::{MemoryEntry, MemoryKind};

/// The id of the singleton profile entry (open-design's `PROFILE_MEMORY_ID`).
pub const PROFILE_ID: &str = "user_profile";

/// A new, empty profile entry.
pub fn empty_profile() -> MemoryEntry {
    MemoryEntry::new(MemoryKind::Profile, "Profile", "")
        .with_id(PROFILE_ID)
        .with_description("Who the user is and how they work, one field per line.")
}

/// `entry` with `fields` merged into its body by label.
///
/// A label matches an existing `- Label: value` line case-insensitively, and
/// that line's value is replaced while its label keeps the existing
/// spelling. An empty value removes the line. New labels are appended in
/// the order given. Other lines in the body are kept where they are, and the
/// entry's other fields are unchanged.
///
/// ```
/// use cosmos_llm_memory::{merge_profile, empty_profile};
///
/// let p = merge_profile(&empty_profile(), &[("Role", "designer"), ("Domain", "fintech")]);
/// let p = merge_profile(&p, &[("role", "engineer")]);
/// assert_eq!(p.body, "- Role: engineer\n- Domain: fintech");
/// ```
pub fn merge_profile(entry: &MemoryEntry, fields: &[(&str, &str)]) -> MemoryEntry {
    let mut lines: Vec<String> = entry.body.lines().map(str::to_owned).collect();
    for (label, value) in fields {
        let label = label.trim();
        let value = value.trim();
        if label.is_empty() {
            continue;
        }
        let at = lines.iter().position(|l| {
            field_label(l).is_some_and(|existing| existing.eq_ignore_ascii_case(label))
        });
        match (at, value.is_empty()) {
            (Some(i), true) => {
                lines.remove(i);
            }
            (Some(i), false) => {
                let existing = field_label(&lines[i]).unwrap_or(label).to_owned();
                lines[i] = format!("- {existing}: {value}");
            }
            (None, true) => {}
            (None, false) => lines.push(format!("- {label}: {value}")),
        }
    }
    let mut out = entry.clone();
    out.body = lines.join("\n").trim().to_owned();
    out
}

/// The `Label` of a `- Label: value` line.
fn field_label(line: &str) -> Option<&str> {
    let rest = line.trim_start().strip_prefix("- ")?;
    let (label, _) = rest.split_once(':')?;
    let label = label.trim();
    (!label.is_empty()).then_some(label)
}

/// The profile's fields, in body order.
///
/// ```
/// use cosmos_llm_memory::{merge_profile, empty_profile, profile_fields};
///
/// let p = merge_profile(&empty_profile(), &[("Role", "designer")]);
/// assert_eq!(profile_fields(&p), [("Role".to_owned(), "designer".to_owned())]);
/// ```
pub fn profile_fields(entry: &MemoryEntry) -> Vec<(String, String)> {
    entry
        .body
        .lines()
        .filter_map(|l| {
            let label = field_label(l)?;
            let (_, value) = l.split_once(':')?;
            Some((label.to_owned(), value.trim().to_owned()))
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn keeps_other_fields_and_prose() {
        let mut p = empty_profile();
        p.body = "Notes first.\n- Role: designer\n- Locale: en".into();
        let p = merge_profile(&p, &[("LOCALE", "fr"), ("Team", "growth"), ("Role", "")]);
        assert_eq!(p.body, "Notes first.\n- Locale: fr\n- Team: growth");
        assert_eq!(p.id, PROFILE_ID);
    }
}
