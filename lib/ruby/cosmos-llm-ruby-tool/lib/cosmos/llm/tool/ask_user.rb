# frozen_string_literal: true

require 'json'
require 'cosmos/llm/human_input'

module Cosmos
  module Llm
    # See {Cosmos::Llm::Tool}.
    module Tool
      HumanInputResponse = Cosmos::Llm::HumanInputResponse
      InputError = Cosmos::Llm::InputError
      HumanInputError = Cosmos::Llm::HumanInputError
      Questionnaire = Cosmos::Llm::HumanInput::Questionnaire
      Question = Cosmos::Llm::HumanInput::Question
      Confirmations = Cosmos::Llm::HumanInput::Confirmations
      MemoryAnswerCache = Cosmos::Llm::HumanInput::MemoryAnswerCache

      # The name of the tool {Tool.ask_user_tool} builds.
      ASK_USER_TOOL = 'ask_user'

      # How the +ask_user+ tool lowers its arguments into a question
      # (as the Rust +request_from_args+).
      #
      # @api private
      module AskUser
        KINDS = %w[form choice confirmation].freeze
        SCOPES = %w[run conversation project].freeze

        module_function

        # @param args [Hash] the call's input (symbol keys)
        # @return [HumanInputResponse]
        # @raise [ArgumentError] for unusable arguments
        def respond(args)
          options = args[:options]&.map { |o| o.is_a?(String) ? o : JSON.generate(o) }
          ask = { key: args[:key], scope: scope(args[:scope]) }.compact
          case kind(args[:kind], options)
          when 'choice' then Cosmos::Llm::HumanInput.respond(args[:prompt], choices: options, **ask)
          when 'confirmation' then Cosmos::Llm::HumanInput.respond(args[:prompt], confirm: true, **ask)
          else Cosmos::Llm::HumanInput.respond(args[:prompt], schema: args[:schema] || {}, **ask)
          end
        end

        def kind(kind, options)
          kind = kind&.to_s || (options ? 'choice' : 'form')
          raise ArgumentError, "unknown kind #{kind.inspect}" unless KINDS.include?(kind)
          raise ArgumentError, 'a choice needs options' if kind == 'choice' && options.nil?

          kind
        end

        def scope(scope)
          return nil if scope.nil?
          raise ArgumentError, "unknown scope #{scope.inspect}" unless SCOPES.include?(scope.to_s)

          scope.to_sym
        end
      end

      class << self
        # The +ask_user+ tool: the model asks the person one question, and
        # the call waits for the answer. In a +Chat+ the call pauses
        # (+Chat#pending_questions+) and runs again once it is answered,
        # settled from the answer cache or timed out
        # (+Chat#with_human_input+).
        #
        # Arguments, as the Rust tool's: +prompt+ (required), +kind+
        # (+form+, +choice+, +confirmation+; +choice+ when +options+ is
        # given, else +form+), +options+, +schema+ (a JSON Schema for a
        # form; absent accepts anything), +key+ (a stable name, so a repeat is
        # answered from the cache) and +scope+ (+run+, +conversation+,
        # +project+). The result is the {HumanInputResponse} as JSON; a decline,
        # a timeout under +:abort+ or nobody to ask is an error result naming
        # why. The tool is read-only: asking changes nothing.
        #
        # @return [Definition]
        # @example
        #   chat.with_tools(Cosmos::Llm::Tool.ask_user_tool)
        def ask_user_tool
          Definition.new(ASK_USER_TOOL) do
            description 'Ask the user a question and wait for the answer. Use it when you need a decision or a ' \
                        'fact only the user has; do not use it for things you can find out yourself. Give ' \
                        '`options` for a choice, or a JSON `schema` for a form. Give a stable `key` for a ' \
                        'question you may ask again.'
            parameter :prompt, type: :string, required: true, description: 'The question'
            parameter :kind, type: :string, enum: AskUser::KINDS, description: 'form, choice or confirmation'
            parameter :options, type: :array, items: :string, description: 'The choices (for kind choice)'
            parameter :schema, type: :object, description: 'A JSON Schema for the answer (for kind form)'
            parameter :key, type: :string,
                            description: 'A stable name for the question, so a repeat is answered from earlier'
            parameter :scope, type: :string, enum: AskUser::SCOPES,
                              description: 'How long the answer holds: run, conversation or project'
            effect :read_only
            execute do |args|
              AskUser.respond(args).to_h
            rescue HumanInputError, ArgumentError => e
              Outcome.error(e.message)
            end
          end
        end
      end
    end
  end
end
