# frozen_string_literal: true

require 'cosmos/llm/instrumentation'
require 'cosmos/llm/cancel_token'
require 'cosmos/llm/config_context'

module Cosmos
  module Llm
    # Runs the tool calls of one reply, one after another or on a pool of
    # threads, and returns their results in the order of the calls.
    #
    # - **Order.** Results come back in call order whatever order the
    #   calls finish in, so the transcript is the same either way.
    # - **Exclusive calls.** A call +exclusive+ picks out runs on its own:
    #   the calls before it finish first, and the calls after it start
    #   once it is done (a fair read-write lock over the call list).
    # - **Context.** Each worker thread gets the caller's
    #   {Instrumentation.context} (+chat_id+, +turn+), so a call's
    #   +tool_call+ event reads as it would on the caller's thread, and
    #   the caller's {ConfigContext} (a tenant's keys and policy). Fiber
    #   storage (+Fiber[]+) is inherited by Ruby itself. Anything held in
    #   +Thread.current[]+ (a +Current+ attribute, a tenant) does not cross
    #   threads; pass +around:+ to set it up on the worker.
    # - **Errors.** The block is expected to turn a tool's failure into a
    #   result. An exception that still escapes it is raised on the
    #   caller's thread once the round has finished (the first, in call
    #   order).
    #
    # Used by {Chat} ({Chat#with_tool_options}) and by the tool gem's
    # +Tool::Loop+.
    #
    # @example
    #   Cosmos::Llm::ToolPool.map(calls, concurrency: :threads, workers: 4) { |call| run(call) }
    module ToolPool
      # Concurrency modes {.map} takes.
      MODES = %i[threads].freeze
      # Threads a round uses when +workers:+ is not given.
      DEFAULT_WORKERS = 4

      module_function

      # The mode for a +concurrency:+ option: nil (one after another) for
      # nil or false, +:threads+ for true or +:threads+.
      #
      # @param value [Symbol, String, Boolean, nil]
      # @return [Symbol, nil]
      # @raise [ArgumentError] for any other value
      def mode(value)
        return nil if value.nil? || value == false
        return :threads if value == true

        sym = value.to_sym
        return sym if MODES.include?(sym)

        raise ArgumentError, "unknown tool concurrency #{value.inspect} (use :threads, true or nil)"
      end

      # A +workers:+ option, checked.
      #
      # @param value [Integer, nil]
      # @return [Integer, nil]
      # @raise [ArgumentError] unless nil or a positive Integer
      def workers(value)
        return value if value.nil? || (value.is_a?(Integer) && value.positive?)

        raise ArgumentError, "workers must be a positive Integer, not #{value.inspect}"
      end

      # Runs the block for each item and returns the results in item order.
      #
      # @param items [Array]
      # @param concurrency [Symbol, nil] see {.mode}
      # @param workers [Integer, nil] threads per round (default
      #   {DEFAULT_WORKERS})
      # @param exclusive [#call, nil] true for an item that must run alone
      # @param around [#call, nil] called with the item and a block that
      #   runs it, on the thread the item runs on
      # @yield [item]
      # @return [Array] the block's values, in item order
      def map(items, concurrency: nil, workers: nil, exclusive: nil, around: nil, &block)
        run_one = around ? ->(item) { around.call(item) { block.call(item) } } : block
        return items.map(&run_one) unless mode(concurrency) && items.size > 1

        pool = Pool.new(workers || DEFAULT_WORKERS, Carried.capture, run_one)
        rounds(items, exclusive).flat_map { |round| pool.run(round) }
      end

      # Copies the fiber-local +key+ from the caller into every worker
      # thread, for state a gem keeps in +Thread.current[]+ that a tool
      # call must see (the subagent nesting depth, say).
      #
      # @param key [Symbol]
      # @return [void]
      def carry(key) = CARRIED_LOCK.synchronize { CARRIED_KEYS << key unless CARRIED_KEYS.include?(key) }

      # @return [Array<Symbol>] the keys {.carry} registered
      def carried_keys = CARRIED_LOCK.synchronize { CARRIED_KEYS.dup }

      # Splits +items+ into runs of items that may overlap, in order, each
      # exclusive item alone.
      #
      # @api private
      def rounds(items, exclusive)
        return [items] unless exclusive

        items.chunk_while { |a, b| !exclusive.call(a) && !exclusive.call(b) }.to_a
      end

      private_class_method :rounds

      CARRIED_KEYS = [] # rubocop:disable Style/MutableConstant -- grows through .carry, under CARRIED_LOCK
      CARRIED_LOCK = Mutex.new
      private_constant :CARRIED_KEYS, :CARRIED_LOCK

      # What a worker thread takes from the caller's: the instrumentation
      # context, the run's {CancelToken} (so the token is checked before
      # each call, and a tool's own {CancelToken.check!} sees the cancel),
      # the {ConfigContext} and the fiber-locals {.carry} registered.
      #
      # @api private
      Carried = Struct.new(:instrumentation, :cancel, :locals, :config_context) do
        # @return [Carried] the caller's
        def self.capture
          new(Instrumentation.context, CancelToken.current,
              ToolPool.carried_keys.to_h { |key| [key, Thread.current[key]] }, ConfigContext.active)
        end

        # Runs the block with this state on the current (worker) thread.
        def apply(&)
          locals.each { |key, value| Thread.current[key] = value }
          ConfigContext.carrying(config_context) do
            Instrumentation.carrying(instrumentation) { CancelToken.with_current(cancel, &) }
          end
        end
      end

      # One round on +workers+ threads, each taking the next item until
      # none is left.
      #
      # @api private
      Pool = Struct.new(:workers, :context, :run_one) do
        # A round of one item runs on the caller's thread.
        #
        # @param round [Array]
        # @return [Array] the values, in item order
        # @raise [Exception] the first one a call raised, in item order
        def run(round)
          return [run_one.call(round.first)] if round.size == 1

          jobs = queue(round)
          results = Array.new(round.size)
          errors = Array.new(round.size)
          Array.new([workers, round.size].min) { start(jobs, results, errors) }.each(&:join)
          raise_first(errors)
          results
        end

        private

        def queue(round)
          jobs = Queue.new
          round.each_with_index { |item, index| jobs << [item, index] }
          jobs.close
        end

        def raise_first(errors)
          error = errors.compact.first
          raise error if error
        end

        def start(jobs, results, errors)
          Thread.new { work(jobs, results, errors) }.tap { |thread| thread.report_on_exception = false }
        end

        def work(jobs, results, errors)
          context.apply do
            while (job = jobs.pop)
              item, index = job
              begin
                results[index] = run_one.call(item)
              rescue Exception => e # rubocop:disable Lint/RescueException
                errors[index] = e
              end
            end
          end
        end
      end
    end
  end
end
