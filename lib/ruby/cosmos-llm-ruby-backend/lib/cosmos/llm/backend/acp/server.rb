# frozen_string_literal: true

module Cosmos
  module Llm
    module Backend
      module Acp
        # The agent side of ACP: our events lowered to +session/update+s, and
        # questions put to an ACP client as +session/request_permission+.
        # Mirrors the Rust +acp::server+ module (lib/TODO/-1133).
        #
        # {Acp::Session} reads an ACP agent; a host that *is* an ACP agent
        # ({Host::AcpHost}) needs the reverse. Everything here is pure:
        # {UpdateEncoder} turns AgentEvents into the +update+ objects of
        # +session/update+ notifications, and the permission helpers build a
        # +session/request_permission+ and read its answer back. The JSON-RPC
        # framing is {JsonRpc}.
        #
        # Round trip: the updates an encoder writes, read by {AcpStream},
        # give back the same text, thinking and tool rows.
        #
        # @example
        #   enc = Cosmos::Llm::Backend::Acp::Server::UpdateEncoder.new
        #   enc.encode('type' => 'text_delta', 'text' => 'Hi').first['sessionUpdate'] # => "agent_message_chunk"
        module Server
          # The option a confirmation, or a choice's decline, is answered with.
          DECLINE_OPTION_ID = 'decline'

          # Our usage counters to ACP's usage names.
          USAGE_WIRE = { 'inputTokens' => 'prompt_tokens', 'outputTokens' => 'completion_tokens',
                         'totalTokens' => 'total_tokens', 'cachedReadTokens' => 'cache_read_tokens',
                         'cachedWriteTokens' => 'cache_write_tokens', 'thoughtTokens' => 'reasoning_tokens' }.freeze

          KINDS = { %w[read ls load_skill] => 'read', %w[grep glob search] => 'search',
                    %w[write edit multi_edit apply_patch] => 'edit', %w[bash shell] => 'execute',
                    %w[web_fetch web_search webfetch] => 'fetch', %w[todo_write think ask_user] => 'think' }.freeze

          module_function

          # The ACP +kind+ of one of our tools.
          #
          # @param name [String]
          # @return [String]
          def tool_kind(name) = KINDS.find { |names, _| names.include?(name.to_s) }&.last || 'other'

          # The ACP +stopReason+ for how a run ended, or nil when it failed
          # (the prompt then answers with an error). Our loop's reasons:
          #
          #   finished                       end_turn
          #   steps, budget, timed_out       max_turn_requests
          #   interrupted, aborted           cancelled
          #   loop_detected, output_rejected refusal
          #
          # @param reason [Symbol, String, nil]
          # @return [String, nil]
          def stop_reason(reason)
            case reason&.to_sym
            when nil then nil
            when :steps, :budget, :timed_out then 'max_turn_requests'
            when :interrupted, :aborted then 'cancelled'
            when :loop_detected, :output_rejected then 'refusal'
            else 'end_turn'
            end
          end

          # Our +TokenUsage+ counters (a Hash) as ACP's usage.
          #
          # @return [Hash]
          def usage_wire(usage) = USAGE_WIRE.transform_values { |ours| usage.fetch(ours, 0).to_i }

          # The paths a call's input names, as ACP +locations+.
          #
          # @return [Array<Hash>, nil]
          def locations(input, extra = [])
            paths = %w[file_path path].filter_map { |k| input[k] if input.is_a?(Hash) && input[k].is_a?(String) }
            paths = (paths + extra.map(&:to_s)).uniq
            paths.empty? ? nil : paths.map { |p| { 'path' => p } }
          end

          # The options an approval offers: once, always for this tool, reject.
          #
          # @return [Array<PermissionOption>]
          def approval_options
            [PermissionOption.new(option_id: 'allow_once', name: 'Allow', kind: :allow_once),
             PermissionOption.new(option_id: 'allow_always', name: 'Always allow this tool', kind: :allow_always),
             PermissionOption.new(option_id: 'reject_once', name: 'Reject', kind: :reject_once)]
          end

          # The +session/request_permission+ params for an approval.
          #
          # @param session_id [String]
          # @param req [Cosmos::Llm::ApprovalRequest]
          # @return [Hash]
          def approval_params(session_id, req)
            call = { 'toolCallId' => req.call_id, 'title' => req.tool, 'kind' => tool_kind(req.tool),
                     'status' => 'pending', 'rawInput' => req.input }
            locs = locations(req.input, req.hints.paths)
            call['locations'] = locs if locs
            unless req.preview.nil?
              text = req.preview.is_a?(String) ? req.preview : JSON.generate(req.preview)
              call['content'] = [{ 'type' => 'content', 'content' => { 'type' => 'text', 'text' => text } }]
            end
            { 'sessionId' => session_id, 'toolCall' => call, 'options' => approval_options.map(&:to_wire) }
          end

          # The decision an approval's answer means: +allow_always+ grants
          # the tool, a reject denies, a cancelled request aborts.
          #
          # @param outcome [PermissionOutcome]
          # @param tool [String]
          # @return [Cosmos::Llm::Decision]
          def approval_decision(outcome, tool)
            return Cosmos::Llm::Decision.abort if outcome.cancelled?

            case outcome.option_id
            when 'allow_once' then Cosmos::Llm::Decision.allow
            when 'allow_always' then Cosmos::Llm::Decision.allow_always(Cosmos::Llm::ApprovalScope.tool(tool))
            else Cosmos::Llm::Decision.deny('The user rejected this tool call.')
            end
          end

          # A question as a permission request: the params, and the answer
          # each option stands for.
          InputQuestion = Data.define(:params, :answers) do
            # The person's answer for the option they picked.
            #
            # @param outcome [PermissionOutcome]
            # @return [Cosmos::Llm::UserAnswer]
            def answer(outcome)
              return Cosmos::Llm::UserAnswer.declined('The question was cancelled.') if outcome.cancelled?

              pair = answers.find { |id, _| id == outcome.option_id }
              return Cosmos::Llm::UserAnswer.declined('The user declined to answer.') unless pair

              Cosmos::Llm::UserAnswer.answered(pair[1])
            end
          end

          # A confirmation (yes, no) or a choice (one option per answer, plus
          # decline) as a permission request; nil for a form, which ACP has
          # no shape for.
          #
          # @param session_id [String]
          # @param req [Cosmos::Llm::HumanInputRequest]
          # @return [InputQuestion, nil]
          def input_question(session_id, req)
            answers = case req.kind
                      when :confirmation then [['yes', 'Yes', true], ['no', 'No', false]]
                      when :choice
                        values = req.schema.is_a?(Hash) ? req.schema['enum'] : nil
                        return nil unless values.is_a?(Array)

                        values.each_with_index.map { |v, i| ["option_#{i}", v.is_a?(String) ? v : JSON.generate(v), v] }
                      else return nil
                      end
            options = answers.map do |id, name, value|
              PermissionOption.new(option_id: id, name: name, kind: value == false ? :reject_once : :allow_once).to_wire
            end
            unless req.kind == :confirmation
              options << PermissionOption.new(option_id: DECLINE_OPTION_ID, name: 'Decline', kind: :reject_once).to_wire
            end
            raw = { 'prompt' => req.prompt }
            raw['detail'] = req.detail unless req.detail.nil?
            params = { 'sessionId' => session_id,
                       'toolCall' => { 'toolCallId' => req.id, 'title' => req.prompt, 'kind' => 'think',
                                       'status' => 'pending', 'rawInput' => raw },
                       'options' => options }
            InputQuestion.new(params: params, answers: answers.map { |id, _, v| [id, v] })
          end

          # AgentEvents to +session/update+ payloads. One tool row per call,
          # from +pending+ to +completed+ or +failed+; usage is summed for the
          # prompt's response ({#usage}).
          class UpdateEncoder
            def initialize
              @rows = {}
              begin_prompt
            end

            # A new prompt: the usage starts again.
            def begin_prompt
              @usage = nil
            end

            # @return [Hash, nil] the prompt's usage in ACP's names, once any
            #   was reported
            def usage = @usage && Server.usage_wire(@usage)

            # Adds a run's usage (+TokenUsage+ counters) to the prompt's,
            # for a runner that reports it at the end instead of as events.
            def add_usage(counters)
              @usage = (@usage || Hash.new(0)).merge(counters.transform_keys(&:to_s)) { |_, a, b| a.to_i + b.to_i }
            end

            # @param event [Hash] an AgentEvent
            # @return [Array<Hash>] the updates to send
            def encode(event)
              e = event.transform_keys(&:to_s)
              id = e['call_id']
              case e['type']
              when 'text_delta' then chunk('agent_message_chunk', e['text'])
              when 'thinking_delta' then chunk('agent_thought_chunk', e['text'])
              when 'input_delivered' then chunk('user_message_chunk', e['text'])
              when 'tool_call_started' then known?(id) ? [] : [announce(id, e['name'], nil)]
              when 'tool_call_ready' then ready(id, e['name'], e['input'] || {})
              when 'tool_call_target' then known?(id) ? [update(id, 'locations' => [{ 'path' => e['path'] }])] : []
              when 'tool_in_flight'
                (known?(id) ? [] : [announce(id, e['name'], nil)]) + [update(id, 'status' => 'in_progress')]
              when 'tool_started' then known?(id) ? [update(id, 'status' => 'in_progress')] : []
              when 'tool_finished' then finished(id, e['result'] || {})
              when 'usage'
                add_usage(e['turn'] || {})
                []
              else []
              end
            end

            private

            def known?(id) = @rows.key?(id)

            def chunk(kind, text)
              text.to_s.empty? ? [] : [{ 'sessionUpdate' => kind, 'content' => { 'type' => 'text', 'text' => text } }]
            end

            def announce(id, name, input)
              @rows[id] = name.to_s
              u = { 'sessionUpdate' => 'tool_call', 'toolCallId' => id, 'title' => name.to_s,
                    'kind' => Server.tool_kind(name), 'status' => 'pending' }
              if input
                u['rawInput'] = input
                locs = Server.locations(input)
                u['locations'] = locs if locs
              end
              u
            end

            def update(id, fields) = { 'sessionUpdate' => 'tool_call_update', 'toolCallId' => id }.merge(fields)

            def ready(id, name, input)
              return [announce(id, name, input)] unless known?(id)

              fields = { 'rawInput' => input }
              locs = Server.locations(input)
              fields['locations'] = locs if locs
              [update(id, fields)]
            end

            def finished(id, result)
              out = known?(id) ? [] : [announce(id, 'tool', nil)]
              text = Array(result['content']).filter_map { |b| b['text'] if b.is_a?(Hash) && b['type'] == 'text' }.join
              content = [{ 'type' => 'content', 'content' => { 'type' => 'text', 'text' => text } }]
              out << update(id, 'status' => result['is_error'] ? 'failed' : 'completed', 'content' => content)
            end
          end
        end
      end
    end
  end
end
