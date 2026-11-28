# frozen_string_literal: true

require 'json'
require 'timeout'
require 'cosmos/llm/tool/errors'
require 'cosmos/llm/tool/replay/mapping'

module Cosmos
  module Llm
    module Tool
      # Replayable tool calls: stored read-only calls that refresh their data
      # without the model (+lib/TODO/-1136+, the Ruby half of the Rust
      # +replay+ module).
      #
      # A report the agent built once from tool results is brought up to
      # date by running the same calls again, with no model in the loop and
      # no further LLM cost. A {ReplayableCall} is the data that takes: the
      # tool, its arguments, the effect it had when recorded, and an
      # {OutputMapping} that picks and reshapes the parts of the result the
      # report uses.
      #
      # Only read-only calls are replayed. {ReplayableCall.record} refuses a
      # call whose effect was not +:read_only+, and {.refresh} checks again
      # against the tool as registered now. A billable tool is refused too
      # unless +allow_billable+ is set: replay exists to avoid cost.
      #
      # @example
      #   stars = Tool.define(:stars, register: false) { effect :read_only; execute { { 'n' => 5 } } }
      #   registry = Tool::Registry.new.tap { |r| r.register(stars) }
      #   mapping = Replay::OutputMapping.new(paths: [Replay::DataPath.new(from: '/n', to: '/stars')])
      #   call = Replay::ReplayableCall.new(id: 'c1', tool: 'stars', args: {}, effect: :read_only, mapping: mapping)
      #   Replay.refresh([call], registry).first.data # => { "stars" => 5 }
      module Replay
        # The {ReplayableCall} schema version.
        VERSION = 1

        # Why a call was not recorded or not replayed, in the Rust tagged
        # +Refusal+ shape: +:unknown_tool+ (+tool+), +:not_read_only+
        # (+effect+), +:billable+, +:failed_outcome+ or +:mapping+ (+error+, a
        # {MappingError}).
        Refusal = Data.define(:type, :tool, :effect, :error) do
          def initialize(type:, tool: nil, effect: nil, error: nil)
            error = MappingError.from_h(error) if error.is_a?(Hash)
            super(type: type.to_sym, tool: tool&.to_s, effect: effect&.to_sym, error: error)
          end

          # @param hash [Hash]
          # @return [Refusal]
          def self.from_h(hash)
            hash = hash.transform_keys(&:to_s)
            new(type: hash.fetch('type'), tool: hash['tool'], effect: hash['effect'], error: hash['error'])
          end

          # @return [Hash] string keys
          def to_h
            hash = { 'type' => type.to_s }
            hash['tool'] = tool if type == :unknown_tool
            hash['effect'] = effect.to_s if type == :not_read_only
            hash['error'] = error.to_h if type == :mapping
            hash
          end

          # @return [String]
          def to_s
            case type
            when :unknown_tool then "no tool named '#{tool}' is registered"
            when :not_read_only then "the call is not read-only (effect: #{effect})"
            when :billable then 'the tool is billable; set allow_billable to replay it'
            when :failed_outcome then 'the call failed'
            else error.to_s
            end
          end
        end

        # Raised by {ReplayableCall.record} and {OutputMapping#apply}.
        class Refused < Tool::Error
          # @return [Refusal]
          attr_reader :refusal

          # @param refusal [Refusal]
          def initialize(refusal)
            @refusal = refusal
            super(refusal.to_s)
          end
        end

        # One stored call: +v+ ({VERSION}), the +id+ it is known by (the
        # original call id, or the report's name for the source), the
        # +tool+'s name, its +args+, its +effect+ when recorded and the
        # {OutputMapping}. Mirrors the Rust +ReplayableCall+.
        ReplayableCall = Data.define(:v, :id, :tool, :args, :effect, :mapping) do
          def initialize(id:, tool:, effect:, args: {}, mapping: OutputMapping.new, v: VERSION) # rubocop:disable Naming/MethodParameterName
            mapping = OutputMapping.from_h(mapping) unless mapping.is_a?(OutputMapping)
            super(v: v.to_i, id: id.to_s, tool: tool.to_s, args: args.nil? ? nil : JSON.parse(JSON.generate(args)),
                  effect: Tool.effect(effect), mapping: mapping)
          end

          # @param hash [Hash]
          # @return [ReplayableCall]
          def self.from_h(hash)
            hash = hash.transform_keys(&:to_s)
            new(v: hash.fetch('v', VERSION), id: hash.fetch('id'), tool: hash.fetch('tool'), args: hash['args'],
                effect: hash.fetch('effect'), mapping: hash['mapping'])
          end

          # Records a call from a real result: +tool+ ran with +args+ and
          # produced +outcome+.
          #
          # @param id [String]
          # @param tool [Definition]
          # @param args [Hash]
          # @param outcome [Outcome, Object] what it returned
          # @param mapping [OutputMapping]
          # @return [Recorded]
          # @raise [Refused] when the call's effect was not read-only
          #   (+:not_read_only+), it failed (+:failed_outcome+), or the mapping
          #   does not fit the result (+:mapping+)
          def self.record(id, tool, args, outcome, mapping = OutputMapping.new)
            effect = tool.call_effect(args)
            raise Refused, Refusal.new(type: :not_read_only, effect: effect) unless effect == :read_only

            outcome = Outcome.from(outcome)
            raise Refused, Refusal.new(type: :failed_outcome) if outcome.failed?

            call = new(id: id, tool: tool.name, args: args, effect: effect, mapping: mapping)
            data, missing = mapping.apply(Replay.normalize(outcome.text))
            Recorded.new(call: call, data: data, missing_paths: missing)
          end

          # Whether +tool+, as registered now, may replay this call.
          #
          # @param tool [Definition]
          # @param allow_billable [Boolean]
          # @return [Refusal, nil] what rules it out, or nil
          def check(tool, allow_billable: false)
            return Refusal.new(type: :not_read_only, effect: effect) unless effect == :read_only

            now = tool.call_effect(args || {})
            return Refusal.new(type: :not_read_only, effect: now) unless now == :read_only
            return Refusal.new(type: :billable) if tool.respond_to?(:billable?) && tool.billable? && !allow_billable

            nil
          end

          # @return [Hash] string keys, in the Rust serde shape
          def to_h
            { 'v' => v, 'id' => id, 'tool' => tool, 'args' => args, 'effect' => effect.to_s,
              'mapping' => mapping.to_h }
          end
        end

        # A recorded call and the data it produced the first time.
        Recorded = Data.define(:call, :data, :missing_paths) do
          # @return [Hash] string keys; no +missing_paths+ when empty
          def to_h
            hash = { 'call' => call.to_h, 'data' => data }
            hash['missing_paths'] = missing_paths unless missing_paths.empty?
            hash
          end
        end

        # Limits for {Replay.refresh}: the longest one call may run and the
        # whole refresh may run (milliseconds), how many run at once, and
        # whether billable tools may be replayed. The Rust defaults: 30 s,
        # 120 s, four, no.
        Options = Data.define(:per_call_ms, :total_ms, :max_concurrent, :allow_billable) do
          def initialize(per_call_ms: 30_000, total_ms: 120_000, max_concurrent: 4, allow_billable: false)
            super(per_call_ms: per_call_ms.to_i, total_ms: total_ms.to_i, max_concurrent: [max_concurrent.to_i, 1].max,
                  allow_billable: allow_billable ? true : false)
          end

          # Unset fields take the defaults.
          #
          # @param hash [Hash]
          # @return [Options]
          def self.from_h(hash) = new(**hash.transform_keys(&:to_sym).slice(*members))

          # @return [Hash] string keys
          def to_h = super.transform_keys(&:to_s)
        end

        # What happened to one call, in the Rust tagged +ReplayStatus+ shape:
        # +:refreshed+ (+data+, +missing_paths+), +:refused+ (+refusal+),
        # +:timed_out+ (+limit+ +:per_call+ or +:total+, +after_ms+) or
        # +:failed+ (+message+).
        Status = Data.define(:type, :data, :missing_paths, :refusal, :limit, :after_ms, :message) do
          def initialize(type:, data: nil, missing_paths: [], refusal: nil, limit: nil, after_ms: nil, message: nil)
            refusal = Refusal.from_h(refusal) if refusal.is_a?(Hash)
            super(type: type.to_sym, data: data, missing_paths: Array(missing_paths), refusal: refusal,
                  limit: limit&.to_sym, after_ms: after_ms&.to_i, message: message&.to_s)
          end

          # @param hash [Hash]
          # @return [Status]
          def self.from_h(hash)
            hash = hash.transform_keys(&:to_s)
            new(type: hash.fetch('type'), data: hash['data'], missing_paths: hash['missing_paths'] || [],
                refusal: hash['refusal'], limit: hash['limit'], after_ms: hash['after_ms'], message: hash['message'])
          end

          # @return [Hash] string keys
          def to_h
            case type
            when :refreshed
              { 'type' => 'refreshed', 'data' => data }.tap do |h|
                h['missing_paths'] = missing_paths unless missing_paths.empty?
              end
            when :refused then { 'type' => 'refused', 'refusal' => refusal.to_h }
            when :timed_out then { 'type' => 'timed_out', 'limit' => limit.to_s, 'after_ms' => after_ms }
            else { 'type' => 'failed', 'message' => message }
            end
          end
        end

        # The outcome of one call in a {Replay.refresh}.
        Result = Data.define(:id, :status) do
          # @param hash [Hash]
          # @return [Result]
          def self.from_h(hash)
            hash = hash.transform_keys(&:to_s)
            new(id: hash.fetch('id'), status: Status.from_h(hash.fetch('status')))
          end

          # @return [Object, nil] the fresh data, when the call refreshed
          def data = status.type == :refreshed ? status.data : nil

          # @return [Hash] string keys
          def to_h = { 'id' => id, 'status' => status.to_h }
        end

        class << self
          # Runs each stored call again and maps its result, with no model
          # involved. One {Result} per call, in the same order.
          #
          # A call is refused, not run, when its tool is missing, is no longer
          # read-only, or is billable without +allow_billable+. One call
          # failing or timing out leaves the others to finish. A call that
          # would start, or still runs, past the total limit is reported as
          # timed out with limit +:total+.
          #
          # @param calls [Array<ReplayableCall, Hash>]
          # @param tools [Registry, Hash{String=>Definition}, Array<Definition>]
          # @param options [Options, Hash]
          # @return [Array<Result>]
          def refresh(calls, tools, options = Options.new)
            options = Options.from_h(options) if options.is_a?(Hash)
            calls = calls.map { |c| c.is_a?(ReplayableCall) ? c : ReplayableCall.from_h(c) }
            deadline = clock + (options.total_ms / 1000.0)
            lookup = tool_lookup(tools)
            run_pool(calls, options.max_concurrent) do |call|
              Result.new(id: call.id, status: replay_one(call, lookup.call(call.tool), deadline, options))
            end
          end

          # A tool result as JSON: a String that holds JSON is parsed, a
          # String that does not is kept, and anything else goes through
          # JSON (string keys).
          #
          # @param value [Object]
          # @return [Object]
          def normalize(value)
            return JSON.parse(JSON.generate(value)) unless value.is_a?(String)

            JSON.parse(value)
          rescue JSON::ParserError
            value
          end

          private

          def clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)

          def tool_lookup(tools)
            case tools
            when Hash then ->(name) { tools[name.to_s] || tools[name.to_sym] }
            when Array then ->(name) { tools.map { |t| Tool.coerce(t) }.find { |t| t.name.to_s == name.to_s } }
            else ->(name) { tools.get(name) }
            end
          end

          # Runs the block for each item on up to +workers+ threads, keeping
          # the order.
          def run_pool(items, workers)
            queue = Queue.new
            items.each_with_index { |item, i| queue << [item, i] }
            queue.close
            out = Array.new(items.size)
            Array.new([workers, items.size].min) do
              Thread.new do
                while (job = queue.pop)
                  out[job[1]] = yield(job[0])
                end
              end
            end.each(&:join)
            out
          end

          def replay_one(call, tool, deadline, options)
            return refused(type: :unknown_tool, tool: call.tool) unless tool

            refusal = call.check(tool, allow_billable: options.allow_billable)
            refusal ? Status.new(type: :refused, refusal: refusal) : run(call, tool, deadline, options)
          end

          def refused(**) = Status.new(type: :refused, refusal: Refusal.new(**))

          def run(call, tool, deadline, options)
            left = deadline - clock
            return Status.new(type: :timed_out, limit: :total, after_ms: options.total_ms) if left <= 0

            limit, kind, after = limit_for(left, options)
            map(call, Timeout.timeout(limit) { Executor.execute(tool, call.args || {}) })
          rescue Timeout::Error
            Status.new(type: :timed_out, limit: kind, after_ms: after)
          rescue StandardError => e
            failed(tool, e)
          end

          # The limit a call runs under: the per-call one, or what is left of
          # the total when that is shorter.
          def limit_for(left, options)
            per_call = options.per_call_ms / 1000.0
            per_call <= left ? [per_call, :per_call, options.per_call_ms] : [left, :total, options.total_ms]
          end

          # A tool's own timeout is a per-call timeout; anything else failed.
          def failed(tool, error)
            if [error, error.cause].any?(ToolTimeoutError)
              return Status.new(type: :timed_out, limit: :per_call, after_ms: (tool.timeout.to_f * 1000).round)
            end

            Status.new(type: :failed, message: error.message)
          end

          def map(call, value)
            value = value.text if value.is_a?(Outcome)
            data, missing = call.mapping.apply(normalize(value))
            Status.new(type: :refreshed, data: data, missing_paths: missing)
          rescue Refused => e
            Status.new(type: :refused, refusal: e.refusal)
          end
        end
      end
    end
  end
end
