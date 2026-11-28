# frozen_string_literal: true

require 'json'
require 'uri'

module Cosmos
  module Llm
    # The emit calls {Client}, {Chat} and {HttpClient} make, kept here so
    # those classes only wrap their work in a block.
    module Instrumentation
      # What {.request} knows before the call returns.
      RequestFacts = Struct.new(:operation, :provider, :params, :start) do
        def model = params[:model] || params['model']

        def count(key)
          value = params[key] || params[key.to_s]
          value.respond_to?(:size) && !value.is_a?(String) ? value.size : nil
        end
      end
      private_constant :RequestFacts

      class << self
        # Runs one provider call and sends a +request+ event for it, then a
        # +usage+ event when the reply reports usage.
        #
        # @api private
        # @param operation [Symbol] +:completion+, +:stream+ or +:embedding+
        # @param provider [Symbol, String, nil]
        # @param params [Hash] the processed request parameters
        # @return [Object] the block's value
        def request(operation, provider, params)
          start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          result = yield
          emit_request(RequestFacts.new(operation, provider&.to_s, params, start), result, nil)
          result
        rescue StandardError => e
          emit_request(RequestFacts.new(operation, provider&.to_s, params, start), nil, e)
          raise
        end

        # Runs one tool call and sends a +tool_call+ event for it.
        #
        # @api private
        # @param call [Block::ToolUse]
        # @yieldreturn [Array(Object, Object)] the result content and the failure
        #   (nil, the exception raised, or +:tool_error+)
        # @return [Array(Object, Object)] the block's value
        def tool_call(call)
          start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          content, error = result = yield
          emit('tool_call') do
            ToolCallEvent.new(call_id: call.id, name: call.name.to_s, status: error ? :error : :ok,
                              error: raised_class(error), input_bytes: JSON.generate(call.input || {}).bytesize,
                              output_bytes: content.to_s.bytesize, duration_ms: elapsed_ms(start))
          end
          result
        end

        # Runs one {Chat#complete} with the chat's id in the context, and
        # sends a +chat+ event for it.
        #
        # @api private
        # @param chat [Chat]
        # @yieldreturn [Message, nil] the last reply
        # @return [Message, nil]
        def chat(chat)
          start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          before = chat.messages.size
          with_context(chat_id: chat.id) do
            reply = yield
            emit_chat(chat, start, before, reply&.tool_call? ? :tool_calls : :done, nil)
            reply
          rescue StandardError => e
            emit_chat(chat, start, before, nil, e)
            raise
          end
        end

        # A {Transport::Retrier#on_attempt} callback that sends a
        # +retry_decided+ event. The error is the status or the exception's
        # class, never its message.
        #
        # @api private
        # @param url [String] the connection's base URL; only its host is sent
        # @return [Proc]
        def retry_observer(url)
          host = host_of(url)
          lambda do |attempt, decision|
            emit('retry_decided') do
              RetryEvent.new(host: host, attempt: attempt.number, error: attempt.error.to_s.split(': ', 2).first,
                             decision: decision.type, delay_ms: decision.delay_ms,
                             honored_retry_after: decision.honored_retry_after,
                             stopped_because: decision.stopped_because)
            end
          end
        end

        # Logs a request's body, runs it, and logs the response's body
        # (+config.log_bodies+). A stream's events have already been handed
        # out by then, so only its status is logged.
        #
        # @api private
        # @param path [String]
        # @param request [#headers, #body]
        # @param stream [Boolean]
        # @return [Object] the block's value, the response
        def logged(path, request, stream: false)
          return yield unless log_bodies?

          log_body(:request, url: path, headers: request.headers, body: request.body)
          response = yield
          body = stream && response.status == 200 ? '(streamed)' : response.body
          log_body(:response, url: path, headers: request.headers, body: body, status: response.status)
          response
        end

        private

        # The class name of an exception a tool raised; +nil+ for success or
        # for an error the tool reported itself (+:tool_error+).
        def raised_class(error) = error.is_a?(Exception) ? error.class.name : nil

        def emit_request(facts, result, error)
          emit('request') { request_event(facts, result, error) }
          usage = !error && wanted?('usage') && usage_of(result)
          return unless usage

          emit('usage') { UsageEvent.new(provider: facts.provider, model: facts.model, usage: usage) }
        end

        def request_event(facts, result, error)
          finish = result.is_a?(Message) ? result.meta[:finish_reason]&.to_s : nil
          RequestEvent.new(operation: facts.operation, provider: facts.provider, model: facts.model,
                           stream: facts.operation == :stream, messages: facts.count(:messages),
                           tools: facts.count(:tools), status: error ? :error : :ok, error: error&.class&.name,
                           finish_reason: finish, duration_ms: elapsed_ms(facts.start))
        end

        # @return [Usage, nil]
        def usage_of(result)
          raw = result.is_a?(Message) ? result.meta[:usage] : (result.usage if result.respond_to?(:usage))
          usage = Usage.coerce(raw)
          usage unless usage.nil? || usage.empty?
        rescue StandardError
          nil
        end

        def emit_chat(chat, start, before, stop, error)
          emit('chat') do
            steps = chat.messages.drop(before).count { |m| m.role == :assistant }
            ChatEvent.new(chat_id: chat.id, provider: chat.provider&.to_s, model: chat.model, steps: steps,
                          stop: stop, status: error ? :error : :ok, error: error&.class&.name,
                          duration_ms: elapsed_ms(start))
          end
        end

        def host_of(url)
          URI.parse(url.to_s).host
        rescue URI::InvalidURIError
          nil
        end
      end
    end
  end
end
