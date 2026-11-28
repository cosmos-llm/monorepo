# frozen_string_literal: true

require 'test_helper'
require 'tmpdir'

module Cosmos
  module Llm
    module Tool
      # OutputContract#check (lib/TODO/-1120), ported from the Rust
      # contract tests.
      class TestOutputContract < Minitest::Test
        def contract(path, **fields) = OutputContract.new(path: path, **fields)

        def none = RunWrites.new

        def test_a_file_from_before_the_run_is_not_touched
          fs = { 'out/report.md' => 'old' }
          c = contract('out/report.md', must_be_written_this_run: true)

          assert_equal :entry_not_touched, c.check(true, fs, none).status
          assert_predicate c.check(true, fs, RunWrites.new(paths: ['/out/report.md'])), :valid?
          # Without the requirement, a leftover file is fine.
          assert_predicate contract('out/report.md').check(true, fs, none), :valid?
        end

        def test_missing_entries_say_whether_anything_was_written
          c = contract('report.md')

          assert_equal :no_artifact, c.check(true, {}, none).status
          assert_equal :entry_missing, c.check(true, {}, RunWrites.new(paths: ['notes.md'])).status
          assert_equal :not_succeeded, c.check(false, {}, none).status
          refute_predicate c.check(false, {}, none), :failed?
        end

        def test_escaping_paths_are_rejected
          ['../secrets', '/etc/passwd', 'a/../../b', ''].each do |p|
            assert_equal :invalid_path, contract(p).check(true, {}, none).status, p
          end
        end

        def test_the_media_type_is_checked
          json = contract('data.json', media_type: 'application/json')

          assert_equal :type_mismatch, json.check(true, { 'data.json' => '{not json' }, none).status
          assert_predicate json.check(true, { 'data.json' => '{"ok": true}' }, none), :valid?
          md = contract('data.json', media_type: 'text/markdown')

          assert_equal :type_mismatch, md.check(true, { 'data.json' => '{}' }, none).status
          bin = contract('a.txt', media_type: 'text/plain')

          assert_equal :type_mismatch, bin.check(true, { 'a.txt' => "\xFF\xFE".b }, none).status
        end

        def test_a_directory_is_unreadable
          assert_equal :entry_unreadable, contract('out').check(true, { 'out/a.txt' => 'x' }, none).status
        end

        def test_a_directory_on_disk
          Dir.mktmpdir do |dir|
            File.write(File.join(dir, 'report.md'), '# Q3')
            c = contract('report.md', must_be_written_this_run: true)

            assert_predicate c.check(true, dir, RunWrites.new(paths: [File.join(dir, 'report.md')])), :valid?
            assert_equal :entry_not_touched, c.check(true, dir, none).status
            assert_equal :no_artifact, contract('gone.md').check(true, dir, none).status
          end
        end

        def test_writes_come_from_successful_writing_calls
          calls = [['1', 'write', 'a.md', true], ['2', 'read', 'b.md', true], ['3', 'write', 'c.md', false]]
          events = calls.flat_map do |id, name, path, ok|
            [{ 'type' => 'tool_call_ready', 'call_id' => id, 'name' => name, 'input' => { 'file_path' => path } },
             { 'type' => 'tool_finished', 'call_id' => id, 'result' => { 'is_error' => !ok } }]
          end
          writes = RunWrites.from_events(events) { |name, _| CallTraits.new(destructive: name == 'write') }

          assert_equal ['a.md'], writes.paths
        end

        def test_writes_are_kept_once_in_order
          assert_equal %w[a b], RunWrites.new(paths: %w[a b]).add('a').paths
        end

        def test_round_trips_the_rust_output_contract_golden
          hash = RustCrate.json(:tool, 'tests/golden/output_contract.json')

          assert_equal hash, OutputContract.from_h(hash).to_h
        end
      end
    end
  end
end
