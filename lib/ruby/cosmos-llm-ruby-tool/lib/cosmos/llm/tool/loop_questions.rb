# frozen_string_literal: true

require 'cosmos/llm/human_input'

module Cosmos
  module Llm
    module Tool
      # How one {Loop.run} settles the questions its tools ask
      # ({Tool.ask}, +Cosmos::Llm::HumanInput.ask+, the +ask_user+ tool, a
      # subagent's question): the Ruby half of the Rust +exec+ mode's
      # headless input (+lib/TODO/-1134+).
      #
      # Nobody can be asked inside a run, so a new question is settled, in
      # order:
      #
      # 1. from the answer cache (+cache:+), when the same question (+key+
      #    and schema digest) was answered in its scope before:
      #    +responded_by: :cache+;
      # 2. with its +default+: +responded_by: :default+, as Rust +exec+
      #    answers a question that has one;
      # 3. by its +on_timeout+, when it has a timeout (its own, or
      #    +timeout_ms:+): nobody can answer before it passes, so +:default+
      #    gives the default (+:timeout+), +:skip+ nothing, and +:abort+
      #    fails the question ({InputError} +:timed_out+), which the tool
      #    reads as a {HumanInputError};
      # 4. otherwise the run stops: the call answers {Loop::AWAITING_INPUT},
      #    the turn's calls that have not started are not run, and the run
      #    ends with reason +:awaiting_input+ and +result[:pending_input]+,
      #    the {HumanInputRequest}. That is the Rust +exec+ exit code 73 as
      #    a result reason.
      #
      # Each question is logged in the Rust +AgentEvent+ shape: a cache hit
      # as +input_resolved+ alone; anything else as +input_requested+, then
      # +input_resolved+ or +input_failed+, or nothing more when the run
      # stops for it.
      #
      # A caller that collects the answer can run again with it in a
      # +cache:+ ({MemoryAnswerCache}, or any +get(CacheKey)+), under the
      # scope ids given here.
      #
      # @api private
      class LoopQuestions
        # The keywords +human_input:+ takes.
        OPTIONS = %i[cache run conversation project timeout_ms on_timeout].freeze

        # @param options [Hash, nil] +cache:+ (+#get+ of a {HumanInput::CacheKey}),
        #   +run:+, +conversation:+ and +project:+ (the scope ids answers are
        #   cached under; +run:+ and +conversation:+ default to +default_id+),
        #   +timeout_ms:+ and +on_timeout:+ (for questions without a timeout)
        # @param default_id [String] the run's chat id
        # @param emit [#call] takes each event Hash
        def initialize(options, default_id:, emit:)
          options = (options || {}).transform_keys(&:to_sym)
          unknown = options.keys - OPTIONS
          raise ArgumentError, "unknown human_input: keys #{unknown.map(&:inspect).join(', ')}" unless unknown.empty?

          @cache = options[:cache]
          @ids = HumanInput::ScopeIds.new(run: options[:run] || default_id,
                                          conversation: options[:conversation] || default_id,
                                          project: options[:project])
          @timeouts = HumanInput::Resolver.new(default_timeout_ms: options[:timeout_ms],
                                               on_timeout: options[:on_timeout] || :abort)
          @emit = emit
          @requested = {}
          @lock = Mutex.new
        end

        # +request+ with the default timeout, when it has none (the
        # {HumanInput::Resolver} protocol).
        #
        # @param request [HumanInputRequest]
        # @return [HumanInputRequest]
        def prepare(request) = @timeouts.prepare(request)

        # What settles +request+ without a person, logged; nil when the run
        # has to stop for it.
        #
        # @param request [HumanInputRequest]
        # @return [HumanInputResponse, InputError, nil]
        def settle(request)
          cached = cached(request)
          return resolved(request, HumanInputResponse.new(values: cached, responded_by: :cache)) unless cached.nil?

          requested(request)
          found = headless(request)
          return found if found.nil?

          found.is_a?(InputError) ? failed(request, found) : resolved(request, found)
        end

        # Logs +input_requested+ for a question the run stops on, unless
        # {#settle} already did (a question raised without asking).
        #
        # @param request [HumanInputRequest]
        # @return [void]
        def awaiting(request) = requested(request)

        private

        def cached(request)
          return nil if @cache.nil? || request.approval?

          key = HumanInput::CacheKey.for_request(request, @ids)
          key.scope_id.empty? ? nil : @cache.get(key)
        end

        def headless(request)
          return HumanInputResponse.new(values: request.default, responded_by: :default) unless request.default.nil?

          request.timed_out if request.timeout_ms
        end

        def requested(request)
          @lock.synchronize do
            next if @requested[request.id]

            @requested[request.id] = true
            @emit.call('type' => 'input_requested', 'request' => request.to_h)
          end
        end

        def resolved(request, response)
          @emit.call('type' => 'input_resolved', 'request_id' => request.id, 'response' => response.to_h)
          response
        end

        def failed(request, error)
          @emit.call('type' => 'input_failed', 'request_id' => request.id, 'error' => error.to_h)
          error
        end
      end
    end
  end
end
