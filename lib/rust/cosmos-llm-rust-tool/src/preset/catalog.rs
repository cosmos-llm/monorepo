use std::sync::Arc;

use cosmos_llm_context::{BodySource, Catalog, CATALOG_FETCH_TOOL};
use serde_json::json;

use crate::{ParameterType, ToolDefinition};

/// Creates the `catalog_fetch` tool over `catalogs`, reading bodies through
/// `bodies`.
///
/// The model names a catalog and an entry id. Both are looked up in
/// `catalogs` first, and only the entry's own `body` ref is ever read, so a
/// path from the model never reaches the filesystem. An unknown catalog or id
/// is an error that lists the valid names, so the model can correct itself.
/// The `catalog` argument may be left out when there is exactly one catalog.
///
/// Pair it with the index sections from
/// [`Catalog::lower`](cosmos_llm_context::Catalog::lower) for a run with
/// tools.
///
/// # Examples
///
/// ```rust
/// use std::sync::Arc;
///
/// use cosmos_llm_context::{BodyRef, Catalog, CatalogEntry, InlineBodies};
/// use cosmos_llm_tool::preset::catalog_fetch_tool;
/// use serde_json::json;
///
/// let catalog = Catalog::new("palettes")
///     .with_entry(CatalogEntry::new("dusk", "Muted purples", BodyRef::inline("#2b2d42")));
/// let tool = catalog_fetch_tool(vec![catalog], Arc::new(InlineBodies));
///
/// let out = tool.call(&json!({ "id": "dusk" })).unwrap();
/// assert_eq!(out["content"], "#2b2d42");
///
/// let err = tool.call(&json!({ "id": "noon" })).unwrap_err();
/// assert!(err.to_string().contains("valid ids: dusk"));
/// ```
pub fn catalog_fetch_tool(
    catalogs: Vec<Catalog>,
    bodies: Arc<dyn BodySource + Send + Sync>,
) -> ToolDefinition {
    let names: Vec<String> = catalogs.iter().map(|c| c.name.clone()).collect();
    ToolDefinition::new(CATALOG_FETCH_TOOL)
        .description(format!(
            "Read one catalog entry in full by id. Catalogs: {}. The index in the system \
             prompt lists each catalog's ids.",
            names.join(", ")
        ))
        .param(
            "catalog",
            ParameterType::String,
            false,
            "The catalog name. May be omitted when there is only one catalog.",
        )
        .param(
            "id",
            ParameterType::String,
            true,
            "The entry id, as listed in the index",
        )
        .read_only(true)
        .idempotent(true)
        .handler(move |params| {
            let id = params["id"].as_str().ok_or("id must be a string")?;
            let catalog = match params["catalog"].as_str() {
                Some(name) => catalogs.iter().find(|c| c.name == name).ok_or_else(|| {
                    format!("no catalog {name:?}; valid catalogs: {}", names.join(", "))
                })?,
                None => match catalogs.as_slice() {
                    [only] => only,
                    _ => {
                        return Err(format!(
                            "catalog is required; valid catalogs: {}",
                            names.join(", ")
                        ))
                    }
                },
            };
            let entry = catalog.entry(id).map_err(|e| e.to_string())?;
            let content = catalog
                .fetch(id, bodies.as_ref())
                .map_err(|e| e.to_string())?;
            Ok(json!({
                "catalog": catalog.name,
                "id": entry.id,
                "label": entry.label,
                "content": content,
            }))
        })
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::{AtomicUsize, Ordering};

    use cosmos_llm_context::{BodyRef, CatalogEntry, RunProfile};
    use cosmos_llm_virtual_filesystem::Filesystem;

    use super::*;
    use crate::ToolError;

    fn catalogs() -> Vec<Catalog> {
        vec![
            Catalog::new("systems")
                .with_entry(CatalogEntry::new(
                    "dusk",
                    "Muted purples",
                    BodyRef::vfs("systems/dusk.md"),
                ))
                .with_entry(CatalogEntry::new(
                    "neon",
                    "High contrast",
                    BodyRef::inline("Neon."),
                )),
            Catalog::new("fonts").with_entry(CatalogEntry::new(
                "serif",
                "Book faces",
                BodyRef::vfs("fonts/serif.md"),
            )),
        ]
    }

    fn fs() -> Arc<Filesystem> {
        Arc::new(Filesystem::build("/", |root| {
            root.directory("systems", |d| {
                d.file("dusk.md", Some("Dusk: #2b2d42."), Default::default())
                    .unwrap();
            });
            root.file("secret.txt", Some("hunter2"), Default::default())
                .unwrap();
        }))
    }

    /// Counts every read, to prove a rejected call touches nothing.
    struct Counting(AtomicUsize);

    impl BodySource for Counting {
        fn read(&self, _: &BodyRef) -> Option<String> {
            self.0.fetch_add(1, Ordering::SeqCst);
            Some("read".into())
        }
    }

    fn message(err: ToolError) -> String {
        match err {
            ToolError::Execution { message, .. } => message,
            other => panic!("expected an execution error, got {other:?}"),
        }
    }

    #[test]
    fn fetches_through_the_entry_ref() {
        let tool = catalog_fetch_tool(catalogs(), fs());
        let out = tool
            .call(&json!({ "catalog": "systems", "id": "dusk" }))
            .unwrap();
        assert_eq!(
            out,
            json!({
                "catalog": "systems",
                "id": "dusk",
                "label": "Muted purples",
                "content": "Dusk: #2b2d42.",
            })
        );
        assert!(tool.spec().hints.read_only);
    }

    #[test]
    fn unknown_id_lists_valid_ids_and_reads_nothing() {
        let source = Arc::new(Counting(AtomicUsize::new(0)));
        let tool = catalog_fetch_tool(catalogs(), source.clone());
        for id in ["secret.txt", "../secret.txt", "/secret.txt", "missing"] {
            let err = tool
                .call(&json!({ "catalog": "systems", "id": id }))
                .unwrap_err();
            assert_eq!(
                message(err),
                format!("catalog \"systems\" has no entry {id:?}; valid ids: dusk, neon")
            );
        }
        assert_eq!(source.0.load(Ordering::SeqCst), 0);
    }

    #[test]
    fn a_path_id_never_reaches_the_filesystem() {
        let tool = catalog_fetch_tool(catalogs(), fs());
        let err = tool
            .call(&json!({ "catalog": "systems", "id": "secret.txt" }))
            .unwrap_err();
        assert!(!message(err).contains("hunter2"));
    }

    #[test]
    fn catalog_name_is_checked_and_needed_when_ambiguous() {
        let tool = catalog_fetch_tool(catalogs(), fs());
        let err = tool
            .call(&json!({ "catalog": "x", "id": "dusk" }))
            .unwrap_err();
        assert_eq!(
            message(err),
            "no catalog \"x\"; valid catalogs: systems, fonts"
        );
        let err = tool.call(&json!({ "id": "dusk" })).unwrap_err();
        assert_eq!(
            message(err),
            "catalog is required; valid catalogs: systems, fonts"
        );
        // Listed, but the file is not there.
        let err = tool
            .call(&json!({ "catalog": "fonts", "id": "serif" }))
            .unwrap_err();
        assert!(message(err).contains("could not be read"));
    }

    #[test]
    fn tools_profile_gets_index_and_tool_text_profile_gets_bodies() {
        let systems = catalogs().remove(0);
        let tools = systems
            .lower(&RunProfile::with_tools(), fs().as_ref())
            .unwrap();
        let index = tools.sections[0].rendered();
        assert!(index.contains("- dusk: Muted purples"));
        assert!(index.contains("`catalog_fetch`"));
        assert!(!index.contains("#2b2d42"));
        let tool = catalog_fetch_tool(vec![systems.clone()], fs());
        assert_eq!(tool.spec().name, CATALOG_FETCH_TOOL);
        assert_eq!(
            tool.call(&json!({ "id": "neon" })).unwrap()["content"],
            "Neon."
        );

        let text = systems
            .lower(&RunProfile::text_only(), fs().as_ref())
            .unwrap();
        let inline = text.sections[0].rendered();
        assert!(inline.contains("Dusk: #2b2d42."));
        assert!(!inline.contains("catalog_fetch"));
    }
}
