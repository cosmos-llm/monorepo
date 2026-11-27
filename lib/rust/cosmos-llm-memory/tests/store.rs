//! The markdown layout over a directory and the VFS.

use std::fs;
use std::path::{Path, PathBuf};

use cosmos_llm_context::{SectionKind, Stability};
use cosmos_llm_memory::{
    mint_id, DirStore, FileSet, MarkdownStore, MemoryConfig, MemoryEntry, MemoryError, MemoryKind,
    MemorySource, MemoryStore, RenderOptions, VfsFiles, VfsStore, INDEX_FILE, PROFILE_ID,
};

fn fixture_dir() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/claude_code")
}

fn copy_fixture(to: &Path) {
    for item in fs::read_dir(fixture_dir()).unwrap() {
        let item = item.unwrap();
        fs::copy(item.path(), to.join(item.file_name())).unwrap();
    }
}

fn tabs() -> MemoryEntry {
    MemoryEntry::new(MemoryKind::Feedback, "Tabs", "Indent with tabs.")
        .with_description("indentation")
        .with_source(MemorySource::Manual)
}

fn rendered(store: &impl MemoryStore) -> Option<String> {
    store
        .render(&RenderOptions::default())
        .unwrap()
        .map(|s| s.rendered())
}

#[test]
fn an_entry_missing_from_the_index_is_not_rendered() {
    let dir = tempfile::tempdir().unwrap();
    let mut store = DirStore::dir(dir.path());
    store.put(&tabs(), true).unwrap();
    let hidden = MemoryEntry::new(MemoryKind::User, "Night owl", "Works late.");
    store.put(&hidden, false).unwrap();

    let text = rendered(&store).unwrap();
    assert!(text.contains("**Tabs**"));
    assert!(!text.contains("Night owl"));
    assert_eq!(store.snapshot().unwrap().entries.len(), 2);

    // Deleting the index line by hand turns the fact off; the file stays.
    let index = fs::read_to_string(dir.path().join(INDEX_FILE)).unwrap();
    let edited: String = index
        .lines()
        .filter(|l| !l.contains("feedback_tabs.md"))
        .map(|l| format!("{l}\n"))
        .collect();
    fs::write(dir.path().join(INDEX_FILE), edited).unwrap();
    assert_eq!(rendered(&store), None);
    assert!(dir.path().join("feedback_tabs.md").exists());

    // Linking it again turns it back on.
    store.set_active("feedback_tabs", true).unwrap();
    assert!(rendered(&store).unwrap().contains("**Tabs**"));
}

#[test]
fn a_non_ascii_name_gets_a_stable_hash_id() {
    let a = mint_id(MemoryKind::User, "设计师");
    assert_eq!(a, mint_id(MemoryKind::User, "设计师"));
    assert!(a.starts_with("user_n"), "{a}");
    assert_ne!(a, mint_id(MemoryKind::User, "工程师"));
    assert_ne!(a, mint_id(MemoryKind::User, ""));

    let mut store = VfsStore::in_memory("memory");
    let e = MemoryEntry::new(MemoryKind::User, "设计师", "The user is a designer.");
    store.put(&e, true).unwrap();
    let back = store.get(&a).unwrap().unwrap();
    assert_eq!(back.name, "设计师");
}

#[test]
fn profile_merge_updates_one_field_and_keeps_the_others() {
    let mut store = VfsStore::in_memory("");
    store
        .merge_profile(&[
            ("Role", "designer"),
            ("Domain", "fintech"),
            ("Locale", "en"),
        ])
        .unwrap();
    let merged = store.merge_profile(&[("DOMAIN", "health")]).unwrap();
    assert_eq!(
        merged.body,
        "- Role: designer\n- Domain: health\n- Locale: en"
    );
    assert_eq!(merged.kind, MemoryKind::Profile);
    assert_eq!(store.get(PROFILE_ID).unwrap().unwrap(), merged);

    // A profile that was switched off stays off when merged into.
    store.set_active(PROFILE_ID, false).unwrap();
    store.merge_profile(&[("Locale", "fr")]).unwrap();
    assert!(!store.snapshot().unwrap().index.is_active(PROFILE_ID));
}

#[test]
fn reads_a_claude_code_memory_folder() {
    let dir = tempfile::tempdir().unwrap();
    copy_fixture(dir.path());
    let mut store = DirStore::dir(dir.path());

    let snap = store.snapshot().unwrap();
    assert!(snap.warnings.is_empty(), "{:?}", snap.warnings);
    assert_eq!(
        snap.entries
            .iter()
            .map(|e| e.id.as_str())
            .collect::<Vec<_>>(),
        [
            "old-deploy-freeze",
            "prefer-small-commits",
            "staging-dashboard"
        ]
    );
    assert_eq!(
        snap.index.active,
        ["prefer-small-commits", "staging-dashboard"]
    );
    let commits = snap.get("prefer-small-commits").unwrap();
    assert_eq!(commits.kind, MemoryKind::Feedback);
    assert_eq!(commits.source, None);
    assert_eq!(
        commits.updated_at.as_deref(),
        Some("2026-10-27T18:08:54.990Z")
    );
    assert_eq!(commits.extra["metadata.node_type"], "memory");
    assert!(commits.body.starts_with("Keep each commit"));
    assert_eq!(
        snap.get("staging-dashboard").unwrap().description,
        "Grafana board for staging: latency and error rate"
    );

    let section = store.render(&RenderOptions::default()).unwrap().unwrap();
    assert_eq!(section.kind, SectionKind::Memory);
    assert_eq!(section.stability, Stability::Conversation);
    let text = section.rendered();
    assert!(text.starts_with("### Feedback\n- **prefer-small-commits** — User wants"));
    assert!(text.contains("### Reference\n- **staging-dashboard**"));
    assert!(!text.contains("deploy"), "an unindexed entry rendered");

    // Writing an entry back keeps Claude Code's layout and metadata, and
    // leaves the hand-written index titles of other lines alone.
    let mut edited = commits.clone();
    edited.body.push_str("\n\nAlso squash fixups.");
    store.put(&edited, true).unwrap();
    let text = fs::read_to_string(dir.path().join("prefer-small-commits.md")).unwrap();
    assert!(text.contains(
        "metadata:\n  modified: 2026-10-27T18:08:54.990Z\n  node_type: memory\n  \
         originSessionId: 00000000-0000-4000-8000-000000000001\n  type: feedback\n"
    ));
    assert!(!text.contains("\ntype:"), "{text}");
    assert_eq!(store.get("prefer-small-commits").unwrap().unwrap(), edited);
    let index = fs::read_to_string(dir.path().join(INDEX_FILE)).unwrap();
    assert!(index.contains("- [Staging dashboard](staging-dashboard.md) — where to look"));
}

#[test]
fn removing_unlinks_then_deletes() {
    let mut store = VfsStore::in_memory("m");
    store.put(&tabs(), true).unwrap();
    assert!(store.remove("feedback_tabs").unwrap());
    assert!(!store.remove("feedback_tabs").unwrap());
    let snap = store.snapshot().unwrap();
    assert!(snap.entries.is_empty());
    assert!(snap.index.active.is_empty());
}

#[test]
fn ids_that_escape_the_folder_are_refused() {
    let mut store = VfsStore::in_memory("m");
    for bad in ["../x", "a/b", "", "MEMORY", "a.b"] {
        let e = tabs().with_id(bad);
        assert!(
            matches!(store.put(&e, true), Err(MemoryError::InvalidId(_))),
            "{bad:?}"
        );
    }
    assert!(matches!(
        store.set_active("nope", true),
        Err(MemoryError::NotFound(_))
    ));
}

/// Fails every entry write, to show the index is never touched first.
struct FailEntries(VfsFiles);

impl FileSet for FailEntries {
    fn read(&self, name: &str) -> Result<Option<String>, MemoryError> {
        self.0.read(name)
    }
    fn write(&mut self, name: &str, text: &str) -> Result<(), MemoryError> {
        if name == INDEX_FILE {
            self.0.write(name, text)
        } else {
            Err(MemoryError::Vfs("disk full".into()))
        }
    }
    fn remove(&mut self, name: &str) -> Result<bool, MemoryError> {
        self.0.remove(name)
    }
    fn list(&self) -> Result<Vec<String>, MemoryError> {
        self.0.list()
    }
}

#[test]
fn a_failed_entry_write_leaves_the_index_alone() {
    let mut store = MarkdownStore::new(FailEntries(VfsFiles::new(
        cosmos_llm_virtual_filesystem::Filesystem::new("/"),
        "m",
    )));
    assert!(store.put(&tabs(), true).is_err());
    assert_eq!(store.files().read(INDEX_FILE).unwrap(), None);
}

#[test]
fn config_reads_on_and_writes_off_by_default() {
    let dir = tempfile::tempdir().unwrap();
    let mut store = DirStore::dir(dir.path());
    assert_eq!(store.config().unwrap(), MemoryConfig::default());
    assert!(store.config().unwrap().read);
    assert!(!store.config().unwrap().write);

    store.put(&tabs(), true).unwrap();
    store
        .set_config(&MemoryConfig::default().with_read(false))
        .unwrap();
    assert_eq!(rendered(&store), None, "read off renders nothing");

    fs::write(dir.path().join(".config.json"), "{\"write\": true}").unwrap();
    let c = store.config().unwrap();
    assert!(c.read && c.write);

    fs::write(dir.path().join(".config.json"), "{\"read\": 3}").unwrap();
    assert!(matches!(store.config(), Err(MemoryError::Config(_))));
}

#[test]
fn unreadable_files_and_dangling_links_are_warnings() {
    let dir = tempfile::tempdir().unwrap();
    fs::write(
        dir.path().join("weird.md"),
        "---\nname: weird\ntype: mood\n---\nx\n",
    )
    .unwrap();
    fs::write(dir.path().join("notes.txt"), "not memory").unwrap();
    fs::write(dir.path().join("plain.md"), "No front matter at all.").unwrap();
    fs::write(
        dir.path().join(INDEX_FILE),
        "- [Gone](gone.md)\n- [Plain](plain.md)\n",
    )
    .unwrap();
    let snap = DirStore::dir(dir.path()).snapshot().unwrap();
    assert_eq!(snap.entries.len(), 1);
    let plain = &snap.entries[0];
    assert_eq!(
        (plain.name.as_str(), plain.kind),
        ("plain", MemoryKind::User)
    );
    assert_eq!(snap.warnings.len(), 2, "{:?}", snap.warnings);
    assert!(snap.warnings[0].contains("unknown type 'mood'"));
    assert!(snap.warnings[1].contains("gone.md"));
}

#[test]
fn bucket_order_is_a_parameter() {
    let mut store = VfsStore::in_memory("");
    store.put(&tabs(), true).unwrap();
    let role = MemoryEntry::new(MemoryKind::User, "Role", "Staff engineer.");
    store.put(&role, true).unwrap();
    let default = rendered(&store).unwrap();
    assert!(default.find("### User").unwrap() < default.find("### Feedback").unwrap());

    let opts = RenderOptions::with_order([MemoryKind::Feedback]);
    let only = store.render(&opts).unwrap().unwrap().rendered();
    assert_eq!(
        only,
        "### Feedback\n- **Tabs** — indentation\n  Indent with tabs."
    );
}

#[test]
fn the_directory_and_vfs_backends_write_the_same_files() {
    let dir = tempfile::tempdir().unwrap();
    let mut on_disk = DirStore::dir(dir.path().join("memory"));
    let mut in_vfs = VfsStore::in_memory("memory");
    let e = tabs()
        .with_description("indentation: tabs")
        .touched(std::time::UNIX_EPOCH + std::time::Duration::from_millis(1_795_789_845_123));
    on_disk.put(&e, true).unwrap();
    in_vfs.put(&e, true).unwrap();
    for name in [INDEX_FILE, "feedback_tabs.md"] {
        let disk = fs::read_to_string(dir.path().join("memory").join(name)).unwrap();
        assert_eq!(Some(disk), in_vfs.files().read(name).unwrap(), "{name}");
    }
    let text = in_vfs.files().read("feedback_tabs.md").unwrap().unwrap();
    assert_eq!(
        text,
        "---\nname: Tabs\ndescription: \"indentation: tabs\"\ntype: feedback\nsource: manual\n\
         updated_at: 2026-11-27T14:30:45.123Z\n---\n\nIndent with tabs.\n"
    );
    assert_eq!(in_vfs.get("feedback_tabs").unwrap().unwrap(), e);
}
