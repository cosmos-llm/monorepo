# frozen_string_literal: true

require 'json'
require 'cosmos/llm/errors'
require 'cosmos/llm/message'
require 'cosmos/llm/stream_chunk'
require 'cosmos/llm/usage'

module Cosmos
  module Llm
    # Scripted model replies, for tests that should not need HTTP fixtures.
    #
    # A script is a list of steps, consumed one per request:
    #
    # - a {Message} (an assistant reply: text, thinking and tool calls, with
    #   +meta[:finish_reason]+ and +meta[:usage]+ when the test cares);
    # - {Chunks}: stream chunks sent as they are;
    # - {Fail}: an error, raised before the reply or after part of it has
    #   streamed.
    #
    # {Providers::Scripted} serves a {Script}; {TestHelper#stub_replies}
    # sets one up for a test. The builders here ({.reply}, {.tool_call},
    # {.thinking}, {.usage}, {.error}, {.chunks}) are also the test helper's.
    #
    # Mirrors the Rust +MockProvider+ (+providers/mock.rs+): steps run in
    # order, a request past the end raises {ExhaustedError} instead of
    # repeating the last reply, tool calls get the ids +call_1+, +call_2+,
    # ..., and a streamed reply adds up to the same message a non-streamed
    # one returns.
    #
    # @example
    #   script = Cosmos::Llm::Scripted::Script.new(
    #     Cosmos::Llm::Scripted.tool_call(:weather, city: 'Berlin'),
    #     'It is sunny.'
    #   )
    #   client = Cosmos::Llm.new(:scripted, script: script)
    module Scripted
      # The model name replies report when the request names none.
      MODEL = 'scripted-model'

      # The provider slug replies report.
      PROVIDER = 'scripted'

      # A request arrived after every step was used.
      class ExhaustedError < ConfigurationError; end

      # A {TestHelper#stub_replies} block ended with steps left over.
      class UnusedRepliesError < ConfigurationError; end

      class << self
        # An assistant reply.
        #
        # @param parts [Array<String, Block, Usage>] text, blocks
        #   ({.tool_call}, {.thinking}, ...) and at most one {Usage}, in order
        # @param finish_reason [String, nil] defaults to +"tool_calls"+ when
        #   the reply calls a tool, else +"stop"+
        # @param usage [Usage, Hash, nil] defaults to an estimate
        # @return [Message]
        # @example
        #   Scripted.reply(Scripted.thinking('Check first.'), 'Let me look.', Scripted.tool_call(:search, q: 'x'))
        def reply(*parts, finish_reason: nil, usage: nil)
          parts = parts.flatten
          usage ||= parts.find { |p| p.is_a?(Usage) }
          content = parts.reject { |p| p.is_a?(Usage) }
          meta = { finish_reason: finish_reason, usage: usage && Usage.coerce(usage) }.compact
          Message.new(role: :assistant, content: content, meta: meta)
        end

        # A tool call, for {.reply} or as a step of its own.
        #
        # @param name [Symbol, String] the tool
        # @param input [Hash, nil] the arguments as one hash (use this when an
        #   argument is called +id+)
        # @param id [String, nil] the provider's call id; +call_1+, +call_2+,
        #   ... in script order when nil
        # @param arguments [Hash] the arguments, as keywords
        # @return [Block::ToolUse]
        def tool_call(name, input = nil, id: nil, **arguments)
          args = (input || {}).merge(arguments).transform_keys(&:to_s)
          Block::ToolUse.new(name: name.to_s, input: args, provider_id: id)
        end

        # @param text [String]
        # @param signature [String, nil]
        # @return [Block::Thinking]
        def thinking(text, signature: nil) = Block::Thinking.new(text: text, signature: signature)

        # The usage a reply reports, as if the provider had reported it.
        #
        # @param fields [Hash] {Usage} fields (+prompt_tokens:+, +cost:+, ...)
        # @return [Usage]
        def usage(**fields)
          Usage.new(source: :provider, **fields)
        end

        # A failing request.
        #
        # +what+ is an error class (+RateLimitError+, or any of +errors.rb+),
        # an exception, or a {Failure::CATEGORIES} name. A category gives the
        # error class that stands for it, with a message from the shared
        # error pattern table when the class alone does not say it, so
        # {Failure.classify_error} reads the category back:
        # +error(:context_length)+ is an {InvalidRequestError} whose message
        # is a context overflow.
        #
        # @param what [Class, Exception, Symbol]
        # @param message [String, nil]
        # @param after [String, Message, Array, nil] a reply that streams first
        # @param retry_after [Numeric, nil] seconds
        # @param status [Integer, nil]
        # @return [Fail]
        # @raise [ArgumentError] for a category no error stands for
        #   (+:aborted+, +:limit_reached+, ...); +:cancelled+ is a {CancelledError}
        def error(what = ServerError, message = nil, after: nil, retry_after: nil, status: nil)
          if what.is_a?(Symbol) || what.is_a?(String)
            what, default = category_error(what)
            message ||= default
          end
          Fail.new(error: what, message: message, after: after, retry_after: retry_after, status: status)
        end

        # @param list [Array<StreamChunk, Hash>]
        # @return [Chunks]
        def chunks(*list) = Chunks.new(chunks: list.flatten)

        # Coerces one script step: a String is a text reply, a {Block} or a
        # list of them a reply, a list of {StreamChunk}s {Chunks}, an error
        # class, exception or category a {Fail}, and a Hash the tagged shape
        # {Message#to_h}, {Chunks#to_h} or {Fail#to_h} write.
        #
        # @param value [Object]
        # @return [Message, Chunks, Fail]
        def step(value)
          case value
          when Message, Chunks, Fail then value
          when Hash then from_h(value)
          when Array then array_step(value)
          else scalar_step(value)
          end
        end

        # Reads a step from its tagged hash: +type+ +chunks+ or +error+, or
        # else a message (+role+ defaults to assistant).
        #
        # @param hash [Hash] string or symbol keys
        # @return [Message, Chunks, Fail]
        def from_h(hash)
          hash = hash.transform_keys(&:to_s)
          case hash['type']
          when 'chunks' then Chunks.new(chunks: hash['chunks'])
          when 'error' then error_from_h(hash)
          else Message.from_h({ 'role' => 'assistant' }.merge(hash))
          end
        end

        # Sets +retry_after+ and +status+ readers on an exception, which
        # {Failure.retry_after_ms} and {Failure.http_status} read.
        #
        # @api private
        def annotate(exception, retry_after: nil, status: nil)
          exception.define_singleton_method(:retry_after) { retry_after } if retry_after
          exception.define_singleton_method(:status) { status } if status
          exception
        end

        # The error class that stands for +category+, and a message the
        # pattern table classifies as it.
        #
        # @api private
        def category_error(category)
          category = Llm::Failure.category(category)
          rule = Llm::Failure.matcher.table.rules.find { |r| r.category == category }
          klass = variant_class(category.to_s) || (rule && refining_class(category))
          raise ArgumentError, "no error stands for failure category #{category.inspect}" unless klass

          [klass, rule&.examples&.first]
        end

        private

        def variant_class(variant)
          name, = Llm::Failure::VARIANTS.find do |n, v|
            v == variant && n.start_with?('Cosmos::Llm::') && n != 'Cosmos::Llm::Error'
          end
          name && Object.const_get(name)
        end

        # The most specific class the pattern table may refine to +category+:
        # a 400 for a context overflow, a generic API error for the rest.
        def refining_class(category)
          variant, = Llm::Failure::REFINABLE.find { |_, allowed| allowed != :all && allowed.include?(category) }
          variant_class(variant || 'api')
        end

        def scalar_step(value)
          return reply(value) if value.is_a?(String) || Block.block?(value)
          return error(value) if value.is_a?(Exception) || value.is_a?(Symbol)
          return error(value) if value.is_a?(Class) && value <= Exception

          invalid_step(value)
        end

        def array_step(list)
          list.all?(StreamChunk) && !list.empty? ? chunks(list) : reply(*list)
        end

        def error_from_h(hash)
          error(Object.const_get(hash['error']), hash['message'], after: hash['after'],
                                                                  retry_after: hash['retry_after'],
                                                                  status: hash['status'])
        end

        def invalid_step(value)
          raise ArgumentError, "cannot script #{value.inspect}: give a String, a Message, blocks, " \
                               'StreamChunks, an error class or a step hash'
        end
      end
    end
  end
end

require 'cosmos/llm/scripted/steps'
require 'cosmos/llm/scripted/script'
require 'cosmos/llm/scripted/response'
