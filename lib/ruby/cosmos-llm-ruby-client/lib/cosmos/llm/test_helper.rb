# frozen_string_literal: true

require 'monitor'

require 'cosmos/llm'
require 'cosmos/llm/scripted'
require 'cosmos/llm/providers/scripted'

module Cosmos
  module Llm
    # Scripts what the model replies, so a test runs the real client, tool
    # loop and streaming with no provider, API key or HTTP fixture.
    #
    #   require 'cosmos/llm/test_helper'
    #
    #   class WeatherAgentTest < Minitest::Test
    #     include Cosmos::Llm::TestHelper
    #
    #     def test_answers
    #       stub_replies tool_call(:weather, city: 'Berlin'), 'It is sunny.'
    #
    #       result = Cosmos::Llm::Tool::Loop.run(client: Cosmos::Llm.new(:openai, model: 'gpt-4o'),
    #                                            tools: [weather], user: 'Weather in Berlin?')
    #
    #       assert_equal 'It is sunny.', result[:text]
    #     end
    #   end
    #
    # While replies are stubbed, every registered provider slug (+:openai+,
    # +:anthropic+, ...) builds a {Providers::Scripted}, so code that makes
    # its own client is covered too; +intercept: false+ leaves them alone
    # and only +:scripted+ answers. Clients built before the stub keep
    # their real provider.
    #
    # Without a block the stub lasts until {#clear_replies} or the end of the
    # test (Minitest +after_teardown+, or an RSpec +after+ hook when
    # included there). With a block it lasts for the block, and a block that
    # leaves replies unused raises {Scripted::UnusedRepliesError}.
    #
    # A request past the last reply raises {Scripted::ExhaustedError}; the
    # last reply is never repeated.
    module TestHelper
      @lock = Monitor.new
      @stubs = []
      @saved = nil

      class << self
        # @api private
        def included(base)
          super
          base.after { clear_replies } if base.respond_to?(:after)
        end

        # @api private
        def start(script, intercept:)
          @lock.synchronize do
            Providers::Scripted.activate(script)
            intercept_providers if intercept
            @stubs << [script, intercept]
          end
        end

        # @api private
        def stop(script)
          @lock.synchronize do
            index = @stubs.rindex { |s, _| s.equal?(script) }
            return unless index

            _, intercepted = @stubs.delete_at(index)
            Providers::Scripted.deactivate(script)
            restore_providers if intercepted && @stubs.none? { |_, i| i }
          end
        end

        # @api private
        def stop_all
          @lock.synchronize { @stubs.reverse.map(&:first).each { |script| stop(script) } }
        end

        # Runs the block, then ends +script+'s stub. A block that returns
        # with steps left raises {Scripted::UnusedRepliesError}.
        #
        # @api private
        def scoped(script)
          result = yield
          raise Scripted::UnusedRepliesError, "#{script.remaining} scripted reply(s) not used" unless script.done?

          result
        ensure
          stop(script)
        end

        private

        def intercept_providers
          @saved ||= [Providers.registry.dup, Providers.registry_aliases.dup]
          Providers.registry.transform_values! { Providers::Scripted }
          Providers.registry_aliases.transform_values! { Providers::Scripted }
        end

        def restore_providers
          registry, aliases = @saved
          Providers.registry.replace(registry)
          Providers.registry_aliases.replace(aliases)
          @saved = nil
        end
      end

      # Makes the model answer with +steps+, in order.
      #
      # @param steps [Array] replies: a String, {#reply}, {#tool_call},
      #   {#error}, {#chunks}, ... (see {Scripted.step})
      # @param chunking [Symbol, Integer] how replies are cut into stream
      #   chunks (see {Scripted::Script})
      # @param interval [Numeric, nil] seconds before each streamed chunk
      # @param cost [Numeric, nil] the charged cost of each reply whose usage
      #   has none
      # @param intercept [Boolean] whether every provider slug answers from
      #   the script, or only +:scripted+
      # @yield [script] the stub lasts for the block when one is given
      # @return [Scripted::Script, Object] the script, or the block's value
      # @raise [Scripted::UnusedRepliesError] when the block leaves replies unused
      # @example
      #   stub_replies 'Hello there', cost: 0.01
      #   stub_replies(error(:rate_limit), 'Second try.') { |script| ... }
      def stub_replies(*steps, chunking: :per_word, interval: nil, cost: nil, intercept: true)
        script = Scripted::Script.new(*steps, chunking: chunking, interval: interval, cost: cost)
        TestHelper.start(script, intercept: intercept)
        return script unless block_given?

        TestHelper.scoped(script) { yield script }
      end

      # Ends every stub this or any test started.
      #
      # @return [void]
      def clear_replies
        TestHelper.stop_all
      end

      # @api private
      def after_teardown
        super
      ensure
        clear_replies
      end

      # @return [Scripted::Script, nil] the active script
      def scripted_replies = Providers::Scripted.active

      # @see Scripted.reply
      def reply(*parts, **options) = Scripted.reply(*parts, **options)

      # @see Scripted.tool_call
      def tool_call(name, input = nil, **arguments) = Scripted.tool_call(name, input, **arguments)

      # @see Scripted.thinking
      def thinking(text, signature: nil) = Scripted.thinking(text, signature: signature)

      # @see Scripted.usage
      def usage(**fields) = Scripted.usage(**fields)

      # @see Scripted.error
      def error(what = ServerError, message = nil, **options) = Scripted.error(what, message, **options)

      # @see Scripted.chunks
      def chunks(*list) = Scripted.chunks(*list)
    end
  end
end
