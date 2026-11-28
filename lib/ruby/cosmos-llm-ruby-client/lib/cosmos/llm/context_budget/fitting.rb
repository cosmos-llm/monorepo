# frozen_string_literal: true

require 'json'
require 'cosmos/llm/message'

module Cosmos
  module Llm
    class ContextBudget
      # One {ContextBudget#fit}: the per-result cut, then the per-request
      # trim. Works on copies; the messages given are not changed.
      #
      # @api private
      class Fitting
        # @param budget [ContextBudget]
        # @param window [Integer, nil]
        # @param fixed_chars [Integer]
        def initialize(budget, window, fixed_chars)
          @budget = budget
          @window = window
          @fixed = fixed_chars
          @truncated = []
          @left_out = []
        end

        # @param messages [Array<Message>]
        # @return [Fit]
        def run(messages)
          before = tokens(messages)
          fitted = trim_request(cap_results(messages))
          Fit.new(messages: fitted, truncated: @truncated.uniq, left_out: @left_out, tokens_before: before,
                  tokens_after: tokens(fitted))
        end

        private

        def chars(name)
          limit = @budget.tokens(name, window: @window)
          limit && (limit * @budget.chars_per_token)
        end

        def total(messages) = @fixed + messages.sum { |m| size_of(m.content) }

        def tokens(messages) = (total(messages) / @budget.chars_per_token.to_f).ceil

        # Every result over +per_result+, cut.
        def cap_results(messages)
          limit = chars(:per_result)
          limit ? map_results(messages) { |block| cut(block, limit) } : messages
        end

        # The request under +per_request+: the oldest results the model has
        # seen left out in steps, then the latest round's cut to share what
        # room is left.
        def trim_request(messages)
          limit = chars(:per_request)
          return messages unless limit && total(messages) > limit

          latest = messages.rindex { |m| m.role == :assistant } || -1
          messages = leave_out(messages, latest, total(messages) - limit)
          over = total(messages) - limit
          over.positive? ? share_room(messages, latest, over) : messages
        end

        # Leaves out the oldest results before +latest+ until +excess+
        # characters are freed, the count rounded up to the step.
        def leave_out(messages, latest, excess)
          seen = results(messages).filter_map { |index, block| block if index < latest && saves(block).positive? }
          dropped = seen.first(stepped(needed(seen, excess), seen.size)).map(&:tool_use_id)
          @left_out.concat(dropped)
          map_results(messages) { |block| dropped.include?(block.tool_use_id) ? stand_in(block) : block }
        end

        def stepped(count, most) = [(count.to_f / @budget.step).ceil * @budget.step, most].min

        def needed(seen, excess)
          freed = 0
          index = seen.index { |block| (freed += saves(block)) >= excess }
          index ? index + 1 : seen.size
        end

        # Cuts the results after +latest+ so that together they are +over+
        # characters smaller, each in proportion to its size.
        def share_room(messages, latest, over)
          limits = room_shares(results(messages).filter_map { |index, block| block if index > latest }, over)
          map_results(messages) do |block|
            limits.key?(block.tool_use_id) ? cut(block, limits[block.tool_use_id]) : block
          end
        end

        # Each fresh result's character limit, by call id.
        def room_shares(fresh, over)
          sum = fresh.sum { |block| text_size(block) }
          return {} if sum.zero?

          keep = [sum - over, 0].max
          fresh.to_h { |block| [block.tool_use_id, keep * text_size(block) / sum] }
        end

        def results(messages)
          messages.each_with_index.flat_map { |m, index| m.tool_results.map { |block| [index, block] } }
        end

        # +messages+ with each tool result block replaced by the block's
        # value; messages without a change are kept as they are.
        def map_results(messages)
          messages.map do |message|
            next message unless message.tool_result?

            content = message.content.map { |block| block.is_a?(Block::ToolResult) ? yield(block) : block }
            content == message.content ? message : message.with(content: content)
          end
        end

        def cut(block, limit)
          return block if text_size(block) <= limit || ContextBudget.spilled?(block.text)

          @truncated << block.tool_use_id
          share = limit / [block.content.grep(Block::Text).size, 1].max
          block.with(content: block.content.map { |part| cut_part(part, share) })
        end

        def cut_part(part, share)
          part.is_a?(Block::Text) ? part.with(text: ContextBudget.truncate(part.text, share)) : part
        end

        def stand_in(block) = block.with(content: [Block::Text.new(text: LEFT_OUT)])

        def saves(block) = size_of(block.content) - LEFT_OUT.length

        def text_size(block) = block.content.grep(Block::Text).sum { |part| part.text.length }

        def size_of(blocks) = blocks.sum { |block| block_size(block) }

        def block_size(block)
          case block
          when Block::Text, Block::Thinking then block.text.to_s.length
          when Block::ToolResult then size_of(block.content)
          when Block::ToolUse then JSON.generate(block.input || {}).length + block.name.to_s.length
          when Block::Image, Block::Document, Block::Audio then MEDIA_TOKENS * @budget.chars_per_token
          else 0
          end
        end
      end
    end
  end
end
