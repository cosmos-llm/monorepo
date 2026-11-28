# frozen_string_literal: true

require 'cosmos/llm/human_input'
require 'cosmos/llm/tool_halt'

module Cosmos
  module Llm
    # Tool helpers (see +cosmos/llm/tool.rb+).
    module Tool
      # The approval and question IRs live in the client, next to the
      # +Chat+ that waits on them; these are the same classes.
      ApprovalRequest = Cosmos::Llm::ApprovalRequest
      ApprovalScope = Cosmos::Llm::ApprovalScope
      Decision = Cosmos::Llm::Decision
      ToolHints = Cosmos::Llm::ToolHints
      HumanInputRequest = Cosmos::Llm::HumanInputRequest
      UserAnswer = Cosmos::Llm::UserAnswer
      # What a tool returns to finish later ({Approvals#resume}).
      Task = Cosmos::Llm::ToolTask
      # What a tool returns to end the turn with its own result ({Tool.halt}).
      Halt = Cosmos::Llm::ToolHalt
      InputRequiredError = Cosmos::Llm::InputRequiredError

      # What an approval policy may be: never ask, or always ask.
      APPROVALS = %i[never always].freeze

      class << self
        # Asks the person from inside a tool (see
        # +Cosmos::Llm::HumanInput.ask+). In a +Chat+ the call pauses until
        # it is answered, then runs again from the top, so ask before you
        # act. Outside one it raises {InputRequiredError}.
        #
        # @param prompt [String]
        # @param options [Hash] +choices:+, +schema:+, +confirm:+, +key:+, +default:+, ...
        # @return [Object, nil] the answer, or nil when declined
        # @example
        #   seat = Cosmos::Llm::Tool.ask('Window or aisle?', choices: %w[window aisle])
        def ask(prompt, **) = Cosmos::Llm::HumanInput.ask(prompt, **)

        # A yes/no {ask}.
        #
        # @return [Boolean, nil]
        def confirm(prompt, **) = Cosmos::Llm::HumanInput.ask(prompt, confirm: true, **)

        # Ends the turn with +result+: return it from the tool. The call is
        # answered with +result+, and once the turn's other calls have
        # theirs, a +Chat+ stops without asking the model again
        # (+Chat#halted?+) and {Loop.run} ends with reason +:finished+, as
        # +Session#finish!+ does.
        #
        # @param result [String, Hash, Array, Outcome] what the tool would
        #   otherwise return
        # @return [Halt]
        # @example
        #   execute { |input| Cosmos::Llm::Tool.halt("Filed #{Tickets.open(input[:summary]).id}") }
        def halt(result = '') = Halt.new(content: result)

        # Coerces an approval setting: +:never+, +:always+, +true+, +false+ or
        # a callable.
        #
        # @param value [Symbol, String, Boolean, #call]
        # @return [Symbol, #call]
        # @raise [ArgumentError] for anything else
        def approval(value)
          return value if value.respond_to?(:call)
          return value ? :always : :never if [true, false].include?(value)

          value = value.to_sym
          raise ArgumentError, "approval must be :never, :always or a callable, got #{value.inspect}" unless
            APPROVALS.include?(value)

          value
        end
      end

      # Approvals, previews and resumable calls for a {Definition} (and, as
      # class macros, a {Base}). A +Cosmos::Llm::Chat+ reads them through
      # duck-typed methods: {#approval_required?}, {#approval_preview},
      # {#approval_hints} and {#resume_outcome}.
      module Approvals
        # The approval setting, or sets it: +:never+ (the default),
        # +:always+, or a block +{ |input, call| true/false }+ deciding per
        # call. A +Chat+ asks before running a call that needs approval.
        #
        # @param policy [Symbol, Boolean, #call, nil]
        # @return [Symbol, #call]
        # @example
        #   approval :always
        #   approval { |input| input['path'].start_with?('/') }
        def approval(policy = nil, &block)
          policy = block if block
          @approval = Tool.approval(policy) unless policy.nil?
          @approval || :never
        end

        # +requires_approval+ is +approval :always+; with a block, the block
        # decides per call; +requires_approval false+ is +:never+.
        #
        # @param yes [Boolean]
        # @return [Symbol, #call]
        def requires_approval(yes = true, &) # rubocop:disable Style/OptionalBooleanParameter
          approval(block_given? ? nil : yes, &)
        end

        # Whether this call needs an approval before it runs.
        #
        # @param input [Hash] the call's input
        # @param call [Object, nil]
        # @return [Boolean]
        def approval_required?(input = {}, call = nil)
          policy = approval
          return policy == :always if policy.is_a?(Symbol)

          verdict = policy.arity == 1 ? policy.call(input) : policy.call(input, call)
          verdict ? true : false
        end

        # Makes approvals single-use, for every call or (with a block) per
        # call: the approval is bound to that call's request (its id, input
        # and preview), checked again just before it runs and used once. A
        # chat's policy can deny such a call but not allow it, a remembered
        # approval never covers it, and +approve(remember: true)+ raises. A
        # sandbox escalation is the case in point.
        #
        # @param yes [Boolean]
        # @yield [input] decides per call
        # @return [Boolean, #call]
        # @example
        #   requires_approval { |input| input['sandbox'] }
        #   single_use_approval { |input| input['sandbox'] }
        def single_use_approval(yes = true, &block) # rubocop:disable Style/OptionalBooleanParameter
          @single_use = block || (yes ? true : false)
        end

        # Whether approvals of this call are single-use.
        #
        # @param input [Hash] the call's input
        # @return [Boolean]
        def approval_single_use?(input = {})
          rule = @single_use
          return rule == true unless rule.respond_to?(:call)

          rule.call(input) ? true : false
        end

        # Sets a block that summarizes a call for the approval prompt (the
        # command, a diff), or returns it.
        #
        # @yield [input]
        # @return [Proc, nil]
        def preview(&block)
          @preview_fn = block if block
          @preview_fn
        end

        # Sets a block that adds {ToolHints} fields for a call (such as
        # +paths+), or returns it.
        #
        # @yield [input]
        # @yieldreturn [Hash]
        # @return [Proc, nil]
        def hints(&block)
          @hints_fn = block if block
          @hints_fn
        end

        # @param input [Hash]
        # @return [Object, nil] the preview for this call
        def approval_preview(input = {}) = @preview_fn&.call(input)

        # The hints for this call: +read_only+ and +destructive+ from
        # {Definition#call_effect} (+:mutating+ counts as destructive),
        # merged with the {#hints} block's.
        #
        # @param input [Hash]
        # @return [ToolHints]
        def approval_hints(input = {})
          effect = call_effect(input)
          extra = @hints_fn ? @hints_fn.call(input).transform_keys(&:to_sym) : {}
          ToolHints.new(read_only: effect == :read_only, destructive: effect == :mutating, **extra)
        end

        # Sets how a call that returned a {Task} carries on: a block
        # +{ |task, input| }+ returning the result, or a Task to keep waiting.
        # A {Base} tool defines +resume(task, **input)+ instead.
        #
        # @yield [task, input]
        # @return [Proc, Method, nil]
        def resume(&block)
          @resume_handler = block if block
          @resume_handler
        end

        # Resumes a call paused on +task+, like {Definition#call_outcome}:
        # validated input, the timeout and +rescue_from+ apply.
        #
        # @param task [Task]
        # @param input [Hash]
        # @param call [Object, nil]
        # @return [Outcome, Task]
        def resume_outcome(task, input = {}, call = nil)
          unless @resume_handler
            return Outcome.error('error' => "Tool '#{name}' returned a task but has no resume handler")
          end

          Executor.outcome(self, input, call: call) do |validated|
            handler = @resume_handler
            handler.is_a?(Method) ? handler.call(task, **validated) : handler.call(task, validated)
          end
        end
      end
    end
  end
end
