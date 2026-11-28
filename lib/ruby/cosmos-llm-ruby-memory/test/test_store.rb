# frozen_string_literal: true

require_relative 'test_helper'

# The markdown store over a directory and the virtual filesystem: the index
# as the on/off switch, profile merge, Claude Code folders, and config.
class TestStore < Minitest::Test
  Memory = Cosmos::Llm::Memory
  MemoryEntry = Memory::MemoryEntry
  MarkdownStore = Memory::MarkdownStore

  def setup
    @tmp = Dir.mktmpdir('memory')
  end

  def teardown
    FileUtils.rm_rf(@tmp)
  end

  def tabs
    MemoryEntry.create(:feedback, 'Tabs', 'Indent with tabs.').with_description('indentation').with_source(:manual)
  end

  def copy_fixture
    Dir.glob(File.join(RustCrate.path(RustCrate::CLAUDE_CODE), '*')).each { |f| FileUtils.cp(f, @tmp) }
  end

  def test_an_entry_missing_from_the_index_is_not_rendered
    store = MarkdownStore.dir(@tmp)
    store.put(tabs, active: true)
    store.put(MemoryEntry.create(:user, 'Night owl', 'Works late.'), active: false)
    text = store.render.rendered
    assert_includes text, '**Tabs**'
    refute_includes text, 'Night owl'
    assert_equal 2, store.snapshot.entries.length

    store.set_active('feedback_tabs', false)
    assert_nil store.render
    assert File.file?(File.join(@tmp, 'feedback_tabs.md'))

    store.set_active('feedback_tabs', true)
    assert_includes store.render.rendered, '**Tabs**'
  end

  def test_a_non_ascii_name_round_trips_under_its_hash_id
    store = MarkdownStore.in_memory('memory')
    e = MemoryEntry.create(:user, '设计师', 'The user is a designer.')
    store.put(e, active: true)
    back = store.get(e.id)
    assert_equal '设计师', back.name
    assert_equal e, back
  end

  def test_profile_merge_updates_one_field_and_keeps_the_others
    store = MarkdownStore.in_memory('memory')
    store.merge_profile([%w[Role designer], %w[Domain fintech]])
    merged = store.merge_profile('role' => 'engineer')
    assert_equal "- Role: engineer\n- Domain: fintech", merged.body
    assert_equal :profile, merged.kind
    assert_equal merged, store.get(Memory::PROFILE_ID)

    store.set_active(Memory::PROFILE_ID, false)
    store.merge_profile('Locale' => 'fr')
    refute store.snapshot.index.active?(Memory::PROFILE_ID), 'an unlinked profile stays unlinked'
  end

  def test_merge_profile_keeps_prose_and_removes_empty_values
    p = Memory.empty_profile.with(body: "Notes first.\n- Role: designer\n- Locale: en")
    p = Memory.merge_profile(p, [%w[LOCALE fr], %w[Team growth], ['Role', '']])
    assert_equal "Notes first.\n- Locale: fr\n- Team: growth", p.body
    assert_equal [%w[Locale fr], %w[Team growth]], Memory.profile_fields(p)
  end

  def test_render_matches_the_rust_doc_example
    store = MarkdownStore.in_memory('memory')
    store.merge_profile([%w[Role designer], %w[Domain fintech]])
    store.merge_profile([%w[role engineer]])
    store.put(MemoryEntry.create(:rule, 'No lorem ipsum', 'Check: no placeholder text.'), active: true)
    assert_equal ['### Profile', '- Role: engineer', '- Domain: fintech', '', '### Verified rules',
                  '- **No lorem ipsum** — (no description)', '  Check: no placeholder text.'],
                 store.render.rendered.split("\n", -1)
  end

  def test_reads_a_claude_code_memory_folder
    copy_fixture
    store = MarkdownStore.dir(@tmp)
    snap = store.snapshot
    assert_empty snap.warnings
    assert_equal %w[old-deploy-freeze prefer-small-commits staging-dashboard], snap.entries.map(&:id)
    assert_equal %w[prefer-small-commits staging-dashboard], snap.index.active
    commits = snap.get('prefer-small-commits')
    assert_equal :feedback, commits.kind
    assert_nil commits.source
    assert_equal '2026-10-27T18:08:54.990Z', commits.updated_at
    assert_equal 'memory', commits.extra['metadata.node_type']
    assert commits.body.start_with?('Keep each commit')
    assert_equal 'Grafana board for staging: latency and error rate', snap.get('staging-dashboard').description

    section = store.render
    assert_equal :memory, section.kind
    assert_equal :conversation, section.stability
    assert_equal 'memory', section.label
    text = section.rendered
    assert text.start_with?("### Feedback\n- **prefer-small-commits** — User wants"), text
    assert_includes text, "### Reference\n- **staging-dashboard**"
    refute_includes text, 'deploy', 'an unindexed entry rendered'

    edited = commits.with(body: "#{commits.body}\n\nAlso squash fixups.")
    store.put(edited, active: true)
    written = File.read(File.join(@tmp, 'prefer-small-commits.md'))
    assert_includes written, "metadata:\n  modified: 2026-10-27T18:08:54.990Z\n  node_type: memory\n  " \
                             "originSessionId: 00000000-0000-4000-8000-000000000001\n  type: feedback\n"
    refute_includes written, "\ntype:"
    assert_equal edited, store.get('prefer-small-commits')
    index = File.read(File.join(@tmp, Memory::INDEX_FILE))
    assert_includes index, '- [Staging dashboard](staging-dashboard.md) — where to look'
  end

  def test_the_section_joins_a_prompt_plan
    store = MarkdownStore.in_memory
    store.put(tabs, active: true)
    plan = Cosmos::Llm::Context::PromptPlan.new.with_section(store.render)
    assert_equal [:memory], plan.sections.map(&:kind)
    assert_includes plan.render, '- **Tabs** — indentation'
  end

  def test_removing_unlinks_then_deletes
    store = MarkdownStore.dir(@tmp)
    store.put(tabs, active: true)
    assert store.remove('feedback_tabs')
    refute store.remove('feedback_tabs')
    snap = store.snapshot
    assert_empty snap.entries
    assert_empty snap.index.active
  end

  def test_ids_that_escape_the_folder_are_refused
    store = MarkdownStore.dir(@tmp)
    ['../x', 'a/b', 'MEMORY', ''].each do |id|
      assert_raises(Memory::InvalidIdError, id) { store.put(tabs.with_id(id), active: true) }
    end
    assert_raises(Memory::NotFoundError) { store.set_active('missing', true) }
  end

  # A file set whose entry writes fail.
  class FailingFiles < Memory::VfsFiles
    def write(name, text)
      raise Memory::IoError.new(name, 'disk full') unless name == Memory::INDEX_FILE

      super
    end
  end

  def test_a_failed_entry_write_leaves_the_index_alone
    store = MarkdownStore.new(FailingFiles.new)
    assert_raises(Memory::IoError) { store.put(tabs, active: true) }
    assert_nil store.files.read(Memory::INDEX_FILE)
  end

  def test_config_reads_on_and_writes_off_by_default
    store = MarkdownStore.dir(@tmp)
    assert_equal Memory::MemoryConfig.new, store.config
    assert store.config.read
    refute store.config.write

    store.put(tabs, active: true)
    store.config = Memory::MemoryConfig.new.with_read(false)
    assert_nil store.render, 'read off renders nothing'
    assert_equal "{\n  \"v\": 1,\n  \"read\": false,\n  \"write\": false\n}\n",
                 File.read(File.join(@tmp, Memory::CONFIG_FILE))

    File.write(File.join(@tmp, Memory::CONFIG_FILE), '{"write": true}')
    assert store.config.read && store.config.write

    File.write(File.join(@tmp, Memory::CONFIG_FILE), '{"read": "yes"}')
    assert_raises(Memory::ConfigError) { store.config }
    File.write(File.join(@tmp, Memory::CONFIG_FILE), 'not json')
    assert_raises(Memory::ConfigError) { store.config }
  end

  def test_unreadable_files_and_dangling_links_are_warnings
    File.write(File.join(@tmp, 'weird.md'), "---\nname: weird\ntype: mood\n---\nx\n")
    File.write(File.join(@tmp, 'notes.txt'), 'not memory')
    File.write(File.join(@tmp, 'plain.md'), 'No front matter at all.')
    File.write(File.join(@tmp, 'bad id.md'), 'x')
    File.write(File.join(@tmp, Memory::INDEX_FILE), "- [Gone](gone.md)\n- [Plain](plain.md)\n")
    snap = MarkdownStore.dir(@tmp).snapshot
    assert_equal([['plain', :user]], snap.entries.map { |e| [e.name, e.kind] })
    assert_equal ['bad id.md: skipped, not a valid memory id', "weird.md: skipped, unknown type 'mood'",
                  'MEMORY.md: links gone.md, which was not read'], snap.warnings
  end

  def test_bucket_order_is_a_parameter
    store = MarkdownStore.in_memory
    store.put(tabs, active: true)
    store.put(MemoryEntry.create(:user, 'Role', 'Staff engineer.'), active: true)
    default = store.render.rendered
    assert_operator default.index('### User'), :<, default.index('### Feedback')
    only = store.render(Memory::RenderOptions.new(order: [:feedback])).rendered
    assert_equal "### Feedback\n- **Tabs** — indentation\n  Indent with tabs.", only
  end

  def test_the_directory_and_vfs_backends_write_the_same_files
    on_disk = MarkdownStore.dir(File.join(@tmp, 'memory'))
    in_vfs = MarkdownStore.in_memory('memory')
    e = tabs.with_description('indentation: tabs').touched(Time.at(1_795_789_845, 123, :millisecond))
    on_disk.put(e, active: true)
    in_vfs.put(e, active: true)
    [Memory::INDEX_FILE, 'feedback_tabs.md'].each do |name|
      assert_equal File.read(File.join(@tmp, 'memory', name)), in_vfs.files.read(name), name
    end
    assert_equal "---\nname: Tabs\ndescription: \"indentation: tabs\"\ntype: feedback\nsource: manual\n" \
                 "updated_at: 2026-11-27T14:30:45.123Z\n---\n\nIndent with tabs.\n",
                 in_vfs.files.read('feedback_tabs.md')
    assert_equal "#{Memory::DEFAULT_INDEX}- [Tabs](feedback_tabs.md) — indentation: tabs\n",
                 in_vfs.files.read(Memory::INDEX_FILE)
    assert_equal e, in_vfs.get('feedback_tabs')
    assert_equal %w[MEMORY.md feedback_tabs.md], in_vfs.files.list.sort
  end

  def test_index_editing_keeps_prose_and_collapses_repeats
    text = "# Memory\n\nprose\n- [Old](a.md) — old\n- [B](b.md)\n"
    out = Memory::Index.upsert(text, 'a', Memory::Index.line_for('a', 'New', 'new'))
    assert_equal "# Memory\n\nprose\n- [New](a.md) — new\n- [B](b.md)\n", out
    assert_equal "# Memory\n- [B](b.md)\n",
                 Memory::Index.remove("# Memory\n- [A](a.md)\n- [B](b.md)\n- [A2](a.md)\n", 'a')
    assert_equal "- [N](a.md)\n", Memory::Index.upsert("- [x](a.md)\n- [y](a.md)\n", 'a', '- [N](a.md)')
    assert_empty Memory::MemoryIndex.parse("- [x](../x.md)\n- [m](MEMORY.md)\n- [s](sub/y.md)\n").active
    assert_equal %w[feedback_tabs user_role],
                 Memory::MemoryIndex.parse("- [Tabs](feedback_tabs.md) — x\n* [Role](./user_role.md)\n" \
                                           "see [docs](https://x.y/a.md)\n+ [T](<feedback_tabs.md>)\n").active
  end
end
