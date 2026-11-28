# frozen_string_literal: true

require_relative 'test_helper'

class TestRegistry < Minitest::Test
  B = Cosmos::Llm::Backend

  def spec(id)
    { 'id' => id, 'bins' => [id], 'args' => [{ 'args' => ['{prompt}'] }],
      'prompt_delivery' => { 'methods' => ['arg'] }, 'stream_format' => 'plain' }
  end

  def test_builtin_specs_load_and_validate
    reg = B::Registry.builtin
    assert_equal %w[claude codex codex-app-server pi opencode gemini], reg.ids
    reg.each { |s| assert_empty s.validate, s.id }
  end

  def test_builtin_file_round_trips_through_the_ir
    src = RustCrate.json('data/backends.json')
    assert_equal src, B::BackendSet.from_h(src).to_h
  end

  def test_duplicate_ids_are_refused
    reg = B::Registry.new
    reg.insert(spec('a'))
    err = assert_raises(B::DuplicateBackend) { reg.insert(spec('a')) }
    assert_equal 'duplicate backend id "a"', err.message
    refute_nil reg.replace(spec('a'))
    assert_nil reg.replace(spec('b'))
    assert_equal %w[a b], reg.ids
  end

  def test_a_bad_entry_does_not_stop_the_rest
    reg = B::Registry.builtin
    future = spec('future').merge('stream_format' => 'some_format_from_2030')
    report = reg.load_json(JSON.generate('v' => 1, 'backends' => [spec('mine'), future, spec('claude')]))
    assert_equal ['mine'], report.loaded
    assert_equal 2, report.skipped.size
    assert report.skipped[0].start_with?('"future"'), report.skipped[0]
    assert_includes report.skipped[1], 'duplicate'
  end

  def test_newer_envelopes_are_refused
    err = assert_raises(B::MalformedBackendSet) { B::Registry.new.load_json('{"v": 99, "backends": []}') }
    assert_includes err.message, 'version 99'
    assert_raises(B::MalformedBackendSet) { B::Registry.new.load_json('{"backends": []}') }
    assert_raises(B::MalformedBackendSet) { B::Registry.new.load_json('not json') }
  end

  def test_trongo_files_are_refused_with_a_reason
    path = RustCrate.path('data/backends.trongo')
    err = assert_raises(B::MalformedBackendSet) { B::Registry.new.load_file(path) }
    assert_includes err.message, 'convert it to JSON'
    assert_equal 6, B::Registry.new.load_file(RustCrate.path('data/backends.json')).loaded.size
  end

  def test_invalid_specs_are_refused
    bad = spec('bad').merge('args' => [{ 'args' => ['{nope}'] }])
    err = assert_raises(B::InvalidBackend) { B::Registry.new.insert(bad) }
    assert_includes err.message, 'unknown placeholder {nope}'
  end

  def test_validation_matches_the_rust_messages
    s = B::BackendSpec.from_h(
      'id' => ' ', 'bins' => [''], 'stream_format' => 'acp_json_rpc', 'mcp_injection' => 'codex_config_args',
      'prompt_delivery' => { 'methods' => %w[arg] },
      'args' => [{ 'args' => ['{dir}', '{image}'], 'when' => [{ 'type' => 'capability', 'name' => 'x' }] },
                 { 'args' => ['-s'], 'when' => [{ 'type' => 'steering' }] }]
    )
    assert_equal ['id is empty', 'bins names no executable',
                  'args[0]: more than one repeating placeholder (dir, image)',
                  'args[0]: capability "x" is never probed',
                  'mcp_injection codex_config_args but no rule uses {mcp_arg}',
                  'prompt_delivery allows Arg but no rule uses {prompt}',
                  'stream_format acp_json_rpc needs prompt_delivery.methods [protocol]',
                  'a rule uses the steering condition but steering is none'], s.validate
  end

  def test_headless_args_are_the_unattended_rules
    assert_equal %w[--permission-mode bypassPermissions], B::Registry.builtin['claude'].headless_args
    assert_equal ['--approval-mode', 'yolo'], B::Registry.builtin['gemini'].headless_args
  end
end
