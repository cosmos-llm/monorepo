# frozen_string_literal: true

require 'json'
require 'cosmos/llm/observe'
require 'cosmos/llm/tool/untrusted'

module Cosmos
  module Llm
    module Memory
      # See {Connector}.
      module Connector
        # The report format version.
        EXPLORE_REPORT_V = 1

        # The score taken off a tool for each required id-like field without
        # a hint: such a tool reads one specific thing, and the id would have
        # to be guessed.
        ID_PENALTY = 25

        # Words that suggest a tool gives an overview, used when the caller
        # sets no keywords.
        DEFAULT_KEYWORDS = %w[list search recent find query summary overview profile me].freeze

        # Why a tool is never called.
        SKIP_CAUSES = %i[not_read_only no_read_only_hint args].freeze

        # Why a callable tool, or a whole connector, was not read.
        UNREACHED_REASONS = %i[server_budget server_reads char_budget].freeze

        # A tool call that failed, or a +tools/call+ result with
        # +isError: true+. A connector raises it (or any error) from
        # +call_tool+.
        class CallError < StandardError; end

        # A tool on a connector, as data (the Rust +ConnectorTool+).
        # +read_only+ is MCP's +readOnlyHint+, nil when the server gave none.
        ConnectorTool = Data.define(:server, :name, :description, :input_schema, :read_only) do
          def initialize(server:, name:, description: '', input_schema: nil, read_only: nil)
            schema = input_schema.is_a?(Hash) ? Connector.plain(input_schema) : { 'type' => 'object' }
            super(server: server.to_s.freeze, name: name.to_s.freeze, description: description.to_s.freeze,
                  input_schema: schema.freeze, read_only: read_only.nil? ? nil : read_only == true)
          end

          # One entry of an MCP +tools/list+ result (+name+, +description+,
          # +inputSchema+, +annotations.readOnlyHint+), or nil without a name.
          #
          # @param server [String]
          # @param tool [Hash]
          # @return [ConnectorTool, nil]
          def self.from_mcp(server, tool)
            return nil unless tool.is_a?(Hash) && tool['name'].is_a?(String) && !tool['name'].empty?

            notes = tool['annotations'].is_a?(Hash) ? tool['annotations'] : {}
            hint = notes['readOnlyHint']
            new(server: server, name: tool['name'],
                description: tool['description'].is_a?(String) ? tool['description'] : '',
                input_schema: tool['inputSchema'], read_only: [true, false].include?(hint) ? hint : nil)
          end

          # Every tool in an MCP +tools/list+ result (+{"tools": [...]}+, or
          # the bare array).
          #
          # @return [Array<ConnectorTool>]
          def self.from_mcp_list(server, result)
            list = result.is_a?(Hash) ? result['tools'] : result
            list.is_a?(Array) ? list.filter_map { |t| from_mcp(server, t) } : []
          end

          # A +Cosmos::Llm::MCP::ToolInfo+ (or anything with +server+,
          # +name+, +description+, +input_schema+ and +read_only+).
          #
          # @return [ConnectorTool]
          def self.from_info(info)
            new(server: info.server, name: info.name, description: info.description,
                input_schema: info.input_schema, read_only: info.read_only)
          end

          # @return [ConnectorTool] a copy on +server+
          def on(server) = with(server: server.to_s)

          # @return [Hash] the Rust serde shape
          def to_h
            hash = { 'server' => server, 'name' => name }
            hash['description'] = description unless description.empty?
            hash['input_schema'] = input_schema
            hash['read_only'] = read_only unless read_only.nil?
            hash
          end

          # @return [String]
          def to_json(*args) = to_h.to_json(*args)

          # @param hash [Hash]
          # @return [ConnectorTool]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_s)
            new(server: h.fetch('server'), name: h.fetch('name'), description: h.fetch('description', ''),
                input_schema: h['input_schema'], read_only: h['read_only'])
          end
        end

        # How much one exploration may read (the Rust +ExploreBudget+). The
        # defaults are open-design's: 5 connectors, 14 calls per connector, 4
        # per tool (more than one only with several queries), 6000
        # characters per call, 24,000 in all. Exploration stops when
        # +chars_total+ is used up.
        ExploreBudget = Data.define(:servers, :reads_per_server, :reads_per_tool, :chars_per_source, :chars_total) do
          def initialize(servers: 5, reads_per_server: 14, reads_per_tool: 4, chars_per_source: 6000,
                         chars_total: 24_000)
            super(servers: Integer(servers), reads_per_server: Integer(reads_per_server),
                  reads_per_tool: Integer(reads_per_tool), chars_per_source: Integer(chars_per_source),
                  chars_total: Integer(chars_total))
          end

          # @return [Hash] the Rust serde shape
          def to_h = super.transform_keys(&:to_s)

          # @return [String]
          def to_json(*args) = to_h.to_json(*args)

          # @param hash [Hash]
          # @return [ExploreBudget]
          def self.from_h(hash) = new(**hash.transform_keys(&:to_sym).slice(*members))
        end

        # A tool that is never called (the Rust +SkippedTool+): +cause+ is
        # one of {SKIP_CAUSES}; +args+ carries the +field+ (a dotted path)
        # and +reason+. In the serde shape the cause is flattened in as
        # +type+.
        SkippedTool = Data.define(:server, :tool, :cause, :field, :reason) do
          def initialize(server:, tool:, cause:, field: nil, reason: nil)
            cause = Distill.symbol(cause, SKIP_CAUSES, 'skip cause')
            args = cause == :args
            super(server: server.to_s, tool: tool.to_s, cause: cause, field: args ? field.to_s : nil,
                  reason: args ? reason.to_s : nil)
          end

          # @return [Hash]
          def to_h
            hash = { 'server' => server, 'tool' => tool, 'type' => cause.to_s }
            hash.merge!('field' => field, 'reason' => reason) if cause == :args
            hash
          end

          # @return [String]
          def to_json(*args) = to_h.to_json(*args)

          # @return [SkippedTool]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_s)
            new(server: h.fetch('server'), tool: h.fetch('tool'), cause: h.fetch('type'), field: h['field'],
                reason: h['reason'])
          end
        end

        # A tool (or, with no tool, a connector) an exploration did not
        # reach, and why: one of {UNREACHED_REASONS}.
        Unreached = Data.define(:server, :tool, :reason) do
          def initialize(server:, reason:, tool: nil)
            super(server: server.to_s, tool: tool&.to_s, reason: Distill.symbol(reason, UNREACHED_REASONS, 'reason'))
          end

          # @return [Hash]
          def to_h = { 'server' => server, 'tool' => tool, 'reason' => reason.to_s }.compact

          # @return [String]
          def to_json(*args) = to_h.to_json(*args)

          # @return [Unreached]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_s)
            new(server: h.fetch('server'), tool: h['tool'], reason: h.fetch('reason'))
          end
        end

        # One call to make, with the tool's {Connector.score}.
        PlannedCall = Data.define(:server, :tool, :args, :score) do
          def initialize(server:, tool:, args:, score:)
            super(server: server.to_s, tool: tool.to_s, args: Connector.plain(args).freeze, score: Integer(score))
          end

          # @return [Hash]
          def to_h = { 'server' => server, 'tool' => tool, 'args' => args, 'score' => score }

          # @return [String]
          def to_json(*args) = to_h.to_json(*args)

          # @return [PlannedCall]
          def self.from_h(hash) = new(**hash.transform_keys(&:to_sym).slice(*members))
        end

        # The calls an exploration makes, in order (round-robin across
        # connectors by rank: every connector's best tool first, then every
        # connector's second best, and so on), the tools it never calls, and
        # the callable tools and connectors the budget left out.
        ExplorePlan = Data.define(:calls, :skipped, :unreached) do
          def initialize(calls: [], skipped: [], unreached: [])
            super(calls: calls.freeze, skipped: skipped.freeze, unreached: unreached.freeze)
          end

          # @return [Hash]
          def to_h
            hash = { 'calls' => calls.map(&:to_h) }
            hash['skipped'] = skipped.map(&:to_h) unless skipped.empty?
            hash['unreached'] = unreached.map(&:to_h) unless unreached.empty?
            hash
          end

          # @return [String]
          def to_json(*args) = to_h.to_json(*args)

          # @return [ExplorePlan]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_s)
            new(calls: h.fetch('calls', []).map { |c| PlannedCall.from_h(c) },
                skipped: h.fetch('skipped', []).map { |s| SkippedTool.from_h(s) },
                unreached: h.fetch('unreached', []).map { |u| Unreached.from_h(u) })
          end
        end

        # One call's text, as kept: meta lines removed, masked, cut to the
        # budget. Untrusted.
        ExploreSource = Data.define(:server, :tool, :args, :text, :truncated) do
          def initialize(server:, tool:, args:, text:, truncated: false)
            super(server: server.to_s, tool: tool.to_s, args: Connector.plain(args).freeze, text: text.to_s,
                  truncated: truncated == true)
          end

          # The envelope this text is fenced in for a prompt, with source
          # +mcp:<server>/<tool>+.
          #
          # @return [Cosmos::Llm::Tool::UntrustedContent]
          def to_untrusted(text = self.text)
            Cosmos::Llm::Tool::UntrustedContent.new(source: "mcp:#{server}/#{tool}", body: text)
          end

          # @return [Hash]
          def to_h
            hash = { 'server' => server, 'tool' => tool, 'args' => args, 'text' => text }
            hash['truncated'] = true if truncated
            hash
          end

          # @return [String]
          def to_json(*args) = to_h.to_json(*args)

          # @return [ExploreSource]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_s)
            new(server: h.fetch('server'), tool: h.fetch('tool'), args: h.fetch('args', {}), text: h.fetch('text'),
                truncated: h.fetch('truncated', false))
          end
        end

        # A call, or a listing (no +tool+), that failed.
        FailedCall = Data.define(:server, :tool, :message) do
          def initialize(server:, message:, tool: nil)
            super(server: server.to_s, tool: tool&.to_s, message: message.to_s)
          end

          # @return [Hash]
          def to_h = { 'server' => server, 'tool' => tool, 'message' => message }.compact

          # @return [String]
          def to_json(*args) = to_h.to_json(*args)

          # @return [FailedCall]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_s)
            new(server: h.fetch('server'), tool: h['tool'], message: h.fetch('message'))
          end
        end

        # What an exploration read, and what it did not (the Rust
        # +ExploreReport+): the budget that applied, the text kept in call
        # order, the characters kept in all, the tools never called, the
        # callable tools and connectors not reached (once per tool), the
        # calls and listings that failed, the calls that returned nothing
        # once meta lines were removed (+empty+), and the calls dropped for
        # mentioning none of the domain terms (+off_domain+).
        ExploreReport = Data.define(:v, :budget, :sources, :chars_used, :skipped, :unreached, :failed, :empty,
                                    :off_domain) do
          def initialize(budget: ExploreBudget.new, v: EXPLORE_REPORT_V, sources: [], chars_used: 0, skipped: [], # rubocop:disable Naming/MethodParameterName
                         unreached: [], failed: [], empty: 0, off_domain: 0)
            super(v: v, budget: budget, sources: sources.freeze, chars_used: chars_used, skipped: skipped.freeze,
                  unreached: unreached.freeze, failed: failed.freeze, empty: empty, off_domain: off_domain)
          end

          # Whether +server+/+tool+ is listed as not reached (a whole
          # connector counts for each of its tools).
          #
          # @return [Boolean]
          def unreached?(server, tool)
            unreached.any? { |u| u.server == server && (u.tool.nil? || u.tool == tool) }
          end

          # The sources fenced for a prompt: one +Cosmos::Llm::Tool::Untrusted+
          # block per source, under its warning line, with source
          # +mcp:<server>/<tool>+ and a fresh key (or +key+), so a tool
          # cannot close its block or pass for a role turn. With a
          # +redactor+, each text is masked first. Empty when there are no
          # sources.
          #
          # The Rust crate fences each source in a +<source server tool>+
          # block instead; this is the gem's one wrapper for external text.
          #
          # @param key [String, nil]
          # @param redactor [Cosmos::Llm::Observe::Redactor, nil]
          # @return [String]
          def render_sources(key: nil, redactor: nil)
            return '' if sources.empty?

            envelopes = sources.map { |s| s.to_untrusted(redactor ? redactor.mask(s.text).first : s.text) }
            Cosmos::Llm::Tool::Untrusted.render_tool_value(envelopes, key: key).text
          end

          # @return [Hash] the Rust serde shape
          def to_h
            hash = { 'v' => v, 'budget' => budget.to_h }
            hash['sources'] = sources.map(&:to_h) unless sources.empty?
            hash['chars_used'] = chars_used
            { 'skipped' => skipped, 'unreached' => unreached, 'failed' => failed }.each do |k, list|
              hash[k] = list.map(&:to_h) unless list.empty?
            end
            hash.merge('empty' => empty, 'off_domain' => off_domain)
          end

          # @return [String]
          def to_json(*args) = to_h.to_json(*args)

          # @return [ExploreReport]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_s)
            new(v: h.fetch('v', EXPLORE_REPORT_V), budget: ExploreBudget.from_h(h.fetch('budget')),
                sources: h.fetch('sources', []).map { |s| ExploreSource.from_h(s) }, chars_used: h.fetch('chars_used'),
                skipped: h.fetch('skipped', []).map { |s| SkippedTool.from_h(s) },
                unreached: h.fetch('unreached', []).map { |u| Unreached.from_h(u) },
                failed: h.fetch('failed', []).map { |f| FailedCall.from_h(f) },
                empty: h.fetch('empty', 0), off_domain: h.fetch('off_domain', 0))
          end
        end

        # Meta text about a result rather than the result.
        META_LINE = /\A\s*(?:
            (?:found|returned|showing|retrieved|fetched|got|listing)\s+(?:\d+(?:\s*-\s*\d+)?\s+(?:of\s+\d+\s+)?)?
              (?:readable\s+|matching\s+|total\s+)?
              (?:items?|results?|records?|entries|documents?|messages?|issues?|pages?|files?)\b.*
          | (?:showing|results?)\s+\d+\s*(?:-|to)\s*\d+\s+of\s+\d+.*
          | no\s+(?:more\s+)?(?:results|items|records|entries|matches)(?:\s+found)?\.?
          | (?:next_?cursor|cursor|next_?page(?:_?token)?|has_?more|page)\s*[:=].*
          )\s*\z/ix

        class << self
          # The text of an MCP +tools/call+ result: its +text+ content blocks
          # (and embedded text resources) joined by newlines, or its
          # +structuredContent+ as JSON when there is no text.
          #
          # @param result [Hash]
          # @return [String]
          # @raise [CallError] with the text, when the result has +isError: true+
          def call_result_text(result)
            result = {} unless result.is_a?(Hash)
            parts = Array(result['content']).filter_map do |block|
              next unless block.is_a?(Hash)

              text = case block['type']
                     when 'text' then block['text']
                     when 'resource' then block['resource'].is_a?(Hash) ? block['resource']['text'] : nil
                     end
              text if text.is_a?(String)
            end
            parts << JSON.generate(result['structuredContent']) if parts.empty? && result.key?('structuredContent')
            text = parts.join("\n")
            raise CallError, text if result['isError'] == true

            text
          end

          # Whether a line is meta text about the result rather than the
          # result: "Found 12 readable items", "Showing 1-10 of 40", "No
          # more results", "next_cursor: ...".
          #
          # @param line [String]
          # @return [Boolean]
          def meta_line?(line) = META_LINE.match?(line)

          # How well +tool+ matches +keywords+: +10 for each keyword among
          # the words of its name, +3 for each among the words of its
          # description, and -{ID_PENALTY} for each required id-like field
          # that +hints+ gives no value for.
          #
          # @param tool [ConnectorTool]
          # @param keywords [Array<String>]
          # @param hints [ArgHints]
          # @return [Integer]
          def score(tool, keywords, hints = ArgHints.new)
            name = words(tool.name)
            description = words(tool.description)
            s = keywords.sum do |k|
              k = k.to_s.downcase
              (name.include?(k) ? 10 : 0) + (description.include?(k) ? 3 : 0)
            end
            ids = ToolArgSynth.required(tool.input_schema).count do |f|
              ToolArgSynth.id_like?(f) && !hints.values.key?(f)
            end
            s - (ID_PENALTY * ids)
          end

          # Plans the calls for +tools+ under +budget+. A pure function.
          #
          # Connectors count in order of first appearance; tools on
          # connectors past +budget.servers+ are +server_budget+. A tool is
          # eligible when its +read_only+ hint is true and its arguments
          # synthesize. Eligible tools are ranked by {score} (ties by name).
          # A tool that fills a query field is called once per query in
          # +hints+, up to +reads_per_tool+; any other tool once. A
          # connector's calls stop at +reads_per_server+, and the tools
          # after that are +server_reads+.
          #
          # @param tools [Array<ConnectorTool>]
          # @param budget [ExploreBudget]
          # @param hints [ArgHints]
          # @param keywords [Array<String>]
          # @return [ExplorePlan]
          def plan(tools, budget = ExploreBudget.new, hints = ArgHints.new, keywords = DEFAULT_KEYWORDS)
            skipped = []
            unreached = []
            per_server = []
            tools.map(&:server).uniq.each_with_index do |server, i|
              if i >= budget.servers
                unreached << Unreached.new(server: server, reason: :server_budget)
                next
              end
              ranked = rank(tools.select { |t| t.server == server }, hints, keywords, skipped)
              per_server << groups(ranked, budget, hints, unreached)
            end
            rounds = per_server.map(&:length).max || 0
            calls = (0...rounds).flat_map { |r| per_server.flat_map { |groups| groups[r] || [] } }
            ExplorePlan.new(calls: calls, skipped: skipped, unreached: unreached)
          end

          private

          # Lowercase words, split at non-alphanumerics and camelCase humps.
          def words(str)
            out = []
            cur = +''
            prev_lower = false
            str.each_char do |c|
              unless c.match?(/[[:alnum:]]/)
                out << cur unless cur.empty?
                cur = +''
                prev_lower = false
                next
              end
              if c.match?(/[[:upper:]]/) && prev_lower && !cur.empty?
                out << cur
                cur = +''
              end
              prev_lower = c.match?(/[[:lower:]]|[0-9]/)
              cur << c.downcase
            end
            out << cur unless cur.empty?
            out
          end

          def rank(mine, hints, keywords, skipped)
            ranked = []
            mine.each do |t|
              cause = { true => nil, false => :not_read_only, nil => :no_read_only_hint }[t.read_only]
              next skipped << SkippedTool.new(server: t.server, tool: t.name, cause: cause) if cause

              synth = ToolArgSynth.from_schema(t.input_schema, hints)
              if synth.is_a?(Synthesized::Skip)
                skipped << SkippedTool.new(server: t.server, tool: t.name, cause: :args, field: synth.field,
                                           reason: synth.reason)
              else
                ranked << [score(t, keywords, hints), t, synth]
              end
            end
            ranked.sort_by.with_index { |(s, t, _), i| [-s, t.name, i] }
          end

          def groups(ranked, budget, hints, unreached)
            reads = 0
            ranked.filter_map do |s, t, synth|
              room = [budget.reads_per_server - reads, 0].max
              if room.zero? || budget.reads_per_tool.zero?
                unreached << Unreached.new(server: t.server, tool: t.name, reason: :server_reads)
                next
              end
              call = ->(args) { PlannedCall.new(server: t.server, tool: t.name, args: args, score: s) }
              group = [call.call(synth.args)]
              if synth.uses_query
                hints.queries.drop(1).each do |q|
                  break if group.length >= [budget.reads_per_tool, room].min

                  more = ToolArgSynth.from_schema(t.input_schema, hints.with_only_query(q))
                  group << call.call(more.args) if more.is_a?(Synthesized::Args)
                end
              end
              reads += group.length
              group
            end
          end
        end
      end
    end
  end
end
