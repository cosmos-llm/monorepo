# frozen_string_literal: true

require 'cosmos/llm/completion_request'
require 'cosmos/llm/scripted/chunking'
require 'cosmos/llm/scripted/fill'

module Cosmos
  module Llm
    module Scripted
      # The steps of one script, and what was asked of it.
      #
      # Thread-safe: a test's server and its jobs may share one script.
      #
      # - +chunking+: how a {Message} step is cut into stream chunks (a
      #   {Chunking}; +:per_word+ by default).
      # - +interval+: seconds to wait before each streamed chunk, so a test
      #   can cancel a reply halfway. The wait goes through
      #   {Transport.sleeper} when one is set, so a test with a fake clock
      #   never really sleeps.
      # - +cost+: the charged +cost+ of every reply whose usage has none.
      #
      # @example
      #   script = Script.new('Hello there', chunking: :per_character)
      #   client = Cosmos::Llm.new(:scripted, script: script)
      #   client.completion(messages: [{ role: 'user', content: 'Hi' }]).text # => "Hello there"
      #   script.requests.size # => 1
      class Script
        # @return [Chunking]
        attr_reader :chunking

        # @return [Numeric, nil]
        attr_reader :interval

        # @return [Numeric, nil]
        attr_reader :cost

        # @param steps [Array] see {Scripted.step}
        # @param chunking [Chunking, Symbol, Integer] see {Chunking}
        # @param interval [Numeric, nil]
        # @param cost [Numeric, nil]
        def initialize(*steps, chunking: :per_word, interval: nil, cost: nil)
          @steps = steps.map { |s| Scripted.step(s) }
          @chunking = Chunking.coerce(chunking)
          @interval = interval
          @cost = cost
          @cursor = 0
          @requests = []
          @backoffs = []
          @next_call = 0
          @lock = Mutex.new
        end

        # Reads a script from the shape {#to_h} writes.
        #
        # @param hash [Hash] +steps+ (tagged step hashes) and the options,
        #   string or symbol keys
        # @return [Script]
        def self.from_h(hash)
          hash = hash.transform_keys(&:to_sym)
          new(*Array(hash[:steps]).map { |s| Scripted.from_h(s) }, **hash.slice(:chunking, :interval, :cost))
        end

        # @return [Hash] the steps as tagged hashes, and the options
        def to_h
          { 'steps' => steps.map(&:to_h), 'chunking' => chunking.to_h, 'interval' => interval, 'cost' => cost }.compact
        end

        # Appends steps.
        #
        # @param more [Array] see {Scripted.step}
        # @return [self]
        def push(*more)
          more = more.map { |s| Scripted.step(s) }
          @lock.synchronize { @steps.concat(more) }
          self
        end

        alias << push

        # @return [Array<Message, Chunks, Fail>] every step, used or not
        def steps = @lock.synchronize { @steps.dup.freeze }

        # @return [Array<CompletionRequest>] every request served, retries
        #   included, in order
        def requests = @lock.synchronize { @requests.dup.freeze }

        # @return [CompletionRequest, nil]
        def last_request = @lock.synchronize { @requests.last }

        # @return [Integer] steps not used yet
        def remaining = @lock.synchronize { [@steps.size - @cursor, 0].max }

        # @return [Boolean] whether every step was used
        def done? = remaining.zero?

        # @return [Array<Integer>] the retry backoffs, in milliseconds, the
        #   provider would have slept for (it does not sleep)
        def backoffs = @lock.synchronize { @backoffs.dup.freeze }

        # Records +request+ and takes the next step.
        #
        # @param request [CompletionRequest]
        # @param failing [Exception, nil] the error a retry follows; raised
        #   again, instead of {ExhaustedError}, when no step is left
        # @return [Message, Chunks, Fail] a {Message} (also one a {Fail}
        #   streams first) with tool-call ids, thinking origins and +meta+
        #   filled in
        # @raise [ExhaustedError]
        def take(request, failing: nil)
          step = @lock.synchronize do
            @requests << request
            @cursor += 1
            @steps[@cursor - 1] || raise(failing || exhausted)
          end
          resolve(step, request)
        end

        # @param message [Message] a reply {#take} returned
        # @return [Array<StreamChunk>] see {Chunking#chunks_for}
        def chunks_for(message) = chunking.chunks_for(message)

        # @api private
        def record_backoff(delay_ms) = @lock.synchronize { @backoffs << delay_ms }

        private

        def exhausted
          ExhaustedError.new(
            "script exhausted: #{@steps.size} step(s) scripted, request #{@cursor} received. Add another " \
            'reply or error, or check whether the code under test makes more calls than expected.'
          )
        end

        def resolve(step, request)
          case step
          when Message then fill(step, request)
          when Fail then step.after.is_a?(Message) ? step.with(after: fill(step.after, request)) : step
          else step
          end
        end

        def fill(message, request)
          Fill.call(message, request, cost: cost, next_call_id: -> { @lock.synchronize { "call_#{@next_call += 1}" } })
        end
      end
    end
  end
end
