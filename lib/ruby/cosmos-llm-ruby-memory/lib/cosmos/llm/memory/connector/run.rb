# frozen_string_literal: true

require 'cosmos/llm/observe'
require 'cosmos/llm/tool/untrusted'

module Cosmos
  module Llm
    module Memory
      # See {Connector}.
      module Connector
        # An MCP server as a connector: +Cosmos::Llm::MCP::Server+ (or
        # anything with +name+, +tool_infos+ and +call(tool, args)+ returning
        # a +Tool::Outcome+). Tools are listed with +tool_infos+, which reads
        # +readOnlyHint+, and every call goes through +Server#call+, so the
        # server's timeouts, outage backoff and egress policy apply.
        #
        # The server fences a result's text in an untrusted block; this
        # takes the text back out of a single block, so meta lines can be
        # dropped and the text cut to the budget, and {ConnectorMemory}
        # fences it again for the model.
        class McpConnector
          # @return [Object] the server
          attr_reader :server

          # @param server [Cosmos::Llm::MCP::Server]
          def initialize(server)
            @server = server
          end

          # @return [String] the server's name
          def id = server.name.to_s

          # @return [Array<ConnectorTool>]
          def list_tools = server.tool_infos.map { |info| ConnectorTool.from_info(info).on(id) }

          # @param tool [String]
          # @param args [Hash]
          # @return [String]
          # @raise [CallError] when the server answers with an error
          def call_tool(tool, args)
            outcome = server.call(tool, args)
            text = McpConnector.unfence(outcome.text)
            raise CallError, text if outcome.is_error

            text
          end

          # The body of the single +Tool::Untrusted+ block +text+ is, or
          # +text+ as given when it is not one.
          #
          # @param text [String]
          # @return [String]
          def self.unfence(text)
            untrusted = Cosmos::Llm::Tool::Untrusted
            tag = untrusted::TAG
            head = /\A#{Regexp.escape(untrusted::WARNING)}\n<#{tag} key="(\h+)" ref="1" source="[^"\n]*">\n/
            match = %r{#{head}(.*)</#{tag} key="\1">\n\z}m.match(text)
            match ? match[2].delete_suffix("\n") : text
          end
        end

        class << self
          # +connector+ as a connector: an MCP server is wrapped in an
          # {McpConnector}; anything with +id+, +list_tools+ and
          # +call_tool(tool, args)+ is used as is.
          #
          # @param connector [Object]
          # @return [Object]
          # @raise [ArgumentError] for anything else
          def wrap(connector)
            return connector if %i[id list_tools call_tool].all? { |m| connector.respond_to?(m) }
            return McpConnector.new(connector) if %i[name tool_infos call].all? { |m| connector.respond_to?(m) }

            raise ArgumentError, "not a connector or an MCP server: #{connector.inspect}"
          end
        end

        # Runs reads against connectors under a budget (the Rust +Explore+).
        #
        # A connector is an MCP server (+Cosmos::Llm::MCP::Server+, passed
        # as is) or any object with +id+ (a String), +list_tools+ (an Array
        # of {ConnectorTool}s, or of MCP +tools/list+ entries) and
        # +call_tool(tool, args)+ (the text, raising on failure).
        #
        # Unlike the Rust crate, each call's text is masked with a
        # +Cosmos::Llm::Observe::Redactor+ (the built-in rules by default)
        # once meta lines are dropped, so the report, and the prompt built
        # from it, carry no secrets the redactor can see.
        #
        # @example
        #   report = Cosmos::Llm::Memory::Connector::Explore.new([linear_server, slack_server]).run
        #   report.sources.map(&:tool)  # => ["list_issues", "list_channels"]
        #   report.unreached            # => what the budget left out
        class Explore
          # @return [ExploreBudget]
          attr_reader :budget

          # @param connectors [Array<Object>] in order
          # @param budget [ExploreBudget]
          # @param hints [ArgHints]
          # @param keywords [Array<String>] the ranking keywords
          # @param domain [Array<String>] keep only sources that mention at
          #   least one of these (case-insensitive); with none, every source
          #   is on-domain
          # @param drop_lines [Array<Regexp>] lines to drop after the meta lines
          # @param redactor [Cosmos::Llm::Observe::Redactor, nil] masks each
          #   call's text; nil keeps it as returned
          def initialize(connectors, budget: ExploreBudget.new, hints: ArgHints.new, keywords: DEFAULT_KEYWORDS,
                         domain: [], drop_lines: [], redactor: Observe::Redactor.builtin)
            @connectors = connectors.map { |c| Connector.wrap(c) }
            @budget = budget
            @hints = hints
            @keywords = keywords.map(&:to_s)
            @domain = domain.map { |t| t.to_s.downcase }
            @drop_lines = drop_lines
            @redactor = redactor
          end

          # Lists the tools of the first +servers+ connectors, plans
          # ({Connector.plan}), and makes the calls in order until
          # +chars_total+ is used up. Never raises: a listing or a call that
          # errors is a {FailedCall}.
          #
          # @return [ExploreReport]
          def run
            state = { sources: [], chars_used: 0, unreached: [], failed: [], empty: 0, off_domain: 0 }
            tools, live = list(state)
            plan = Connector.plan(tools, @budget, @hints, @keywords)
            state[:unreached].concat(plan.unreached)
            plan.calls.each { |call| read(call, live, state) }
            ExploreReport.new(budget: @budget, skipped: plan.skipped, **state)
          end

          private

          def list(state)
            tools = []
            live = {}
            @connectors.each_with_index do |c, i|
              id = c.id.to_s
              if i >= @budget.servers
                state[:unreached] << Unreached.new(server: id, reason: :server_budget)
                next
              end
              begin
                tools.concat(listed(c, id))
              rescue StandardError => e
                state[:failed] << FailedCall.new(server: id, message: e.message)
              end
              live[id] ||= c
            end
            [tools, live]
          end

          def listed(connector, id)
            connector.list_tools.filter_map do |t|
              t = ConnectorTool.from_mcp(id, t) if t.is_a?(Hash)
              t&.on(id)
            end
          end

          def read(call, live, state)
            remaining = [@budget.chars_total - state[:chars_used], 0].max
            if remaining.zero?
              unless unreached?(state, call)
                state[:unreached] << Unreached.new(server: call.server, tool: call.tool, reason: :char_budget)
              end
              return
            end
            connector = live[call.server] or return
            text = fetch(connector, call, state) or return
            keep(call, text, remaining, state)
          end

          def unreached?(state, call)
            state[:unreached].any? { |u| u.server == call.server && (u.tool.nil? || u.tool == call.tool) }
          end

          def fetch(connector, call, state)
            connector.call_tool(call.tool, call.args).to_s
          rescue StandardError => e
            state[:failed] << FailedCall.new(server: call.server, tool: call.tool, message: e.message)
            nil
          end

          def keep(call, text, remaining, state)
            cleaned = clean(text)
            return state[:empty] += 1 if cleaned.empty?
            return state[:off_domain] += 1 unless on_domain?(cleaned)

            kept = cleaned[0, [@budget.chars_per_source, remaining].min]
            state[:chars_used] += kept.length
            state[:sources] << ExploreSource.new(server: call.server, tool: call.tool, args: call.args, text: kept,
                                                 truncated: kept.length < cleaned.length)
          end

          def clean(text)
            lines = Text.lines(text).reject do |l|
              Connector.meta_line?(l) || @drop_lines.any? { |re| re.match?(l) }
            end
            out = Text.trim(lines.join("\n"))
            @redactor ? @redactor.mask(out).first : out
          end

          def on_domain?(text)
            return true if @domain.empty?

            lower = text.downcase
            @domain.any? { |t| lower.include?(t) }
          end
        end
      end
    end
  end
end
