# frozen_string_literal: true

require 'cosmos/llm/media'
require 'cosmos/llm/egress'
require 'cosmos/llm/transport'
require 'cosmos/llm/cancel_token'

module Cosmos
  module Llm
    # Media generation (lib/TODO/-1137). See {Media}.
    module Media
      # What one poll returned: the job as it stands, and a delay before the
      # next poll the provider asked for (+Retry-After+), in milliseconds.
      PollUpdate = Data.define(:job, :retry_after_ms) do
        def initialize(job:, retry_after_ms: nil)
          super
        end
      end

      # A downloaded asset.
      Download = Data.define(:bytes, :mime) do
        def initialize(bytes:, mime: nil)
          super
        end
      end

      # A submitted job, the request as sent, and what snapping changed.
      # Show the adjustments to the user: they asked for something else.
      Submission = Data.define(:job, :request, :adjustments)

      # Whether a request to +url+ may carry the provider's credentials: only
      # when it is on the same origin as the provider's API root. Asset URLs
      # are often signed CDN links on another host, and an API key sent there
      # leaks.
      #
      # @param url [String]
      # @param provider_base_url [String, nil]
      # @return [Boolean]
      # @example
      #   Cosmos::Llm::Media.attach_auth?('https://cdn.example.net/v.mp4', 'https://openrouter.ai/api/v1') # => false
      def self.attach_auth?(url, provider_base_url)
        a = Egress.url_origin(url)
        b = provider_base_url && Egress.url_origin(provider_base_url)
        !a.nil? && a == b
      end

      # A media provider's async job API, one call per method, no loops and
      # no sleeping; {MediaClient} adds egress checks, snapping, polling,
      # retries and timeouts. Include it for the docs and the defaults, or
      # write any object with these methods. {FakeJobBackend} is a scripted
      # one for tests.
      #
      # - +provider+ (String) names it in {Job#provider} and errors.
      # - +base_url+ (String, nil) is the API root the egress policy checks.
      # - +submit(request)+ starts a job and returns a {Job}. It is called
      #   once per {MediaClient#submit}, never retried.
      # - +poll(job)+ returns a {PollUpdate}.
      # - +cancel(job)+ returns the {Job}.
      # - +download(output)+ returns a {Download}. Attach credentials only
      #   when {Media.attach_auth?} says so.
      #
      # Each raises a {MediaError} on failure.
      module JobBackend
        # @return [String]
        def provider = self.class.name.to_s

        # @return [String, nil]
        def base_url = nil

        # @raise [MediaError] {Codes::UNSUPPORTED}
        def cancel(job)
          raise MediaError.new(Codes::UNSUPPORTED, "#{provider} cannot cancel media jobs", job_id: job.id,
                                                                                           retryable: false)
        end
      end

      # Submits, waits for and downloads media jobs on a {JobBackend}: the
      # Rust +MediaClient+.
      #
      # - *Submit* checks the egress policy (route +:media+, against the
      #   backend's API root and the model), snaps the request to a
      #   {MediaCapability} when given one and reports the {Adjustment}s, and
      #   calls the backend once. A submit is never retried: it may be billed
      #   even when its response is lost, so resubmitting is the caller's call.
      # - *Wait* reports a {JobProgress} at once, then polls every
      #   +poll_interval_ms+, or after the delay the provider asked for.
      #   A poll that fails retryably is retried on the retry policy; anything
      #   else ends the wait. Past +ceiling_ms+ it raises {Codes::POLL_TIMEOUT}
      #   naming the elapsed time, the last status, the ceiling and the
      #   setting to raise.
      # - *Download* checks the policy against the asset URL's origin (route
      #   +:media_download+) and retries retryable failures.
      #
      # The egress policy defaults to the current {ConfigContext}'s
      # ({Configuration#egress_policy}), so a tenant's allowlist covers its
      # media jobs too; a policy passed here must allow a request as well.
      #
      # Time comes from +clock:+ (monotonic milliseconds) and +sleeper:+
      # (waits a number of milliseconds), so tests run with no real waiting.
      # Polls are synchronous: a hung poll is cut off by the backend's own
      # HTTP timeout, and a poll that returns past the ceiling ends the wait.
      #
      # @example
      #   client = Cosmos::Llm::Media::MediaClient.new(backend)
      #   sub = client.submit(request, capability: info.media)
      #   job = client.wait(sub.job, Cosmos::Llm::Media::WaitOptions.new) { |p| warn p.line }
      #   files = client.download_all(job)
      class MediaClient
        # Never wait less than this between polls, whatever a provider asks.
        MIN_POLL_DELAY_MS = 100

        # Four attempts from a 2-second backoff, for polls and downloads.
        DEFAULT_RETRY = Transport::RetryPolicy.new(max_attempts: 4, initial_backoff_ms: 2_000)

        # @return [Object] the {JobBackend}
        attr_reader :backend

        # @return [Egress::Policy, nil] the client's own policy
        attr_reader :egress_policy

        # @return [Transport::RetryPolicy]
        attr_reader :retry_policy

        # @param backend [JobBackend]
        # @param egress_policy [Egress::Policy, Hash, nil] checked after the
        #   current context's
        # @param retry_policy [Transport::RetryPolicy, Hash, nil] for polls and downloads
        # @param clock [#call, nil] monotonic milliseconds
        # @param sleeper [#call, nil] waits the milliseconds it is given
        # @param random [#call, nil] a Float in [0, 1), for the backoff jitter
        def initialize(backend, egress_policy: nil, retry_policy: nil, clock: nil, sleeper: nil, random: nil) # rubocop:disable Metrics/ParameterLists
          @backend = backend
          @egress_policy = egress_policy && Egress::Policy.coerce(egress_policy)
          @retry_policy = retry_policy.nil? ? DEFAULT_RETRY : Transport::RetryPolicy.coerce(retry_policy)
          @clock = clock || -> { Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond) }
          @sleeper = sleeper
          @random = random || -> { Kernel.rand }
        end

        # Starts a job. With a +capability+ the request is snapped to it
        # first, and a capability for another kind of media is refused
        # ({Codes::KIND_MISMATCH}). Nothing is sent when the egress policy
        # denies the request.
        #
        # @param request [MediaRequest, Hash]
        # @param capability [MediaCapability, Hash, nil] e.g. {ModelInfo#media}
        # @return [Submission]
        # @raise [MediaError]
        def submit(request, capability: nil) # rubocop:disable Metrics/AbcSize
          request = MediaRequest.coerce(request)
          check!(:media, backend.base_url, request.model)
          capability = MediaCapability.coerce(capability)
          if capability && capability.kind != request.kind
            raise MediaError.kind_mismatch(request.model, request.kind, capability.kind)
          end

          snapped = capability ? request.snap(capability) : Snapped.new(request: request)
          Submission.new(job: backend.submit(snapped.request), request: snapped.request,
                         adjustments: snapped.adjustments)
        end

        # Waits for +job+ to finish: until it is done, fails, the ceiling
        # passes, or +cancel+ fires. The block hears once before the first
        # poll and after every poll. Cancelling stops the wait, not the job;
        # call {#cancel} for that.
        #
        # @param job [Job]
        # @param options [WaitOptions, Hash, nil]
        # @param cancel [CancelToken, nil]
        # @yieldparam progress [JobProgress]
        # @return [Job] the finished job, with outputs
        # @raise [MediaError] {Codes::POLL_TIMEOUT}, {Codes::CANCELLED}, the
        #   job's own error, {Codes::NO_OUTPUT}, or a poll error that was not
        #   retryable or ran out of retries
        def wait(job, options = nil, cancel: nil, &on_progress)
          Wait.new(self, job, WaitOptions.coerce(options), cancel, on_progress).call
        end

        # Asks the provider to stop +job+.
        #
        # @param job [Job]
        # @return [Job]
        # @raise [MediaError]
        def cancel(job)
          check!(:media, backend.base_url, job.model)
          backend.cancel(job)
        end

        # Downloads one asset, retrying retryable failures.
        #
        # @param output [MediaOutput]
        # @return [Download]
        # @raise [MediaError] an egress denial for the asset's origin (nothing
        #   is sent), or the last download error
        def download(output) # rubocop:disable Metrics/MethodLength
          check!(:media_download, Egress.url_origin(output.url), nil)
          attempt = 0
          begin
            attempt += 1
            backend.download(output)
          rescue MediaError => e
            delay = retry_delay(e, attempt)
            raise unless delay

            pause(delay, nil)
            retry
          end
        end

        # Downloads every output of a finished job, in order.
        #
        # @param job [Job]
        # @return [Array<Download>]
        def download_all(job) = job.outputs.map { |o| download(o) }

        # @api private
        # @return [Integer] monotonic milliseconds
        def now_ms = @clock.call

        # @api private
        # Waits +ms+, waking early when +cancel+ fires.
        def pause(msec, cancel)
          return @sleeper.call(msec) if @sleeper

          cancel ? cancel.wait(msec / 1000.0) : Kernel.sleep(msec / 1000.0)
        end

        # @api private
        # @return [Integer, nil] the delay before retrying after +error+, or nil to stop
        def retry_delay(error, attempt)
          decision = @retry_policy.decide(attempt: attempt, retryable: error.retryable?,
                                          retry_after_ms: error.retry_after_ms, random: @random.call)
          decision.retry? ? [decision.delay_ms, MIN_POLL_DELAY_MS].max : nil
        end

        # @api private
        # Checks the current context's policy, then the client's own.
        def check!(route, base_url, model)
          [Cosmos::Llm.current_configuration.egress_policy, @egress_policy].compact.each do |policy|
            denial = policy.check(route, base_url, model)
            raise MediaError.egress(denial) if denial
          end
        end

        # @api private
        # A poll URL on the provider's own origin is checked as the API root;
        # one elsewhere by its own origin, so a provider cannot steer polling
        # past the allowlist.
        def check_poll!(job)
          base = backend.base_url
          url = job.poll_url
          target = url && !Media.attach_auth?(url, base) ? Egress.url_origin(url) : base
          check!(:media, target, job.model)
        rescue MediaError => e
          raise e.for_job(job.id)
        end
      end

      # One {MediaClient#wait}.
      #
      # @api private
      class Wait
        def initialize(client, job, options, cancel, on_progress)
          @client = client
          @job = job
          @options = options
          @cancel = cancel
          @on_progress = on_progress
          @interval = [options.poll_interval_ms, MediaClient::MIN_POLL_DELAY_MS].max
          @ceiling = options.ceiling_ms
        end

        def call # rubocop:disable Metrics/AbcSize,Metrics/MethodLength
          @start = @client.now_ms
          report
          return finish if @job.terminal?

          delay = @interval
          failures = 0
          loop do
            raise timeout if elapsed >= @ceiling

            sleep_for([delay, @ceiling - elapsed].min)
            @client.check_poll!(@job)
            delay, failures = poll(failures)
            return finish if @job.terminal?
          end
        end

        private

        def elapsed = @client.now_ms - @start

        def report = @on_progress&.call(JobProgress.of(@job, elapsed))

        def sleep_for(msec)
          raise MediaError.cancelled(@job.id) if @cancel&.cancelled?

          @client.pause(msec, @cancel)
          raise MediaError.cancelled(@job.id) if @cancel&.cancelled?
        end

        # @return [Array(Integer, Integer)] the next delay and the failure count
        def poll(failures) # rubocop:disable Metrics/AbcSize
          update = @client.backend.poll(@job)
          raise timeout if elapsed > @ceiling

          @job = update.job
          report
          [[update.retry_after_ms || @interval, MediaClient::MIN_POLL_DELAY_MS].max, 0]
        rescue MediaError => e
          raise if e.code == Codes::POLL_TIMEOUT

          delay = @client.retry_delay(e, failures + 1)
          raise e.for_job(@job.id) unless delay

          [delay, failures + 1]
        end

        def timeout
          MediaError.poll_timeout(@job.id, PollTimeout.new(elapsed_ms: elapsed, last_status: @job.status,
                                                           ceiling_ms: @ceiling, setting: @options.setting))
        end

        # The result of a wait that reached a terminal status.
        def finish # rubocop:disable Metrics/AbcSize,Metrics/MethodLength
          job = @job
          case job.status
          when :done
            return job unless job.outputs.empty?

            raise MediaError.new(Codes::NO_OUTPUT, "media job #{job.id} finished with nothing to download",
                                 job_id: job.id)
          when :cancelled
            error = job.error || MediaError.new(Codes::JOB_CANCELLED, "media job #{job.id} was cancelled")
                                           .with_retryable(false)
          else
            code = job.status == :interrupted ? Codes::INTERRUPTED : Codes::JOB_FAILED
            error = job.error || MediaError.new(code, "media job #{job.id} #{job.status}")
          end
          raise error.for_job(job.id)
        end
      end
    end
  end
end
