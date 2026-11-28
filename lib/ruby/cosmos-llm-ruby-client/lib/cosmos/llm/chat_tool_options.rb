# frozen_string_literal: true

require 'cosmos/llm/tool_choice'
require 'cosmos/llm/tool_pool'

module Cosmos
  module Llm
    # {#with_tool_options}: how a {Chat} offers its tools and runs the
    # calls of one reply.
    #
    # +choice:+ and +calls:+ change the conversation, so they are
    # {ChatSettings} and saved with it. +concurrency:+, +workers:+,
    # +rounds:+ and +around:+ are how this process runs the calls, so they
    # stay on the chat object, as tool handlers do.
    module ChatToolOptions
      # Options {#with_tool_options} takes.
      TOOL_OPTIONS = %i[choice calls concurrency workers rounds around].freeze

      # Sets how the model may use the tools and how their calls run. An
      # option left out is unchanged; +nil+ resets it.
      #
      # - +choice:+ +:auto+, +:none+, +:required+, a tool name, or a tool
      #   (a +Tool::Definition+ or class): a {ToolChoice}, which every
      #   protocol lowers to its own field. A forced choice (+:required+, a
      #   tool) applies to the first request of a turn; the requests that
      #   answer tool results go out with +:auto+, so the model can finish.
      #   It is checked against the offered tools before each request
      #   ({InvalidToolChoiceError}).
      # - +calls:+ +:many+ (the default), +:one+, or a positive Integer: the
      #   most calls one reply may have run. Calls past the cap are not run
      #   or asked about; each gets an error result telling the model to go
      #   a few calls at a time, and a +tool_calls_capped+ event is sent.
      #   +:one+ (or 1) also asks the provider for one call per reply
      #   (+parallel_tool_calls: false+, +disable_parallel_tool_use+).
      # - +concurrency:+ +:threads+ (or +true+) runs the calls of one reply
      #   on a pool of threads ({ToolPool}); results are recorded in call
      #   order. Approvals, questions and tasks are decided per call before
      #   anything runs, as without it. A tool whose handler answers
      #   +exclusive?+ true (+Tool::Definition#exclusive+) runs alone.
      # - +workers:+ threads per reply (default {ToolPool::DEFAULT_WORKERS}).
      # - +rounds:+ the most tool rounds one {Chat#complete} runs. Once
      #   that many rounds have their results, {Chat#complete} raises
      #   {ToolRoundLimitError} instead of asking the model again; the next
      #   {Chat#complete} carries on with a fresh count. {Chat#max_steps}
      #   still caps requests, quietly.
      # - +around:+ called as +around.call(call) { run }+ on the thread the
      #   call runs on, to set up what a worker thread does not inherit
      #   (+Thread.current[]+ state, a tenant). It must return the block's
      #   value.
      #
      # @return [self]
      # @raise [ArgumentError] for an unknown option or value
      # @example
      #   chat.with_tools(Weather, Search).with_tool_options(choice: :required)
      #   chat.with_tool_options(calls: 3, concurrency: :threads, workers: 2)
      #   chat.with_tool_options(around: ->(_call, &run) { Current.set(tenant: tenant, &run) })
      def with_tool_options(**options)
        unknown = options.keys - TOOL_OPTIONS
        raise ArgumentError, "unknown tool option #{unknown.first.inspect} (#{TOOL_OPTIONS.join(', ')})" if unknown.any?

        options.each { |name, value| apply_tool_option(name, value) }
        self
      end

      # The options {#with_tool_options} set, nil for those left at their
      # default.
      #
      # @return [Hash{Symbol => Object}]
      def tool_options
        { choice: settings.tool_choice, calls: settings.tool_calls, concurrency: @tool_concurrency,
          workers: @tool_workers, rounds: @tool_rounds, around: @around_tool_call }
      end

      # The call cap for one reply.
      #
      # @param value [Symbol, String, Integer, nil] +:many+, +:one+ or a
      #   positive Integer
      # @return [Integer, nil] nil for no cap
      # @raise [ArgumentError]
      def self.call_cap(value)
        case value
        when nil, :many, 'many' then nil
        when :one, 'one' then 1
        when Integer then value.positive? ? value : invalid_calls(value)
        else invalid_calls(value)
        end
      end

      # @param value [Integer, nil]
      # @return [Integer, nil]
      # @raise [ArgumentError] unless nil or a positive Integer
      def self.rounds(value)
        return value if value.nil? || (value.is_a?(Integer) && value.positive?)

        raise ArgumentError, "rounds must be a positive Integer, not #{value.inspect}"
      end

      # @api private
      def self.invalid_calls(value)
        raise ArgumentError, "calls must be :many, :one or a positive Integer, not #{value.inspect}"
      end

      private

      def apply_tool_option(name, value)
        case name
        when :choice then update_settings(tool_choice: ToolChoice.coerce(value))
        when :calls then update_settings(tool_calls: ChatToolOptions.call_cap(value))
        when :concurrency then @tool_concurrency = ToolPool.mode(value)
        when :workers then @tool_workers = ToolPool.workers(value)
        when :rounds then @tool_rounds = ChatToolOptions.rounds(value)
        when :around then @around_tool_call = value
        end
      end

      # The ids of the calls in +message+ past the call cap.
      def capped_call_ids(message)
        cap = settings.tool_calls
        cap ? message.tool_calls.drop(cap).map(&:id) : []
      end

      # The open calls of +turn+ ({ChatInput::OpenTurn}) past the call cap:
      # they are answered with an error, never run or asked about.
      def capped_calls(turn)
        capped = capped_call_ids(turn.message)
        turn.calls.select { |call| capped.include?(call.id) }
      end

      def capped_open_calls
        turn = ChatInput::OpenTurn.of(messages)
        turn ? capped_calls(turn) : []
      end

      def uncapped_open_calls = open_calls - capped_open_calls

      # Runs +items+ (+[call, state]+ pairs) as {#with_tool_options} says.
      #
      # @return [Hash{String => Object}] the block's values by call id
      def run_concurrently(items, &)
        around = @around_tool_call && ->((call, _), &run) { @around_tool_call.call(call, &run) }
        values = ToolPool.map(items, concurrency: @tool_concurrency, workers: @tool_workers,
                                     exclusive: ->((call, _)) { exclusive_call?(call) }, around: around, &)
        items.map { |call, _| call.id }.zip(values).to_h
      end

      # Raises once the replies since +start+ (an index into the history)
      # that asked for tools have spent the +rounds:+ limit; else
      # +:generate+.
      def generate_move(start)
        spent = @tool_rounds && messages.drop(start).count { |m| m.role == :assistant && m.tool_call? }
        raise ToolRoundLimitError, @tool_rounds if spent && spent >= @tool_rounds

        :generate
      end

      def exclusive_call?(call)
        handler = tool_handlers[call.name.to_s]
        handler.respond_to?(:exclusive?) && handler.exclusive? ? true : false
      end
    end
  end
end
