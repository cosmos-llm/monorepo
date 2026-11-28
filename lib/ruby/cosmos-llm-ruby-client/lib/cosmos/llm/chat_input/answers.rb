# frozen_string_literal: true

require 'cosmos/llm/human_input'

module Cosmos
  module Llm
    module ChatInput
      # How a {Chat} settles questions without asking, set with
      # {ChatInput#with_human_input}. Not part of the transcript: give it
      # again after {Chat.from_h}, as with the tools.
      #
      # @api private
      HumanInputSettings = Data.define(:cache, :project, :available, :default_timeout_ms, :on_timeout, :clock) do
        def initialize(cache: nil, project: nil, available: true, default_timeout_ms: nil, on_timeout: :abort, # rubocop:disable Metrics/ParameterLists
                       clock: nil)
          super
        end

        # @return [Integer] Unix milliseconds, from +clock+ when set
        def now_ms = clock ? clock.call.to_i : HumanInput.now_ms
      end

      # The answers a transcript holds, as an answer cache: the values a
      # person gave to earlier questions, found by the request's scope,
      # cache key and schema digest. A +:run+ question is answered only from
      # the current run (since the last user message); +:conversation+ and
      # +:project+ ones from anywhere in the chat. Answers given in other
      # chats come from a {HumanInput::MemoryAnswerCache} or another store.
      #
      # @api private
      module TranscriptAnswers
        module_function

        # @param messages [Array<Message>]
        # @param request [HumanInputRequest]
        # @return [Object, nil] the latest matching answer's values
        def find(messages, request)
          from = request.scope == :run ? run_start(messages) : 0
          messages.each_with_index.reverse_each do |message, index|
            break if index < from

            found = in_message(message, request)
            return found unless found.nil?
          end
          nil
        end

        # The index of the message that started the current run: the last
        # user message that is not a tool result.
        #
        # @param messages [Array<Message>]
        # @return [Integer]
        def run_start(messages) = messages.rindex { |m| m.role == :user && !m.tool_result? } || 0

        # @api private
        def in_message(message, request)
          (message.meta[CALL_STATE] || {}).each_value do |state|
            answers = CallState.answers(state)
            CallState.questions(state).reverse_each do |q|
              answer = answers[q.id]
              return answer.values if answer&.answered? && match?(q, request)
            end
          end
          nil
        end

        # @api private
        def match?(question, request)
          question.id != request.id && question.scope == request.scope &&
            question.cache_key == request.cache_key && question.schema_digest == request.schema_digest
        end
      end

      # The answer cache and timeout policy of a {Chat}.
      #
      # @api private
      module Answers
        # Settles questions without the person from the transcript and the
        # cache, applies the timeout policy, and asks when it cannot.
        #
        # @param cache [#get, #put, nil] a store shared across chats (a
        #   {HumanInput::MemoryAnswerCache}); the transcript is always one
        # @param project [String, nil] the project id +:project+ answers are
        #   kept under in +cache+
        # @param available [Boolean] false when nobody can be asked (a
        #   headless run): a question with a default resolves to it, the
        #   rest fail
        # @param default_timeout_ms [Integer, nil] for questions without one
        # @param on_timeout [Symbol] with +default_timeout_ms+
        # @param clock [#call, nil] Unix milliseconds now (for tests)
        # @return [self]
        def with_human_input(cache: nil, project: nil, available: true, default_timeout_ms: nil, # rubocop:disable Metrics/ParameterLists
                             on_timeout: :abort, clock: nil)
          @human_input = HumanInputSettings.new(cache: cache, project: project, available: available,
                                                default_timeout_ms: default_timeout_ms, on_timeout: on_timeout,
                                                clock: clock)
          input_resolver # checks on_timeout now
          self
        end

        # The ids the shared cache keys answers by: the run is this chat's id
        # and where the run began, the conversation the chat's id, the
        # project as given to {#with_human_input}.
        #
        # @return [HumanInput::ScopeIds]
        def input_scope_ids
          HumanInput::ScopeIds.new(run: "#{id}:#{TranscriptAnswers.run_start(messages)}", conversation: id,
                                   project: human_input_settings.project.to_s)
        end

        # The earliest time an open question times out, so a host knows when
        # to call {Chat#complete} again.
        #
        # @return [Integer, nil] Unix milliseconds
        def input_deadline_ms
          each_open_call.filter_map do |_call, state|
            question = CallState.unanswered(state)
            question&.deadline_ms(CallState.asked_at(state, question.id))
          end.min
        end

        private

        # Records an answer (a value, checked) or a {UserAnswer} for a
        # question, and keeps it in the shared cache.
        def record_answer(id, answer)
          question = pending_questions.find { |q| q.id == id && !q.approval? }
          raise ArgumentError, "the chat is not waiting on question #{id.inspect}" unless question

          answer = answered(question, answer)
          update_call_state(question.call_id) { |state| CallState.settle(state, id, answer) }
          remember_answer(question, answer)
          self
        end

        def answered(question, value)
          value.is_a?(UserAnswer) ? value : UserAnswer.answered(HumanInput.check_answer(question, value))
        end

        # Runs (or resumes) a call with what its questions were settled by.
        def run_asking(call, state)
          settled = CallState.answers(state).merge(CallState.responses(state), CallState.errors(state))
          HumanInput.asking(call.id, questions: CallState.questions(state), answers: settled,
                                     resolver: input_resolver) do
            run_or_resume(call, CallState.task(state))
          end
        end

        # Records what a paused call waits on: a task, or its questions and
        # what settled those this run settled without the person.
        def record_pause(call, kind, value, resolved = {})
          return update_call_state(call.id) { |s| s['task'] = value.to_h } if kind == :task

          now = human_input_settings.now_ms
          update_call_state(call.id) { |s| CallState.record_questions(s, value, resolved, now) }
        end

        def human_input_settings = @human_input || HumanInputSettings.new

        def input_resolver
          s = human_input_settings
          HumanInput::Resolver.new(lookup: ->(request) { cached_answer(request) }, available: s.available,
                                   default_timeout_ms: s.default_timeout_ms, on_timeout: s.on_timeout)
        end

        def cached_answer(request)
          return nil if request.approval?

          found = TranscriptAnswers.find(messages, request)
          return found unless found.nil?

          key = store_key(request)
          key && human_input_settings.cache.get(key)
        end

        def store_key(request)
          return nil unless human_input_settings.cache

          key = HumanInput::CacheKey.for_request(request, input_scope_ids)
          key.scope_id.empty? ? nil : key
        end

        # Keeps an answer the person gave in the shared cache.
        def remember_answer(question, answer)
          key = answer.answered? && store_key(question)
          human_input_settings.cache.put(key, answer.values) if key
        end

        # What settles the question +state+ waits on without the person, now:
        # the answer cache, the default when nobody can be asked, or its
        # timeout once past the deadline.
        def settlement(state, resolver = input_resolver)
          question = CallState.unanswered(state)
          return nil unless question

          resolver.settle(question) || timed_out(question, state)
        end

        def timed_out(question, state)
          deadline = question.deadline_ms(CallState.asked_at(state, question.id))
          question.timed_out if deadline && human_input_settings.now_ms >= deadline
        end

        # The question an open call waits on, unless something settles it now.
        def waiting_question(state, resolver = input_resolver)
          question = CallState.unanswered(state)
          question unless question.nil? || settlement(state, resolver)
        end

        # Records what settles each open question that no longer needs the
        # person, so the calls run again.
        def settle_open_questions
          resolver = input_resolver
          each_open_call.each do |call, state|
            found = settlement(state, resolver)
            next unless found

            id = CallState.unanswered(state).id
            update_call_state(call.id) { |s| CallState.settle(s, id, found) }
          end
        end
      end
    end
  end
end
