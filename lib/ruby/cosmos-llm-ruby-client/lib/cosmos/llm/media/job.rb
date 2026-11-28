# frozen_string_literal: true

require 'cosmos/llm/media/capability'
require 'cosmos/llm/media/error'

module Cosmos
  module Llm
    # Media generation (lib/TODO/-1137). See {Media}.
    module Media
      # @param status [Symbol] one of {JOB_STATUSES}
      # @return [Boolean] queued or running
      def self.in_flight?(status) = %i[queued running].include?(status.to_sym)

      # @param status [Symbol]
      # @return [Boolean] anything but queued or running: polling again changes nothing
      def self.terminal?(status) = !in_flight?(status)

      # @return [Integer] milliseconds since the Unix epoch
      def self.now_unix_ms = Process.clock_gettime(Process::CLOCK_REALTIME, :millisecond)

      # One finished asset. +url+ is often a CDN, not the provider's API.
      MediaOutput = Data.define(:url, :mime) do
        def initialize(url:, mime: nil)
          super(url: url.to_s, mime: mime&.to_s)
        end

        # @param hash [Hash]
        # @return [MediaOutput]
        def self.from_h(hash) = new(url: Media.get(hash, :url), mime: Media.get(hash, :mime))

        # @return [Hash]
        def to_h = mime ? { 'url' => url, 'mime' => mime } : { 'url' => url }
      end

      # An async media generation job: the Rust +Job+ IR. Plain data, so a
      # host can store jobs and reload them after a restart (then call
      # {Media.interrupt_in_flight}).
      #
      # +progress+ is a fraction from 0.0 to 1.0, or nil for "not reported"
      # (not "nothing done"). +created_at_ms+ is milliseconds since the Unix
      # epoch; it defaults to now.
      Job = Data.define(:id, :provider, :model, :kind, :status, :provider_status, :poll_url, :progress,
                        :created_at_ms, :outputs, :error) do
        # rubocop:disable Metrics/ParameterLists, Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
        def initialize(id:, provider:, model:, kind:, status: :queued, provider_status: nil, poll_url: nil,
                       progress: nil, created_at_ms: nil, outputs: [], error: nil)
          super(id: id.to_s, provider: provider.to_s, model: model.to_s, kind: Media.enum(kind, KINDS, 'kind'),
                status: Media.enum(status, JOB_STATUSES, 'job status'), provider_status: provider_status&.to_s,
                poll_url: poll_url&.to_s, progress: progress&.to_f, created_at_ms: created_at_ms || Media.now_unix_ms,
                outputs: outputs.map { |o| o.is_a?(MediaOutput) ? o : MediaOutput.from_h(o) }.freeze,
                error: error.nil? || error.is_a?(MediaError) ? error : MediaError.from_h(error))
        end
        # rubocop:enable Metrics/ParameterLists, Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity

        # @param hash [Hash]
        # @return [Job]
        def self.from_h(hash) = new(**members.to_h { |m| [m, Media.get(hash, m)] }.compact)

        # @return [Boolean]
        def in_flight? = Media.in_flight?(status)

        # @return [Boolean]
        def terminal? = Media.terminal?(status)

        # @return [Hash] the serde shape
        def to_h # rubocop:disable Metrics/AbcSize
          hash = { 'id' => id, 'provider' => provider, 'model' => model, 'kind' => kind.to_s, 'status' => status.to_s }
          hash['provider_status'] = provider_status if provider_status
          hash['poll_url'] = poll_url if poll_url
          hash['progress'] = progress if progress
          hash['created_at_ms'] = created_at_ms
          hash['outputs'] = outputs.map(&:to_h) unless outputs.empty?
          hash['error'] = error.to_h if error
          hash
        end
      end

      # Marks every queued or running job +:interrupted+, with a
      # {Codes::INTERRUPTED} error, for a set reloaded after a restart: a job
      # nobody is watching any more should not show as running forever.
      #
      # @param jobs [Array<Job>]
      # @return [Array<Job>] the jobs, in-flight ones replaced
      def self.interrupt_in_flight(jobs)
        jobs.map do |job|
          next job unless job.in_flight?

          error = MediaError.new(Codes::INTERRUPTED, "media job #{job.id} was in flight when the process stopped",
                                 job_id: job.id)
          job.with(status: :interrupted, error: error)
        end
      end

      # One progress report from a wait. The first goes out before the first
      # poll, so a host that kills a silent pipe hears from the wait at once.
      JobProgress = Data.define(:job_id, :status, :progress, :elapsed_ms, :line) do
        # A report on +job+ after +elapsed_ms+.
        #
        # @param job [Job]
        # @param elapsed_ms [Integer]
        # @return [JobProgress]
        def self.of(job, elapsed_ms)
          pct = job.progress ? format(' %.0f%%', (job.progress * 100).clamp(0.0, 100.0)) : ''
          line = if elapsed_ms.zero?
                   "media job #{job.id} (#{job.model}) accepted, status=#{job.status}#{pct}; polling"
                 else
                   "media job #{job.id} status=#{job.status}#{pct} (elapsed #{elapsed_ms / 1000}s)"
                 end
          new(job_id: job.id, status: job.status, progress: job.progress, elapsed_ms: elapsed_ms, line: line)
        end

        # @return [Hash]
        def to_h
          hash = { 'job_id' => job_id, 'status' => status.to_s }
          hash['progress'] = progress if progress
          hash.merge('elapsed_ms' => elapsed_ms, 'line' => line)
        end
      end

      # The default poll ceiling: 12 minutes.
      DEFAULT_POLL_CEILING_MS = 12 * 60 * 1000

      # The default wait between polls: 5 seconds.
      DEFAULT_POLL_INTERVAL_MS = 5_000

      # The setting a timeout names by default.
      DEFAULT_CEILING_SETTING = 'media.poll_ceiling_ms'

      # How long to wait for a job, and how often to poll. +setting+ is the
      # config key a timeout tells the reader to raise: name the host's own.
      #
      # Serde shape (every field optional):
      #
      #   {"ceiling_ms": 720000, "poll_interval_ms": 5000, "setting": "media.poll_ceiling_ms"}
      WaitOptions = Data.define(:ceiling_ms, :poll_interval_ms, :setting) do
        def initialize(ceiling_ms: DEFAULT_POLL_CEILING_MS, poll_interval_ms: DEFAULT_POLL_INTERVAL_MS,
                       setting: DEFAULT_CEILING_SETTING)
          super(ceiling_ms: Integer(ceiling_ms), poll_interval_ms: Integer(poll_interval_ms), setting: setting.to_s)
        end

        # @param hash [Hash]
        # @return [WaitOptions]
        def self.from_h(hash) = new(**members.to_h { |m| [m, Media.get(hash, m)] }.compact)

        # @param value [WaitOptions, Hash, nil]
        # @return [WaitOptions]
        def self.coerce(value)
          case value
          when WaitOptions then value
          when nil then new
          else from_h(value)
          end
        end

        # Lowers the ceiling to +remaining_ms+ when that is sooner, naming
        # +setting+ as the limit to raise: for a wait inside a run with
        # deadlines, pass the time the run has left and the deadline's key,
        # so a timeout blames the limit that cut it short.
        #
        # @param remaining_ms [Integer]
        # @param setting [String] e.g. +"deadlines.total_ms"+
        # @return [WaitOptions]
        def bounded_by(remaining_ms, setting)
          remaining_ms < ceiling_ms ? with(ceiling_ms: remaining_ms, setting: setting.to_s) : self
        end

        # @return [Hash]
        def to_h = { 'ceiling_ms' => ceiling_ms, 'poll_interval_ms' => poll_interval_ms, 'setting' => setting }
      end
    end
  end
end
