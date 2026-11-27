//! The small subset of YAML front matter that memory files use.
//!
//! Scalars (`key: value`, plain, `"double"` or `'single'` quoted) and one
//! level of nesting (`key:` followed by indented `sub: value` lines). Nested
//! keys come back dotted: `metadata.type`. Lists, multi-line scalars and
//! deeper nesting are not memory-file shapes and are skipped.

use std::collections::BTreeMap;

/// Splits `text` into front-matter fields and the trimmed body.
///
/// Text that does not open with a `---` line, or never closes it, is all
/// body.
pub(crate) fn parse(text: &str) -> (BTreeMap<String, String>, String) {
    let text = text.strip_prefix('\u{feff}').unwrap_or(text);
    let mut fields = BTreeMap::new();
    let mut lines = text.split_inclusive('\n');
    let Some(first) = lines.next() else {
        return (fields, String::new());
    };
    if first.trim_end() != "---" {
        return (fields, text.trim().to_owned());
    }
    let mut consumed = first.len();
    let mut header = Vec::new();
    let mut closed = false;
    for line in lines {
        consumed += line.len();
        if line.trim_end() == "---" {
            closed = true;
            break;
        }
        header.push(line.trim_end_matches(['\n', '\r']));
    }
    if !closed {
        return (fields, text.trim().to_owned());
    }

    let mut parent: Option<String> = None;
    for line in header {
        let trimmed = line.trim_start();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let indented = trimmed.len() != line.len();
        let Some((key, value)) = trimmed.split_once(':') else {
            continue;
        };
        let key = key.trim();
        if key.is_empty() || key.starts_with('-') {
            continue;
        }
        let value = value.trim();
        if indented {
            if let Some(p) = &parent {
                if !value.is_empty() {
                    fields.insert(format!("{p}.{key}"), unquote(value));
                }
            }
            continue;
        }
        if value.is_empty() {
            parent = Some(key.to_owned());
        } else {
            parent = None;
            fields.insert(key.to_owned(), unquote(value));
        }
    }
    (fields, text[consumed..].trim().to_owned())
}

fn unquote(value: &str) -> String {
    if value.len() >= 2 && value.starts_with('"') && value.ends_with('"') {
        if let Ok(s) = serde_json::from_str::<String>(value) {
            return s;
        }
        return value[1..value.len() - 1].to_owned();
    }
    if value.len() >= 2 && value.starts_with('\'') && value.ends_with('\'') {
        return value[1..value.len() - 1].replace("''", "'");
    }
    value.to_owned()
}

/// Renders fields (dotted keys nest one level) and a body.
///
/// Top-level keys keep their order; nested keys are grouped under their
/// parent, at the position of the parent's first key.
pub(crate) fn render(fields: &[(String, String)], body: &str) -> String {
    let mut out = String::from("---\n");
    let mut groups: Vec<(String, Vec<(String, String)>)> = Vec::new();
    let mut order: Vec<Result<usize, usize>> = Vec::new();
    let mut top: Vec<(String, String)> = Vec::new();
    for (key, value) in fields {
        match key.split_once('.') {
            Some((parent, sub)) => {
                let at = groups.iter().position(|(p, _)| p == parent);
                let at = at.unwrap_or_else(|| {
                    groups.push((parent.to_owned(), Vec::new()));
                    order.push(Err(groups.len() - 1));
                    groups.len() - 1
                });
                groups[at].1.push((sub.to_owned(), value.clone()));
            }
            None => {
                top.push((key.clone(), value.clone()));
                order.push(Ok(top.len() - 1));
            }
        }
    }
    for slot in order {
        match slot {
            Ok(i) => {
                let (k, v) = &top[i];
                out.push_str(&format!("{k}: {}\n", quote(v)));
            }
            Err(g) => {
                let (parent, subs) = &groups[g];
                out.push_str(&format!("{parent}:\n"));
                for (k, v) in subs {
                    out.push_str(&format!("  {k}: {}\n", quote(v)));
                }
            }
        }
    }
    out.push_str("---\n");
    let body = body.trim();
    if !body.is_empty() {
        out.push('\n');
        out.push_str(body);
        out.push('\n');
    }
    out
}

/// The value as a YAML scalar that reads back as the same string.
fn quote(value: &str) -> String {
    let plain = !value.is_empty()
        && value.trim() == value
        && !value.contains(": ")
        && !value.contains(" #")
        && !value.ends_with(':')
        && !value.chars().any(char::is_control)
        && !value.starts_with([
            '-', '?', ':', ',', '[', ']', '{', '}', '#', '&', '*', '!', '|', '>', '\'', '"', '%',
            '@', '`',
        ])
        && !matches!(
            value.to_ascii_lowercase().as_str(),
            "true" | "false" | "yes" | "no" | "on" | "off" | "null" | "~"
        )
        && value.parse::<f64>().is_err();
    if plain {
        value.to_owned()
    } else {
        serde_json::to_string(value).unwrap_or_else(|_| format!("\"{value}\""))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_nested_and_quoted_values() {
        let text = "---\nname: a\ndescription: \"x: y\"\nmetadata:\n  type: feedback\n  modified: 2026-10-27T18:08:54.990Z\nnote: 'it''s'\n---\n\nBody here.\n";
        let (f, body) = parse(text);
        assert_eq!(f["name"], "a");
        assert_eq!(f["description"], "x: y");
        assert_eq!(f["metadata.type"], "feedback");
        assert_eq!(f["metadata.modified"], "2026-10-27T18:08:54.990Z");
        assert_eq!(f["note"], "it's");
        assert_eq!(body, "Body here.");
    }

    #[test]
    fn no_front_matter_is_all_body() {
        let (f, body) = parse("just text\n");
        assert!(f.is_empty());
        assert_eq!(body, "just text");
        let (f, body) = parse("---\nname: never closed\n");
        assert!(f.is_empty());
        assert_eq!(body, "---\nname: never closed");
    }

    #[test]
    fn render_round_trips_awkward_values() {
        let fields: Vec<(String, String)> = [
            ("name", "true"),
            ("description", "a: b # c"),
            ("metadata.x", "- dash"),
            ("other", "42"),
            ("metadata.y", ""),
        ]
        .into_iter()
        .map(|(k, v)| (k.to_owned(), v.to_owned()))
        .collect();
        let text = render(&fields, "Body");
        let (back, body) = parse(&text);
        assert_eq!(body, "Body");
        assert_eq!(back["name"], "true");
        assert_eq!(back["description"], "a: b # c");
        assert_eq!(back["metadata.x"], "- dash");
        assert_eq!(back["metadata.y"], "");
        assert_eq!(back["other"], "42");
        assert!(text.contains("metadata:\n  x: \"- dash\"\n  y: \"\"\nother"));
    }
}
