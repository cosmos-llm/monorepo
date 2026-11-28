# frozen_string_literal: true

module Cosmos
  module Llm
    module HumanInput
      # How new questions are settled without a person, and the timeout a
      # request gets when it sets none. A {Chat} builds one from its
      # transcript and {ChatInput#with_human_input}; the Rust
      # +HumanInputGate+ does the same in one place.
      #
      # - +lookup+ is called with a {HumanInputRequest} and returns the
      #   cached values, or nil (the answer cache);
      # - +available+ false means nobody can be asked: a question with a
      #   default resolves to it (+responded_by: :default+), and the rest
      #   fail with {InputError} +:unavailable+;
      # - +default_timeout_ms+ / +on_timeout+ apply to requests without a
      #   +timeout_ms+.
      Resolver = Data.define(:lookup, :available, :default_timeout_ms, :on_timeout) do
        def initialize(lookup: nil, available: true, default_timeout_ms: nil, on_timeout: :abort)
          super(lookup: lookup, available: available ? true : false, default_timeout_ms: default_timeout_ms&.to_i,
                on_timeout: HumanInputRequest.enum(on_timeout, HumanInputRequest::ON_TIMEOUT, 'on_timeout'))
        end

        # +request+ with the default timeout applied when it sets none.
        #
        # @param request [HumanInputRequest]
        # @return [HumanInputRequest]
        def prepare(request)
          return request if request.timeout_ms || default_timeout_ms.nil?

          request.with(timeout_ms: default_timeout_ms, on_timeout: on_timeout)
        end

        # What settles a new question without asking, if anything.
        #
        # @param request [HumanInputRequest]
        # @return [HumanInputResponse, InputError, nil] nil to ask
        def settle(request)
          cached = lookup&.call(request)
          return HumanInputResponse.new(values: cached, responded_by: :cache) unless cached.nil?
          return nil if available
          return HumanInputResponse.new(values: request.default, responded_by: :default) unless request.default.nil?

          InputError.new(type: :unavailable)
        end
      end

      # The questions and answers of the call a tool is running for, and
      # what this run has asked so far.
      #
      # @api private
      class Asking
        # @return [String, nil]
        attr_reader :call_id

        # @return [Array<HumanInputRequest>] what earlier runs of the call asked
        attr_reader :questions

        # @param settled [Hash{String=>UserAnswer, HumanInputResponse, InputError}]
        #   what settled each recorded question, by id
        def initialize(call_id, questions, settled, resolver: nil)
          @call_id = call_id
          @questions = questions
          @settled = settled
          @resolver = resolver
          @asked = []
          @resolved = {}
        end

        # The next question: a choice, a confirmation, or a form (free
        # text unless +schema+ says otherwise).
        def request(prompt, choices:, schema:, confirm:, **options)
          id = "#{call_id || 'ask'}/#{@asked.size + 1}"
          options = { call_id: call_id, **options }
          request = if choices then HumanInputRequest.choice(id, prompt, choices, **options)
                    elsif confirm then HumanInputRequest.confirmation(id, prompt, **options)
                    else HumanInputRequest.form(id, prompt, schema || { 'type' => 'string' }, **options)
                    end
          @resolver ? @resolver.prepare(request) : request
        end

        # What settled +request+, asked as the next question:
        # +[:answer, UserAnswer]+ or +[:response, HumanInputResponse]+.
        # Raises {HumanInputError} for a question that got no usable answer,
        # and {InputRequiredError}, with every question so far, for one
        # that waits on a person.
        def resolve(request)
          recorded = @questions[@asked.size]
          found = recorded&.same_question?(request) ? @settled[recorded.id] : fresh_outcome(request)
          raise InputRequiredError.new([*@asked, request], resolved: @resolved) unless found

          @asked << request
          outcome(request, found)
        end

        private

        def fresh_outcome(request)
          found = @resolver&.settle(request)
          @resolved[request.id] = found if found
          found
        end

        def outcome(request, found)
          case found
          when UserAnswer then [:answer, found]
          when HumanInputResponse then [:response, found]
          else raise HumanInputError.new(found, request_id: request.id)
          end
        end
      end
    end
  end
end
