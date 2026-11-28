# frozen_string_literal: true

require 'cosmos/llm/reasoning'

module Cosmos
  module Llm
    module Protocols
      # Request-level lowering for {AnthropicMessages} that is not about
      # messages: reasoning ({CompletionRequest#reasoning}) and the tool
      # breakpoint and breakpoint limit of prompt caching.
      #
      # Reasoning becomes +thinking+:
      #
      # - On Claude 4.6 and later (and Fable / Mythos), adaptive thinking:
      #   +thinking: {type: 'adaptive'}+ plus +output_config.effort+. Those
      #   models reject +budget_tokens+ (or have deprecated it), so a budget
      #   is sent as the effort nearest to it.
      # - On older models (Haiku 4.5, Sonnet 4.5, 3.7, ...), +thinking:
      #   {type: 'enabled', budget_tokens: n}+, with an effort mapped to a
      #   budget as the Rust client maps it, floored at the API's 1024.
      #   +max_tokens+ must exceed the budget, so it is raised to budget +
      #   1024 when lower.
      # - +display+ is sent on adaptive thinking.
      # - +temperature+ and +top_p+ are dropped while thinking is on, as the
      #   Rust client does: the API rejects them there.
      #
      # A +thinking+ or +output_config.effort+ the caller passed through
      # +extra+ wins over the lowered one. {Reasoning.off} sends nothing.
      module AnthropicRequest
        # The API's smallest thinking budget.
        MIN_BUDGET = 1024

        # Cache breakpoints Anthropic allows in one request.
        MAX_BREAKPOINTS = 4

        module_function

        # Applies the tool breakpoint, the breakpoint limit and reasoning.
        #
        # @param body [Hash] the rendered body, changed in place
        # @param request [CompletionRequest]
        # @return [Hash] +body+
        def apply(body, request)
          apply_cache(body, request.cache_tools)
          apply_reasoning(body, request.reasoning, request.model)
        end

        # Puts +cache_control+ on the last tool for +hint+, then keeps the
        # body within {MAX_BREAKPOINTS}: hints on the oldest messages go
        # first, then the system prompt's; the tool breakpoint is kept, as
        # the Rust client keeps it.
        #
        # @param body [Hash] the rendered body, changed in place
        # @param hint [Symbol, nil] {CompletionRequest#cache_tools}
        # @return [Hash] +body+
        def apply_cache(body, hint)
          tools = body['tools']
          if hint && tools.is_a?(Array) && !tools.empty?
            body['tools'] = [*tools[0...-1], tools.last.merge('cache_control' => AnthropicMessages.cache_control(hint))]
          end
          limit_breakpoints(body)
        end

        # @api private
        def limit_breakpoints(body)
          marked = breakpoints(body['messages']) + breakpoints(body['system'])
          excess = marked.size + breakpoints(body['tools']).size - MAX_BREAKPOINTS
          marked.first([excess, 0].max).each { |block| block.delete('cache_control') }
          body
        end

        # Every hash under +value+ that carries +cache_control+, in order.
        #
        # @api private
        def breakpoints(value)
          case value
          when Array then value.flat_map { |v| breakpoints(v) }
          when Hash then (value.key?('cache_control') ? [value] : []) + breakpoints(value['content'])
          else []
          end
        end

        # @param body [Hash] the rendered body, changed in place
        # @param reasoning [Reasoning, nil]
        # @param model [String, nil]
        # @return [Hash] +body+
        def apply_reasoning(body, reasoning, model)
          return body unless reasoning&.on?

          adaptive?(model) ? adaptive(body, reasoning) : budgeted(body, reasoning)
          body.delete('temperature')
          body.delete('top_p')
          body
        end

        # Whether +model+ takes adaptive thinking: Claude 4.6 or later, Fable
        # and Mythos, and any id this does not recognize (newer naming).
        #
        # @param model [String, nil]
        # @return [Boolean]
        def adaptive?(model)
          id = model.to_s.downcase.split('/').last.to_s
          return true if id.match?(/claude-(fable|mythos)/)

          version = claude_version(id)
          version.nil? || (version <=> [4, 6]) >= 0
        end

        # @return [Array(Integer, Integer), nil] the major and minor version
        #   in a Claude model id (+claude-sonnet-4-5-20250929+,
        #   +claude-3-7-sonnet-latest+)
        def claude_version(id)
          m = id.match(/claude-(?:opus|sonnet|haiku)-(\d+)(?:-(\d{1,2}))?(?!\d)/) ||
              id.match(/claude-(\d+)(?:-(\d))?-(?:opus|sonnet|haiku)/)
          m && [m[1].to_i, m[2].to_i]
        end

        # The +output_config.effort+ for a reasoning setting. Anthropic has no
        # +minimal+; it is sent as +low+.
        #
        # @return [String]
        def effort(reasoning)
          level = reasoning.nearest_effort
          level == :minimal ? 'low' : level.to_s
        end

        def adaptive(body, reasoning)
          thinking = { 'type' => 'adaptive' }
          thinking['display'] = reasoning.display.to_s if reasoning.display
          body['thinking'] ||= thinking
          config = body['output_config'].is_a?(Hash) ? body['output_config'] : {}
          body['output_config'] = { 'effort' => effort(reasoning) }.merge(config)
        end

        def budgeted(body, reasoning)
          budget = [reasoning.budget_tokens, MIN_BUDGET].max
          body['thinking'] ||= { 'type' => 'enabled', 'budget_tokens' => budget }
          budget = body.dig('thinking', 'budget_tokens').to_i
          floor = budget + MIN_BUDGET
          body['max_tokens'] = floor if body['max_tokens'].to_i < floor
        end
        private_class_method :adaptive, :budgeted
      end
    end
  end
end
