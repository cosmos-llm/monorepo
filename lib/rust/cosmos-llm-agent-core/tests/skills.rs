//! Skills (1105): shadowing across roots, rename aliases, the path preamble,
//! pre-flight reads, and the one set behind the index and `load_skill`.

mod common;

use std::path::Path;
use std::sync::Arc;

use common::*;
use cosmos_llm::providers::mock::MockProvider;
use cosmos_llm_agent_core::{
    load_skill_tool, Core, EvalSnapshot, LoadOptions, SkillOrigin, SkillRegistry, SkillSet,
    LOAD_SKILL_TOOL,
};
use cosmos_llm_context::{RunProfile, SectionKind};
use serde_json::json;

fn write(dir: &Path, rel: &str, text: &str) {
    let path = dir.join(rel);
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(path, text).unwrap();
}

fn skill(description: &str, extra: &str, body: &str) -> String {
    format!("---\ndescription: {description}\n{extra}---\n{body}\n")
}

/// Project, user and builtin roots under one temp dir, searched in that order.
fn roots(base: &Path) -> SkillRegistry {
    SkillRegistry::new()
        .with_root(base.join("project"), SkillOrigin::Project)
        .with_root(base.join("user"), SkillOrigin::User)
        .with_root(base.join("builtin"), SkillOrigin::Builtin)
}

#[test]
fn a_project_skill_shadows_a_builtin_and_a_hidden_user_skill_does_not() {
    let base = tempfile::tempdir().unwrap();
    let b = base.path();
    write(
        b,
        "builtin/review/SKILL.md",
        &skill("Built-in review", "", "builtin"),
    );
    write(
        b,
        "project/review/SKILL.md",
        &skill("Project review", "", "project"),
    );
    write(
        b,
        "builtin/deck/SKILL.md",
        &skill("Built-in deck", "", "builtin deck"),
    );
    write(
        b,
        "user/deck/SKILL.md",
        &skill("Hidden deck", "hidden: true\n", "user deck"),
    );

    let loaded = roots(b).load(Some(b));
    assert!(loaded.warnings.is_empty(), "{:?}", loaded.warnings);
    let set = loaded.set;
    assert_eq!(set.ids(), ["deck", "review"]);

    let review = set.get("review").unwrap();
    assert_eq!(review.origin, SkillOrigin::Project);
    assert_eq!(review.body.trim(), "project");
    // Hiding the user's deck did not delete the built-in one.
    let deck = set.get("deck").unwrap();
    assert_eq!(deck.origin, SkillOrigin::Builtin);
    assert_eq!(deck.body.trim(), "builtin deck");

    assert_eq!(set.shadowed.len(), 1);
    assert_eq!(set.shadowed[0].id, "review");
    assert_eq!(set.shadowed[0].origin, SkillOrigin::Builtin);
    assert_eq!(set.shadowed[0].by, SkillOrigin::Project);
}

#[test]
fn an_aliased_id_resolves_with_one_deprecation_warning() {
    let base = tempfile::tempdir().unwrap();
    let b = base.path();
    write(
        b,
        "builtin/deck/SKILL.md",
        &skill("Slide decks", "aliases: [slides]\n", "Use 16:9."),
    );
    write(b, "builtin/pdf/SKILL.md", &skill("PDFs", "", "Use A4."));
    let set = roots(b).with_alias("documents", "pdf").load(Some(b)).set;

    let r = set.resolve("slides").unwrap();
    assert_eq!(r.skill.id, "deck");
    let d = r.deprecated.unwrap();
    assert_eq!((d.from.as_str(), d.to.as_str()), ("slides", "deck"));
    assert_eq!(set.resolve("documents").unwrap().skill.id, "pdf");
    assert!(set.resolve("deck").unwrap().deprecated.is_none());

    let tool = load_skill_tool(Arc::new(set));
    let out = tool.call(&json!({ "skill": "slides" })).unwrap();
    assert_eq!(out["skill"], "deck");
    assert_eq!(out["content"].as_str().unwrap().trim(), "Use 16:9.");
    assert_eq!(
        out["warning"],
        "skill \"slides\" was renamed to \"deck\"; use the new id"
    );
    let out = tool.call(&json!({ "skill": "deck" })).unwrap();
    assert!(out.get("warning").is_none());
}

#[test]
fn a_registry_alias_naming_a_real_skill_is_ignored() {
    let base = tempfile::tempdir().unwrap();
    let b = base.path();
    write(b, "builtin/a/SKILL.md", &skill("A", "", "a"));
    write(b, "builtin/b/SKILL.md", &skill("B", "", "b"));
    let loaded = roots(b).with_alias("a", "b").load(None);
    assert_eq!(loaded.warnings.len(), 1);
    assert!(loaded.warnings[0].contains("ignored"));
    assert_eq!(loaded.set.resolve("a").unwrap().skill.id, "a");
}

#[test]
fn a_body_naming_a_side_file_gets_a_preflight_line_and_a_preamble() {
    let base = tempfile::tempdir().unwrap();
    let b = base.path();
    write(
        b,
        "project/api/SKILL.md",
        &skill(
            "Call the API",
            "",
            "Check `references/api.md` for the endpoints.",
        ),
    );
    write(b, "project/api/references/api.md", "GET /items");
    write(b, "project/api/scripts/check.sh", "echo ok");
    write(b, "project/api/.secret", "hidden");
    write(
        b,
        "project/plain/SKILL.md",
        &skill("Plain", "", "No files."),
    );

    let set = roots(b).load(Some(b)).set;
    let api = set.get("api").unwrap();
    assert_eq!(api.side_files, ["references/api.md", "scripts/check.sh"]);
    assert_eq!(api.preflight, ["references/api.md"]);
    assert_eq!(
        api.lowered(set.workspace.as_deref()),
        format!(
            "Pre-flight (do this before any other tool): Read project/api/references/api.md.\n\
             Skill folder: project/api (absolute: {}). Paths in this skill are relative to it.\n\
             Known side files: references/api.md, scripts/check.sh\n\n\
             Check `references/api.md` for the endpoints.\n",
            b.join("project/api").display()
        )
    );
    // No side files: no preamble, no pre-flight.
    assert_eq!(set.get("plain").unwrap().lowered(Some(b)), "No files.\n");
}

#[test]
fn load_skill_reads_only_listed_side_files() {
    let base = tempfile::tempdir().unwrap();
    let b = base.path();
    write(
        b,
        "project/api/SKILL.md",
        &skill("API", "", "See notes.md."),
    );
    write(b, "project/api/notes.md", "the notes");
    write(b, "secret.txt", "do not read");
    let tool = load_skill_tool(Arc::new(roots(b).load(Some(b)).set));

    let out = tool
        .call(&json!({ "skill": "api", "file": "notes.md" }))
        .unwrap();
    assert_eq!(out["content"], "the notes");
    assert_eq!(out["file"], "notes.md");

    for bad in ["../../secret.txt", "/etc/passwd", "SKILL.md"] {
        let err = tool
            .call(&json!({ "skill": "api", "file": bad }))
            .unwrap_err()
            .to_string();
        assert!(err.contains("its files: notes.md"), "{bad}: {err}");
    }
    let err = tool
        .call(&json!({ "skill": "nope" }))
        .unwrap_err()
        .to_string();
    assert!(err.contains("valid ids: api"), "{err}");
}

#[test]
fn invalid_skills_are_warnings_and_the_rest_load() {
    let base = tempfile::tempdir().unwrap();
    let b = base.path();
    write(b, "project/bad/SKILL.md", "---\nhidden: maybe\n---\nbody\n");
    write(b, "project/empty/SKILL.md", "no frontmatter");
    write(b, "project/good/SKILL.md", &skill("Good", "", "ok"));
    write(b, "project/not-a-skill/README.md", "x");
    let loaded = roots(b).load(None);
    assert_eq!(loaded.set.ids(), ["good"]);
    assert_eq!(loaded.warnings.len(), 2, "{:?}", loaded.warnings);
}

#[test]
fn the_index_and_inline_forms_come_from_the_same_set() {
    let set = SkillSet::new()
        .with_skill(cosmos_llm_agent_core::SkillSpec::new(
            "deck",
            "Slide decks",
            "Use 16:9.",
        ))
        .with_alias("slides", "deck");
    let index = set.lower(&RunProfile::with_tools());
    assert_eq!(index.len(), 1);
    assert_eq!(index[0].kind, SectionKind::CatalogIndex);
    let text = index[0].rendered();
    assert!(text.contains("- deck: Slide decks"), "{text}");
    assert!(
        text.contains(&format!("call `{LOAD_SKILL_TOOL}`")),
        "{text}"
    );
    assert!(!text.contains("16:9"));
    let inline = set.lower(&RunProfile::text_only())[0].rendered();
    assert!(inline.contains("Use 16:9."), "{inline}");
    assert!(SkillSet::new().lower(&RunProfile::with_tools()).is_empty());
    let s = set.get("deck").unwrap().to_section(None);
    assert_eq!(s.kind, SectionKind::Skill);
    assert_eq!(s.label.as_deref(), Some("deck"));
}

#[tokio::test]
async fn the_core_offers_load_skill_and_lists_skills_in_the_system_prompt() {
    let (cwd, sess, user) = (
        tempfile::tempdir().unwrap(),
        tempfile::tempdir().unwrap(),
        tempfile::tempdir().unwrap(),
    );
    write(
        cwd.path(),
        ".cosmos/skills/review/SKILL.md",
        &skill("Review a diff", "", "List findings."),
    );
    let opts = LoadOptions::new(cwd.path())
        .user_dir(user.path())
        .project_dir(cwd.path().join(".cosmos"))
        .snapshot(EvalSnapshot::empty());
    let rec = completer(MockProvider::new().respond("hi"));
    let (h, mut rx) = Core::builder(config(cwd.path(), sess.path()))
        .completer(rec.clone())
        .tools(registry())
        .extensions(&opts, None)
        .start()
        .unwrap();
    h.user_text("go").await.unwrap();
    until(&mut rx, run_finished).await;
    let req = rec.requests().remove(0);
    let tools = serde_json::to_string(&req.tools).unwrap();
    assert!(tools.contains("\"name\":\"load_skill\""), "{tools}");
    let system = req.messages[0].text();
    assert!(system.contains("- review: Review a diff"), "{system}");

    // No skills: neither the tool nor the index.
    let (cwd, sess) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let rec = completer(MockProvider::new().respond("hi"));
    let (h, mut rx) = Core::builder(config(cwd.path(), sess.path()))
        .completer(rec.clone())
        .tools(registry())
        .skills(SkillSet::new())
        .start()
        .unwrap();
    h.user_text("go").await.unwrap();
    until(&mut rx, run_finished).await;
    let tools = serde_json::to_string(&rec.requests()[0].tools).unwrap();
    assert!(!tools.contains("load_skill"));
}
