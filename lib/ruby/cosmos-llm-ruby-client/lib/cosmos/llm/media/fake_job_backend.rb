# frozen_string_literal: true

require 'cosmos/llm/media/client'

module Cosmos
  module Llm
    module Media
      # A scripted {JobBackend} with no network, for tests: the Rust
      # +FakeJobBackend+. Each poll takes the next step of the script; an
      # empty script reports +:running+. It records submits, polls, cancels
      # and downloads, and whether each download would have carried
      # credentials ({Media.attach_auth?}).
      #
      # Steps (build them with the class methods):
      #
      # - {.status}: the job moves to a status, with optional progress and
      #   +Retry-After+;
      # - {.done}: the job finishes with outputs;
      # - {.failed}: the provider reports the job failed;
      # - {.error}: the poll itself fails.
      #
      # @example
      #   fake = Cosmos::Llm::Media::FakeJobBackend.new('fake', 'https://media.fake/v1')
      #                                            .then(FakeJobBackend.done('https://cdn.fake/a.mp4'))
      #                                            .with_asset('https://cdn.fake/a.mp4', 'bytes')
      class FakeJobBackend
        include JobBackend

        # A download, and whether it would carry the provider's credentials.
        DownloadRecord = Data.define(:url, :authorized)

        # @return [String]
        attr_reader :provider

        # @return [String, nil]
        attr_reader :base_url

        # @return [Array<MediaRequest>]
        attr_reader :submits

        # @return [Integer]
        attr_reader :polls, :cancels

        # @return [Array<DownloadRecord>]
        attr_reader :downloads

        # @param provider [String]
        # @param base_url [String, nil]
        # @param created_at_ms [Integer] the creation time of every job
        def initialize(provider, base_url, created_at_ms: 0) # rubocop:disable Metrics/MethodLength
          @provider = provider.to_s
          @base_url = base_url
          @created_at_ms = created_at_ms
          @script = []
          @submit_error = nil
          @submits = []
          @polls = 0
          @cancels = 0
          @downloads = []
          @assets = {}
          @next_id = 0
          @lock = Mutex.new
        end

        class << self
          # @return [Hash] a step: the job moves to +status+
          def status(status = :running, progress: nil, retry_after_ms: nil)
            { kind: :status, status: status, progress: progress, retry_after_ms: retry_after_ms }
          end

          # @return [Hash] a step: the job finishes with these outputs
          def done(*outputs)
            { kind: :done, outputs: outputs.map { |o| o.is_a?(MediaOutput) ? o : MediaOutput.new(url: o) } }
          end

          # @param error [MediaError]
          # @return [Hash] a step: the provider reports the job failed
          def failed(error) = { kind: :failed, error: error }

          # @param error [MediaError]
          # @return [Hash] a step: the poll fails
          def error(error) = { kind: :error, error: error }
        end

        # Adds a step to the script.
        #
        # @return [self]
        def then(step)
          @lock.synchronize { @script << step }
          self
        end

        # Makes every submit fail with +error+.
        #
        # @return [self]
        def failing_submit(error)
          @submit_error = error
          self
        end

        # Serves +bytes+ at +url+; any other download is a 404.
        #
        # @return [self]
        def with_asset(url, bytes)
          @assets[url.to_s] = bytes
          self
        end

        # @return [Job]
        def submit(request)
          @lock.synchronize do
            @submits << request
            raise @submit_error if @submit_error

            @next_id += 1
            id = "job-#{@next_id}"
            Job.new(id: id, provider: provider, model: request.model, kind: request.kind,
                    poll_url: "#{base_url || 'fake:'}/jobs/#{id}", created_at_ms: @created_at_ms)
          end
        end

        # @return [PollUpdate]
        def poll(job)
          step = @lock.synchronize do
            @polls += 1
            @script.shift || FakeJobBackend.status
          end
          apply(job, step)
        end

        # @return [Job]
        def cancel(job)
          @lock.synchronize { @cancels += 1 }
          job.with(status: :cancelled)
        end

        # @return [Download]
        def download(output)
          @lock.synchronize do
            @downloads << DownloadRecord.new(url: output.url, authorized: Media.attach_auth?(output.url, base_url))
            bytes = @assets[output.url]
            raise MediaError.from_status('download', 404, 'not found') unless bytes

            Download.new(bytes: bytes, mime: output.mime)
          end
        end

        private

        def apply(job, step)
          case step[:kind]
          when :status then job = job.with(status: step[:status], progress: step[:progress] || job.progress)
          when :done then job = job.with(status: :done, progress: 1.0, outputs: step[:outputs])
          when :failed then job = job.with(status: :failed, error: step[:error])
          else raise step[:error]
          end
          PollUpdate.new(job: job.with(provider_status: job.status.to_s), retry_after_ms: step[:retry_after_ms])
        end
      end
    end
  end
end
