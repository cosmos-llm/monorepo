# frozen_string_literal: true

require_relative 'test_helper'
require 'cosmos/llm'
require 'cosmos/llm/mcp'
require 'cosmos/llm/test_helper'

# Exploring a real Cosmos::Llm::MCP::Server over an in-process transport
# (no subprocess, no network), and extracting memory from what it read with
# a scripted model.
class TestConnectorMcp < Minitest::Test
  include Cosmos::Llm::TestHelper

  Memory = Cosmos::Llm::Memory
  C = Memory::Connector
  Extract = Memory::Extract

  # A JSON-RPC peer in the same process: answers +initialize+,
  # +tools/list+ and +tools/call+ from a table.
  class FakeTransport
    attr_reader :calls

    TOOLS = [
      { 'name' => 'list_projects', 'description' => 'Recent projects',
        'inputSchema' => { 'type' => 'object', 'properties' => { 'limit' => { 'type' => 'integer' } } },
        'annotations' => { 'readOnlyHint' => true } },
      { 'name' => 'get_project',
        'inputSchema' => { 'type' => 'object', 'properties' => { 'project_id' => { 'type' => 'string' } },
                           'required' => ['project_id'] },
        'annotations' => { 'readOnlyHint' => true } },
      { 'name' => 'delete_project', 'annotations' => { 'readOnlyHint' => false, 'destructiveHint' => true } },
      { 'name' => 'list_errors', 'annotations' => { 'readOnlyHint' => true } }
    ].freeze

    def initialize = @calls = []
    def open(&) = @open = true
    def alive? = @open == true
    def close = @open = false
    def notify(_message) = nil

    def request(message, timeout: nil) # rubocop:disable Lint/UnusedMethodArgument
      { 'jsonrpc' => '2.0', 'id' => message['id'], 'result' => answer(message['method'], message['params'] || {}) }
    end

    private

    def answer(method, params)
      case method
      when 'initialize' then { 'protocolVersion' => '2025-06-18', 'capabilities' => { 'tools' => {} } }
      when 'tools/list' then { 'tools' => TOOLS }
      when 'tools/call' then call(params['name'], params['arguments'])
      end
    end

    def call(name, args)
      @calls << [name, args]
      case name
      when 'list_projects'
        text = "Found 2 readable items\nLedger migration (owner: payments, lead@example.com)\nRefund flow v2"
        { 'content' => [{ 'type' => 'text', 'text' => text }] }
      when 'list_errors' then { 'content' => [{ 'type' => 'text', 'text' => 'quota exceeded' }], 'isError' => true }
      else { 'content' => [{ 'type' => 'text', 'text' => 'never called' }] }
      end
    end
  end

  def teardown
    Cosmos::Llm::Predict.reset_settings!
    super
  end

  def server(transport = FakeTransport.new, **)
    Cosmos::Llm::MCP::Server.new(transport: transport, name: 'projects', **)
  end

  def explore(srv = server) = C::Explore.new([srv]).run

  def test_explores_only_the_read_only_tools_of_an_mcp_server
    transport = FakeTransport.new
    report = explore(server(transport))
    assert_equal ['list_projects'], report.sources.map(&:tool)
    assert_equal "Ledger migration (owner: payments, [REDACTED:email])\nRefund flow v2", report.sources[0].text
    assert_equal({ 'limit' => 10 }, report.sources[0].args, 'the synthesized limit')
    assert_includes report.skipped.map { |s| [s.tool, s.cause] }, ['delete_project', :not_read_only]
    assert(report.skipped.any? { |s| s.tool == 'get_project' && s.cause == :args })
    assert_equal([['list_errors', 'quota exceeded']], report.failed.map { |f| [f.tool, f.message] })
    assert_equal %w[list_errors list_projects], transport.calls.map(&:first).sort, 'only read-only tools are called'
  end

  def test_a_trusted_server_answers_in_plain_text
    report = explore(server(trusted: true))
    assert_equal "Ledger migration (owner: payments, [REDACTED:email])\nRefund flow v2", report.sources[0].text
  end

  def test_a_server_that_cannot_connect_is_a_failed_listing
    dead = server(-> { raise Cosmos::Llm::MCP::ConnectionError, 'refused' })
    report = explore(dead)
    assert_equal([['projects', nil]], report.failed.map { |f| [f.server, f.tool] })
    assert_empty report.sources
  end

  def test_unfence_leaves_other_text_alone
    fenced = Cosmos::Llm::Tool::Untrusted.render('mcp:x/y', "a\nb")
    assert_equal "a\nb", C::McpConnector.unfence(fenced)
    assert_equal 'plain', C::McpConnector.unfence('plain')
  end

  def connector_memory(**) = C::ConnectorMemory.new(client: Cosmos::Llm.new(:scripted), **)

  def sent_inputs
    message = scripted_replies.requests.last.messages.last
    content = message.is_a?(Hash) ? message[:content] || message['content'] : message.content
    JSON.parse(content.to_s[/\{.*\}/m])
  end

  def test_connector_memory_writes_entries_with_source_connector
    report = explore
    stub_replies reply(JSON.generate('entries' => [
                                       { 'type' => 'project', 'name' => 'Ledger migration',
                                         'description' => 'payments project',
                                         'body' => 'The payments team is migrating the ledger.' },
                                       { 'type' => 'feedback', 'name' => 'Tabs', 'body' => 'not from tool data' }
                                     ]))
    store = Memory::MarkdownStore.in_memory('memory')
    store.config = Memory::MemoryConfig.new.with_write(true)
    a = connector_memory(mode: :write).extract(store, report)
    assert_equal 1, a.sources
    assert_equal :write, a.mode
    assert_equal ['project_ledger_migration'], a.written
    assert_equal 1, a.outcome.dropped.invalid, 'feedback is not a connector kind'
    assert_equal :connector, store.get('project_ledger_migration').source

    sources = sent_inputs['sources']
    assert sources.start_with?(Cosmos::Llm::Tool::Untrusted::WARNING)
    assert_includes sources, 'source="mcp:projects/list_projects"'
    assert_includes sources, 'Ledger migration (owner: payments, [REDACTED:email])'
    assert_equal '(empty)', sent_inputs['existing_memory']
  end

  def test_sources_are_masked_again_before_the_model
    report = C::ExploreReport.new(sources: [C::ExploreSource.new(server: 's', tool: 't', args: {},
                                                                 text: 'mail bob@example.com')])
    stub_replies reply('{"entries": []}'), reply('{"entries": []}')
    assert connector_memory.extract(Memory::MarkdownStore.in_memory('m'), report).succeeded?
    assert_includes sent_inputs['sources'], 'mail [REDACTED:email]'
    connector_memory(redactor: nil).extract(Memory::MarkdownStore.in_memory('m'), report)
    assert_includes sent_inputs['sources'], 'mail bob@example.com'
  end

  def test_connector_memory_skips_empty_reports_and_fails_on_truncation
    store = Memory::MarkdownStore.in_memory('memory')
    stub_replies reply('{"entries": []}', finish_reason: 'length')
    skipped = connector_memory.extract(store, C::ExploreReport.new)
    assert_equal :no_sources, skipped.outcome.reason
    assert_empty scripted_replies.requests

    a = connector_memory.extract(store, explore)
    assert_equal :truncated, a.outcome.failure
    assert_equal :propose, a.mode
  end

  def test_connector_memory_proposes_by_default_and_respects_read_off
    stub_replies reply(JSON.generate('entries' => [{ 'type' => 'reference', 'name' => 'PAY board',
                                                     'body' => 'Payments issues live on PAY.' }]))
    store = Memory::MarkdownStore.in_memory('memory')
    report = explore
    a = connector_memory.extract(store, report)
    assert_equal ['PAY board'], a.proposed.map(&:name)
    assert_empty store.snapshot.entries
    store.config = Memory::MemoryConfig.new.with_read(false)
    assert_equal :memory_disabled, connector_memory.extract(store, report).outcome.reason
  end
end
