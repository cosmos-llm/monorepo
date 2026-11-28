# frozen_string_literal: true

require 'json'

module Cosmos
  module Llm
    module MCP
      # One entry of an MCP +tools/list+ result, as data: the IR between the
      # protocol and the tool mapping. Lowered from the wire by {.from_mcp}
      # the way the Rust +ConnectorTool::from_mcp+
      # (+cosmos-llm-memory/src/connector/explore.rs+) reads it, and read
      # back from what the Rust +ToolServer::mcp_tool+
      # (+cosmos-llm-backend/src/mcp/server.rs+) writes: +annotations+ with
      # +readOnlyHint+, +destructiveHint+, +idempotentHint+ (and
      # +openWorldHint+), and +billable+ under +_meta["cosmos/billable"]+.
      #
      # A hint the server did not give is +nil+, not +false+: the MCP
      # defaults ({#destructive?} is true unless the server says otherwise)
      # are applied by the predicates, so {#to_h} round-trips what was said.
      #
      # Hints are the server's claims. A server that lies about
      # +readOnlyHint+ skips the default approval; give an untrusted server
      # +requires_approval true+.
      #
      # @example
      #   info = ToolInfo.from_mcp('github', { 'name' => 'list_issues', 'annotations' => { 'readOnlyHint' => true } })
      #   info.read_only? # => true
      #   info.effect     # => :read_only
      ToolInfo = Data.define(:server, :name, :title, :description, :input_schema, :read_only, :destructive,
                             :idempotent, :open_world, :billable) do
        def initialize(server:, name:, title: nil, description: '', input_schema: nil, read_only: nil,
                       destructive: nil, idempotent: nil, open_world: nil, billable: false)
          schema = input_schema.is_a?(Hash) ? JSON.parse(JSON.generate(input_schema)) : { 'type' => 'object' }
          schema['type'] ||= 'object'
          super(server: server.to_s, name: name.to_s, title: title&.to_s, description: description.to_s,
                input_schema: schema.freeze, read_only: ToolInfo.hint(read_only),
                destructive: ToolInfo.hint(destructive), idempotent: ToolInfo.hint(idempotent),
                open_world: ToolInfo.hint(open_world), billable: billable == true)
        end

        # A tri-state hint: true, false, or nil when not given.
        #
        # @api private
        def self.hint(value) = value.nil? ? nil : value == true

        # Reads one +tools/list+ entry. Returns nil for an entry without a
        # name, which no call could reach.
        #
        # @param server [String] the server's name
        # @param tool [Hash] the wire entry
        # @return [ToolInfo, nil]
        def self.from_mcp(server, tool)
          return nil unless tool.is_a?(Hash) && tool['name'].is_a?(String) && !tool['name'].empty?

          notes = tool['annotations'].is_a?(Hash) ? tool['annotations'] : {}
          meta = tool['_meta'].is_a?(Hash) ? tool['_meta'] : {}
          new(server: server, name: tool['name'], title: tool['title'] || notes['title'],
              description: tool['description'].to_s, input_schema: tool['inputSchema'],
              read_only: notes['readOnlyHint'], destructive: notes['destructiveHint'],
              idempotent: notes['idempotentHint'], open_world: notes['openWorldHint'],
              billable: meta['cosmos/billable'])
        end

        # Every entry of a +tools/list+ result (+{"tools": [...]}+, or the
        # bare array).
        #
        # @param server [String]
        # @param result [Hash, Array]
        # @return [Array<ToolInfo>]
        def self.from_mcp_list(server, result)
          list = result.is_a?(Hash) ? result['tools'] : result
          Array(list).filter_map { |tool| from_mcp(server, tool) }
        end

        # @param hash [Hash] {#to_h}, string or symbol keys
        # @return [ToolInfo]
        def self.from_h(hash)
          hash = hash.transform_keys(&:to_sym)
          new(**hash.slice(*members))
        end

        # @return [Boolean] the server says calls change nothing
        def read_only? = read_only == true

        # MCP's reading: a tool that is not read-only is destructive unless
        # the server says +destructiveHint: false+.
        #
        # @return [Boolean]
        def destructive? = !read_only? && destructive != false

        # @return [Boolean] the server says repeating a call is harmless
        def idempotent? = idempotent == true

        # The effect for the tool gem's loop guard: +:read_only+ when the
        # server says so, +:mutating+ when it says the tool is not read-only
        # or is destructive, else +:unknown+.
        #
        # @return [Symbol]
        def effect
          return :read_only if read_only?
          return :mutating if read_only == false || destructive == true

          :unknown
        end

        # @return [Hash] string keys; hints not given and +billable: false+
        #   are left out
        def to_h
          hash = { 'server' => server, 'name' => name, 'title' => title, 'description' => description,
                   'input_schema' => input_schema, 'read_only' => read_only, 'destructive' => destructive,
                   'idempotent' => idempotent, 'open_world' => open_world }.compact
          hash['billable'] = true if billable
          hash
        end

        # @return [String]
        def to_json(*args) = to_h.to_json(*args)
      end
    end
  end
end
