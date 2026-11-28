# frozen_string_literal: true

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'json'
require 'rbconfig'
require 'cosmos/llm/mcp'

require 'minitest/autorun'

# The fixture MCP server (test/fixtures/fake_server.rb), run as a real
# subprocess.
module FakeServer
  SCRIPT = File.expand_path('fixtures/fake_server.rb', __dir__)

  # @return [Array<String>] the command that runs it
  def self.command = [RbConfig.ruby, SCRIPT]

  # @return [Hash] Server.new options for it
  def self.options(**extra) = { command: command, name: 'fake', **extra }
end

# A clock the tests move by hand.
class FakeClock
  def initialize = @now = 0.0
  def call = @now
  def advance(seconds) = @now += seconds
end

# Collects +mcp_server+ event payloads.
module EventCapture
  def capture_events
    events = []
    sub = Cosmos::Llm.subscribe('mcp_server') { |event| events << event.payload }
    yield
    events
  ensure
    Cosmos::Llm.unsubscribe(sub) if sub
  end
end

# Servers a test opens are closed after it.
module ServerCleanup
  def track(server)
    (@servers ||= []) << server
    server
  end

  def teardown
    Array(@servers).each(&:close)
    super
  end
end
