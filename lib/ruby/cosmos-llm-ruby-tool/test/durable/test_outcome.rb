# frozen_string_literal: true

require 'test_helper'
require 'tmpdir'

module Cosmos
  module Llm
    module Tool
      # Outcome: what a call produced, and how return values map to it.
      class TestOutcome < Minitest::Test
        PNG = "\x89PNG\r\n".b

        def test_matches_the_rust_tool_outcome_golden
          golden = RustCrate.json(:tool, 'tests/golden/tool_outcome.json')
          outcome = Outcome.from_h(golden)

          assert_equal 'edited src/lib.rs (+2 -1)', outcome.text
          refute outcome.is_error
          assert_equal golden, outcome.to_h
        end

        def test_strings_hashes_and_nil
          assert_equal [Block::Text.new(text: 'ok')], Outcome.from('ok').content
          assert_empty Outcome.from(nil).content
          assert_equal '42', Outcome.from(42).text
          assert_equal '[1,2]', Outcome.from([1, 2]).text

          hash = Outcome.from({ count: 2, 'items' => %w[a b] })
          assert_equal '{"count":2,"items":["a","b"]}', hash.text
          assert_equal({ 'count' => 2, 'items' => %w[a b] }, hash.display)
          refute hash.is_error
        end

        def test_an_error_hash_is_an_error
          assert Outcome.from({ error: 'no such city' }).is_error
          assert Outcome.from({ success: false, error: 'denied' }).is_error
          refute Outcome.from({ success: true, error: 'warning only' }).is_error
          refute Outcome.from({ error: nil, data: 1 }).is_error
          refute Outcome.from({ error: 'x' }, is_error: false).is_error
        end

        def test_failed_follows_the_rust_rule_plus_success_false
          assert Outcome.error('boom').failed?
          assert Outcome.from({ exit_code: 1, stdout: '' }).failed?
          assert Outcome.from({ success: false }).failed?
          refute Outcome.from({ exit_code: 0 }).failed?
          refute Outcome.text('fine').failed?
        end

        def test_blocks_and_mixed_arrays_are_content
          image = Tool.image(PNG, media_type: 'image/png')
          outcome = Outcome.from(['The chart:', image, ''])

          assert_equal [Block::Text.new(text: 'The chart:'), image], outcome.content
          assert outcome.multimodal?
          assert_equal [image], Outcome.from(image).content
          assert_equal({ 'type' => 'image', 'source' => { 'type' => 'base64', 'media_type' => 'image/png',
                                                          'data' => [PNG].pack('m0') } },
                       outcome.to_h['content'][1])
        end

        def test_raised_is_structured
          assert_equal({ 'error' => 'divided by 0', 'type' => 'ZeroDivisionError' },
                       JSON.parse(Outcome.raised(ZeroDivisionError.new('divided by 0')).text))
          assert_equal({ 'error' => 'missing' }, JSON.parse(Outcome.raised(NoHandlerError.new('missing')).text))
        end

        def test_attachment_reads_a_file_by_extension
          Dir.mktmpdir do |dir|
            png = File.join(dir, 'chart.png')
            pdf = File.join(dir, 'report.pdf')
            File.binwrite(png, PNG)
            File.binwrite(pdf, '%PDF-1.4')

            assert_kind_of Block::Image, Tool.attachment(png)
            doc = Tool.attachment(pdf)
            assert_kind_of Block::Document, doc
            assert_equal 'application/pdf', doc.media_type
            assert_raises(ArgumentError) { Tool.attachment(File.join(dir, 'blob.xyz')) }
          end
        end
      end

      # rescue_from, unrescued errors and timeouts on block-DSL tools.
      class TestRescueFrom < Minitest::Test
        def tool(&)
          Definition.new(:t) do
            string :path, required: true
            instance_eval(&)
          end
        end

        def test_a_rescued_error_returns_the_handler_value_with_is_error
          t = tool do
            rescue_from(Errno::ENOENT) { |e| { error: "no such file: #{e.message}" } }
            execute { |p| raise Errno::ENOENT, p[:path] }
          end

          outcome = t.call_outcome({ 'path' => 'a.txt' })
          assert outcome.is_error
          assert_equal({ 'error' => 'no such file: No such file or directory - a.txt' }, JSON.parse(outcome.text))
          assert_equal({ error: 'no such file: No such file or directory - a.txt' }, t.call(path: 'a.txt'))
        end

        def test_the_handler_value_is_an_error_even_without_an_error_key
          t = tool do
            rescue_from IOError, with: ->(_e) { 'try again later' }
            execute { |_| raise IOError }
          end

          outcome = t.call_outcome({ 'path' => 'x' })
          assert outcome.is_error
          assert_equal 'try again later', outcome.text
        end

        def test_a_handler_returning_an_outcome_decides_the_flag
          t = tool do
            rescue_from(KeyError) { |_e, params| Outcome.text("nothing at #{params[:path]}") }
            execute { |_| raise KeyError }
          end

          outcome = t.call_outcome({ 'path' => 'x' })
          refute outcome.is_error
          assert_equal 'nothing at x', outcome.text
        end

        def test_the_last_matching_declaration_wins
          t = tool do
            rescue_from(StandardError) { 'general' }
            rescue_from(ArgumentError) { 'specific' }
            execute { |_| raise ArgumentError }
          end

          assert_equal 'specific', t.call(path: 'x')
          assert_equal 'general', tool {
            rescue_from(StandardError) { 'general' }
            rescue_from(ArgumentError) { 'specific' }
            execute { |_| raise IOError }
          }.call(path: 'x')
        end

        def test_an_unrescued_error_raises_from_call_and_is_structured_in_outcomes
          t = tool { execute { |_| raise 'disk full' } }

          error = assert_raises(ExecutionError) { t.call(path: 'x') }
          assert_equal "Error executing tool 't': disk full", error.message
          outcome = t.call_outcome({ 'path' => 'x' })
          assert outcome.is_error
          assert_equal({ 'error' => 'disk full', 'type' => 'RuntimeError' }, JSON.parse(outcome.text))
        end

        def test_validation_errors_are_outcomes_unless_rescued
          plain = tool { execute { |_| 'ran' } }
          assert_equal({ 'error' => "Invalid tool arguments: Parameter 'path' is required" },
                       JSON.parse(plain.call_outcome({}).text))

          shaped = tool do
            rescue_from(ValidationError) { |e| "fix your input: #{e.message}" }
            execute { |_| 'ran' }
          end
          assert_equal "fix your input: Parameter 'path' is required", shaped.call_outcome({}).text
        end

        def test_rescue_from_needs_a_class_and_a_handler
          assert_raises(ArgumentError) { tool { rescue_from(StandardError) } }
          assert_raises(ArgumentError) { tool { rescue_from(with: ->(_) {}) } }
        end

        def test_timeout_raises_a_rescuable_tool_timeout
          slow = tool do
            timeout 0.05
            execute { |_| sleep 1 }
          end

          assert_raises(ExecutionError) { slow.call(path: 'x') }
          outcome = slow.call_outcome({ 'path' => 'x' })
          assert outcome.is_error
          assert_equal({ 'error' => "Tool 't' timed out after 0.05s" }, JSON.parse(outcome.text))

          slow.rescue_from(ToolTimeoutError) { 'too slow, narrow the search' }
          assert_equal 'too slow, narrow the search', slow.call_outcome({ 'path' => 'x' }).text
          assert_equal 50, slow.spec.timeout_ms
        end
      end

      # The Spec IR.
      class TestSpec < Minitest::Test
        def tool
          Definition.new(:search) do
            description 'Searches'
            string :q, required: true
            array :tags, of: :string
            effect :read_only
            idempotent
            billable
            timeout 2
            execute { |p| p[:q] }
          end
        end

        def test_to_h_is_the_rust_tool_spec_shape
          assert_equal({ 'name' => 'search', 'description' => 'Searches',
                         'parameters' => [
                           { 'name' => 'q', 'param_type' => 'string', 'description' => '', 'required' => true,
                             'enum_values' => nil, 'default' => nil },
                           { 'name' => 'tags', 'param_type' => 'array', 'description' => '', 'required' => false,
                             'enum_values' => nil, 'default' => nil, 'items' => { 'type' => 'string' } }
                         ],
                         'timeout_ms' => 2000, 'effect' => 'read_only', 'idempotent' => true, 'billable' => true },
                       tool.spec.to_h)
        end

        def test_optional_fields_are_left_out
          assert_equal({ 'name' => 'bare', 'description' => '', 'parameters' => [] },
                       Definition.new(:bare).spec.to_h)
        end

        def test_reads_the_rust_shape_with_hints_and_output_limit_ignored
          rust = { 'name' => 'read', 'description' => 'Reads', 'hints' => { 'read_only' => true },
                   'output_limit' => { 'max_bytes' => 10 },
                   'parameters' => [{ 'name' => 'path', 'param_type' => 'string', 'description' => 'File',
                                      'required' => true, 'enum_values' => nil, 'default' => nil }] }
          spec = Spec.from_h(rust)

          assert_equal :read, spec.name
          assert_equal ['path'], spec.to_anthropic_schema[:input_schema][:required]
          assert_equal :unknown, spec.static_effect
        end

        def test_from_spec_attaches_a_handler
          rebuilt = Definition.from_spec(JSON.parse(JSON.generate(tool.spec.to_h))) { |p| "found #{p[:q]}" }

          assert_equal tool.spec, rebuilt.spec
          assert_equal 'found x', rebuilt.call(q: 'x')
          assert_equal 2.0, rebuilt.timeout
        end

        def test_a_spec_offers_a_schema_to_a_chat
          assert_equal 'search', Cosmos::Llm::ToolSchema.normalize(tool.spec)['name']
        end
      end
    end
  end
end
