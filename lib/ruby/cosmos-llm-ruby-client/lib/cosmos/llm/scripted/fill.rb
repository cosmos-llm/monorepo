# frozen_string_literal: true

require 'json'
require 'cosmos/llm/block'
require 'cosmos/llm/cost_status'
require 'cosmos/llm/message'
require 'cosmos/llm/usage'

module Cosmos
  module Llm
    module Scripted
      # Gives a scripted reply what a provider's parse gives a real one: the
      # provider's call ids on tool calls, an origin on thinking, and +meta+
      # with +finish_reason+, +usage+, +model+ and +provider+.
      #
      # @api private
      module Fill
        module_function

        # @param message [Message] the scripted reply
        # @param request [CompletionRequest]
        # @param next_call_id [#call] gives +call_1+, +call_2+, ...
        # @param cost [Numeric, nil] the charged cost when the usage has none
        # @return [Message]
        def call(message, request, next_call_id:, cost: nil)
          model = request.model || MODEL
          origin = { provider: PROVIDER, model: model }
          content = message.content.map { |block| block(block, origin, next_call_id) }
          meta = message.meta.merge(finish_reason: message.meta[:finish_reason] || finish_reason(content),
                                    usage: priced(message.meta[:usage] || estimate(request, content), cost),
                                    model: model, provider: PROVIDER)
          Message.new(role: :assistant, content: content, meta: meta)
        end

        def block(block, origin, next_call_id)
          case block
          when Block::ToolUse then block.provider_id ? block : block.with(provider_id: next_call_id.call)
          when Block::Thinking, Block::RedactedThinking then block.origin ? block : block.with(origin: origin)
          else block
          end
        end

        def finish_reason(content) = content.any?(Block::ToolUse) ? 'tool_calls' : 'stop'

        def priced(usage, cost)
          return usage unless cost && usage.cost.nil?

          usage.with(cost: cost, cost_status: CostStatus.available)
        end

        # Four characters a token, as the Rust mock estimates: not accurate,
        # but a longer prompt or reply reports more tokens.
        def estimate(request, content)
          prompt = request.messages.sum { |m| tokens(message_text(m)) }
          completion = content.sum { |b| tokens(block_text(b)) }
          Usage.new(prompt_tokens: prompt, completion_tokens: completion, accounting: :inclusive,
                    source: :estimated, cost_status: CostStatus.not_metered)
        end

        def tokens(text) = text.empty? ? 0 : [(text.length / 4.0).ceil, 1].max

        def message_text(message)
          return message.content.sum('') { |b| block_text(b) } if message.is_a?(Message)

          content = Block.fetch(message, :content)
          content.is_a?(String) ? content : JSON.generate(content)
        end

        def block_text(block)
          case block
          when Block::Text, Block::Thinking, Block::ToolResult then block.text
          when Block::ToolUse then block.name + JSON.generate(block.input)
          else ''
          end
        end
      end
    end
  end
end
