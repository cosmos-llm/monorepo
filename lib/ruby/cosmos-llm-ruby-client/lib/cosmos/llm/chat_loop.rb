# frozen_string_literal: true

require 'cosmos/llm/history'
require 'cosmos/llm/instrumentation'

module Cosmos
  module Llm
    # The agent loop of a {Chat} as separate verbs, so a caller can run one
    # model turn in one job and the tools in another, look at a reply
    # before its tools run, or hand the chat to another agent mid-loop.
    #
    # - {#ask_later} adds a user message and does nothing else;
    # - {#generate} makes exactly one request and runs no tools;
    # - {#run_tools} runs what the open calls allow, and asks nothing;
    # - {#step} does whichever of those comes next ({#phase});
    # - {#complete} steps until the chat is complete, waits, or halts;
    # - {#ask} is {#ask_later} then {#complete}.
    #
    # **Nothing is stored besides the transcript.** {#phase} is read from the
    # messages ({ChatInput::OpenTurn}, +meta[:call_state]+ and the
    # +meta[:turn_end]+ of tool results), so a chat saved after {#generate}
    # and restored elsewhere ({Chat.from_h}) picks up with {#run_tools}.
    #
    # @example One turn per job
    #   chat.ask_later('Summarize the open tickets').generate
    #   saved = chat.to_json
    #   # ...in another job:
    #   chat = Cosmos::Llm::Chat.from_h(JSON.parse(saved)).with_tools(*tools)
    #   chat.run_tools
    #   chat.complete
    module ChatLoop
      # What {#phase} can be.
      PHASES = %i[needs_generate needs_tools waiting tool_calls complete halted aborted cancelled].freeze

      # Appends a user message and runs {#complete}.
      #
      # @param content [String, Array<Block>, Message] a {Message} is added as it is
      # @param with [Object, Array, nil] attachments: paths, URLs, IOs,
      #   bytes, hashes or blocks ({Attachment.from}); they go before the
      #   text
      # @yield [StreamChunk] streams when given
      # @return [Message, nil] as for {#complete}
      # @raise [HistoryError] (+:dangling_tool_use+) while tool calls are open
      # @raise [AttachmentError] for an attachment that cannot be read
      # @example
      #   chat.ask('What is in this picture?', with: 'shot.png')
      #   chat.ask('Compare them', with: ['spec.pdf', 'https://example.com/v2.pdf'])
      def ask(content, with: nil, &)
        ask_later(content, with: with)
        complete(&)
      end

      # Appends a user message and does nothing else.
      #
      # @param content [String, Array<Block>, Message]
      # @param with [Object, Array, nil] attachments, as for {#ask}
      # @return [self]
      # @raise [HistoryError] (+:dangling_tool_use+) while tool calls are
      #   open: a user message after them would make the history invalid.
      #   Answer, approve or decline them first.
      def ask_later(content, with: nil)
        refuse_open_calls!('add a user message')
        message = content.is_a?(Message) ? content : Message.user(content)
        add_message(with.nil? ? message : in_context { with_attachments(message, with) })
      end

      # Requests one reply to the history as it stands and appends it. Its
      # tool calls are not run; that is {#run_tools}.
      #
      # @yield [StreamChunk] streams when given
      # @return [Message] the reply
      # @raise [HistoryError] (+:dangling_tool_use+) while tool calls are open
      def generate(&)
        refuse_open_calls!('generate')
        in_context { cancellable { Instrumentation.with_context(chat_id: id) { request(&) } } }
      end

      # Runs what the open calls of the last turn allow, as {#complete}
      # would, and asks nothing: calls that need nothing run, approved ones
      # run, declined ones get their error result, tasks are resumed once
      # and calls waiting on a person are left. Calls the chat has no
      # handler for are left for {Chat#add_tool_result}. Does nothing when
      # no calls are open.
      #
      # @return [self]
      def run_tools
        return self if pending_tool_calls.empty?

        in_context { cancellable { Instrumentation.with_context(chat_id: id) { run_open_calls } } }
        self
      end

      # Makes the next move ({#phase}): runs the open calls
      # (+:needs_tools+, or +:waiting+ on a task) or requests a reply
      # (+:needs_generate+).
      #
      # @yield [StreamChunk] streams when given
      # @return [Message, nil] the reply, the last tool result added, or nil
      #   when there was nothing to do or nothing changed
      def step(&)
        in_context do
          cancellable do
            case phase
            when :needs_generate then generate(&)
            when :needs_tools then tools_move
            when :waiting then pending_tasks.empty? ? nil : tools_move
            end
          end
        end
      end

      # Each verb here can be stopped from another thread with
      # {ChatCancel#cancel}; it then raises {CancelledError} and leaves a
      # valid history.
      #
      # Steps until the chat is complete, waits on a person or a task
      # ({#waiting?}), halts, or has made +max_steps+ requests. With a
      # +rounds:+ limit ({ChatToolOptions#with_tool_options}) it raises
      # {ToolRoundLimitError} rather than ask the model again after that
      # many replies with tool calls; the transcript stays valid. Each call
      # resumes pending tasks once. A history that ends in runnable calls
      # (a resumed chat) has them run first. Calls without a handler stop
      # it ({#phase} +:tool_calls+).
      #
      # Sends a +chat+ event when done, and +tool_call+ events for the tools
      # it runs; the +request+ and +usage+ events of its requests carry this
      # chat's +chat_id+ and the request's +turn+ (from 1) in their context.
      #
      # @yield [StreamChunk] streams when given
      # @return [Message, nil] the result of the halting tool when a tool
      #   halted, else the last assistant message (the one whose calls wait,
      #   when the chat waits)
      def complete(&)
        in_context { Instrumentation.chat(self) { cancellable { fallback_run { complete_steps(messages.size, &) } } } }
      end

      # What the chat would do next, read from the transcript:
      #
      # - +:needs_generate+: the last message wants a reply;
      # - +:needs_tools+: an open call can run now (it needs nothing, or its
      #   decision is recorded);
      # - +:waiting+: open calls wait on a person or a task, and none can run;
      # - +:tool_calls+: the open calls left have no handler; answer them
      #   with {Chat#add_tool_result};
      # - +:complete+: the model has answered (or the chat is empty);
      # - +:halted+: a tool ended the turn ({ToolHalt});
      # - +:aborted+: the person aborted the turn;
      # - +:cancelled+: the turn was cancelled ({ChatCancel#cancel}) while
      #   its tools ran.
      #
      # @return [Symbol] one of {PHASES}
      def phase
        turn = ChatInput::OpenTurn.of(messages)
        return settled_phase(turn) if turn.nil? || turn.calls.empty?
        return :needs_tools if runnable_now?
        return :waiting if waiting?

        :tool_calls
      end

      # Whether nothing is left to do until a new message: the model has
      # answered, a tool halted, or the turn was aborted or cancelled.
      #
      # @return [Boolean]
      def complete? = %i[complete halted aborted cancelled].include?(phase)

      # Whether a tool ended the turn ({ToolHalt}).
      #
      # @return [Boolean]
      def halted? = phase == :halted

      # The calls of the last assistant message that have no result yet.
      #
      # @return [Array<Block::ToolUse>]
      def pending_tool_calls = ChatInput::OpenTurn.of(messages)&.calls || []

      private

      # The moves of {#complete}, until {#next_move} says to stop.
      def complete_steps(start, &)
        requests = 0
        last = nil
        while (move = next_move(requests, last, start))
          requests += 1 if move == :generate
          Instrumentation.with_context(turn: requests.positive? ? requests : nil) { make(move, &) }
          last = move
        end
        turn_result
      end

      # The move {#complete} makes next, or nil to stop. Tools never run
      # twice in a row: a second pass would change nothing, so a call that
      # is still waiting ends the loop. +start+ is where this {#complete}
      # began in the history, for the +rounds:+ limit.
      def next_move(requests, last, start)
        return nil if requests >= max_steps

        case (now = phase)
        when :needs_generate then generate_move(start)
        when :needs_tools, :waiting then :tools if last != :tools && (now == :needs_tools || !pending_tasks.empty?)
        end
      end

      def make(move, &)
        move == :generate ? request(&) : run_open_calls
      end

      def tools_move
        before = messages.size
        run_tools
        messages.size > before ? messages.last : nil
      end

      def settled_phase(turn)
        last = messages.last
        return :needs_generate if last && last.role != :assistant && !turn
        return :complete if last.nil? || last.role == :assistant

        turn_end(turn) || :needs_generate
      end

      # +:halted+ or +:aborted+ when a result after +turn+ ended it.
      def turn_end(turn)
        ends = messages.drop(turn.index + 1).filter_map { |m| m.meta[ChatInput::TURN_END]&.to_s }
        return :aborted if ends.include?(ChatInput::TURN_ABORTED)
        return :cancelled if ends.include?(ChatCancel::TURN_CANCELLED)

        :halted if ends.include?(ChatInput::HALTED)
      end

      def runnable_now?
        return true unless capped_open_calls.empty?

        gate = input_gate
        each_open_call.any? do |call, state|
          gate.decision(call, state) && !ChatInput::CallState.unanswered(state) && !ChatInput::CallState.task(state)
        end
      end

      def turn_result
        if halted?
          turn = ChatInput::OpenTurn.of(messages)
          return messages.drop(turn.index + 1).find { |m| m.meta[ChatInput::TURN_END].to_s == ChatInput::HALTED }
        end

        messages.reverse_each.find { |m| m.role == :assistant }
      end

      # +message+ with the blocks for +sources+ before its content. A URL
      # whose type its name does not tell is fetched through the client.
      def with_attachments(message, sources)
        fetcher = @client.respond_to?(:attachment_fetcher) ? @client.attachment_fetcher : nil
        blocks = Attachment.blocks(sources, fetcher: fetcher)
        message.with(content: [*blocks, *message.content])
      end

      def refuse_open_calls!(action)
        calls = pending_tool_calls
        return if calls.empty?

        raise HistoryError.new(:dangling_tool_use,
                               "cannot #{action} while tool call #{calls.first.id} has no result " \
                               "(phase #{phase}); run, answer or decline the open calls first",
                               id: calls.first.id)
      end
    end
  end
end
