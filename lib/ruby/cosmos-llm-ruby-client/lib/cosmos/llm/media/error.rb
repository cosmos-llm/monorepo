# frozen_string_literal: true

require 'cosmos/llm/media/capability'

module Cosmos
  module Llm
    # Media generation (lib/TODO/-1137). See {Media}.
    module Media
      # Stable error codes, as the Rust +media::codes+. A code is a
      # contract; the message is not.
      module Codes
        # Waiting passed its ceiling.
        POLL_TIMEOUT = 'poll_timeout'
        # The caller cancelled the wait.
        CANCELLED = 'cancelled'
        # The job was cancelled at the provider.
        JOB_CANCELLED = 'job_cancelled'
        # The job was in flight when the process stopped.
        INTERRUPTED = 'interrupted'
        # The egress policy denied the request. Nothing was sent.
        EGRESS_DENIED = 'egress_denied'
        # The model does not make this kind of media.
        KIND_MISMATCH = 'kind_mismatch'
        # The model is not available at this provider.
        MODEL_UNAVAILABLE = 'model_unavailable'
        # The provider refused the content.
        SAFETY_REJECTION = 'safety_rejection'
        # Credit is spent.
        INSUFFICIENT_CREDIT = 'insufficient_credit'
        # A free benefit ended before dispatch; a new request would be paid.
        WAIVER_UNAVAILABLE = 'waiver_unavailable'
        # The provider throttled the request.
        RATE_LIMITED = 'rate_limited'
        # An HTTP error status with no more specific code.
        HTTP_STATUS = 'http_status'
        # The connection failed before a response arrived.
        TRANSPORT = 'transport'
        # The response could not be read.
        INVALID_RESPONSE = 'invalid_response'
        # The provider reported the job failed, with no more specific code.
        JOB_FAILED = 'job_failed'
        # The job finished with nothing to download.
        NO_OUTPUT = 'no_output'
        # The backend cannot do this (cancel, say).
        UNSUPPORTED = 'unsupported'
      end

      # Where a job is, as the Rust +JobStatus+: +:queued+ and +:running+
      # are in flight; +:done+, +:failed+, +:cancelled+ (at the provider) and
      # +:interrupted+ (in flight when the watching process stopped, outcome
      # unknown) are terminal.
      JOB_STATUSES = %i[queued running done failed cancelled interrupted].freeze

      # What a failure is about.
      SUBJECTS = %i[prompt input_image output_image].freeze

      # The one thing a failure's reader should do next, as the Rust +NextStep+:
      # +:revise_request+ (reword it or change the image), +:switch_model+,
      # +:open_settings+ (a credential, endpoint or policy is wrong),
      # +:add_credit+, +:confirm_paid_resubmission+ (a new request would be
      # paid; ask first), +:retry_later+ (transient) and +:contact_support+.
      NEXT_STEPS = %i[revise_request switch_model open_settings add_credit confirm_paid_resubmission retry_later
                      contact_support].freeze

      # Each code that proves a next step on its own.
      CODE_STEPS = {
        Codes::SAFETY_REJECTION => :revise_request, Codes::KIND_MISMATCH => :switch_model,
        Codes::MODEL_UNAVAILABLE => :switch_model, Codes::EGRESS_DENIED => :open_settings,
        Codes::INSUFFICIENT_CREDIT => :add_credit, Codes::WAIVER_UNAVAILABLE => :confirm_paid_resubmission,
        Codes::RATE_LIMITED => :retry_later, Codes::POLL_TIMEOUT => :retry_later, Codes::INTERRUPTED => :retry_later
      }.freeze

      # Statuses that prove a retry could help.
      TRANSIENT_STATUSES = [408, 425, 429, *500..599].freeze

      # Statuses that prove it cannot.
      PERMANENT_STATUSES = [400, 401, 402, 403, 404, 422].freeze

      # Classifies a failure into a next step, from the strongest evidence
      # first: the code, then a real HTTP status, then the producer's own
      # retry verdict. nil when nothing proves one: "not proven", never "no".
      #
      # @param code [String]
      # @param status [Integer, nil]
      # @param retryable [Boolean, nil]
      # @return [Symbol, nil]
      # @example
      #   Cosmos::Llm::Media.next_step_for('http_status', 402, nil) # => :add_credit
      #   Cosmos::Llm::Media.next_step_for('http_status', 400, nil) # => nil
      def self.next_step_for(code, status, retryable)
        CODE_STEPS[code.to_s] || (status && status_step(status)) || (retryable == true ? :retry_later : nil)
      end

      # @api private
      def self.status_step(status)
        case status
        when 401, 403 then :open_settings
        when 402 then :add_credit
        when 404 then :switch_model
        when *TRANSIENT_STATUSES then :retry_later
        end
      end

      # @api private
      def self.status_retryable(status)
        return true if TRANSIENT_STATUSES.include?(status)

        PERMANENT_STATUSES.include?(status) ? false : nil
      end

      # Longest provider message kept, in characters.
      PROVIDER_MESSAGE_CHARS = 500

      # @api private
      def self.truncate(text)
        text = text.to_s.strip
        text.length <= PROVIDER_MESSAGE_CHARS ? text : "#{text[0, PROVIDER_MESSAGE_CHARS]}…"
      end

      # @api private
      def self.secs(msec) = (msec % 1000).zero? ? "#{msec / 1000}s" : format('%.1fs', msec / 1000.0)

      # Why waiting stopped at the ceiling: the time spent, the job's status
      # at the last successful poll, the ceiling, and the setting to raise.
      PollTimeout = Data.define(:elapsed_ms, :last_status, :ceiling_ms, :setting) do
        def initialize(elapsed_ms:, last_status:, ceiling_ms:, setting:)
          super(elapsed_ms: Integer(elapsed_ms), last_status: Media.enum(last_status, JOB_STATUSES, 'job status'),
                ceiling_ms: Integer(ceiling_ms), setting: setting.to_s)
        end

        # @param hash [Hash]
        # @return [PollTimeout]
        def self.from_h(hash) = new(**members.to_h { |m| [m, Media.get(hash, m)] })

        # @param value [PollTimeout, Hash]
        # @return [PollTimeout]
        def self.coerce(value) = value.is_a?(PollTimeout) ? value : from_h(value)

        # @return [Hash]
        def to_h = { 'elapsed_ms' => elapsed_ms, 'last_status' => last_status.to_s, 'ceiling_ms' => ceiling_ms,
                     'setting' => setting }
      end

      # A media failure that says what to do next: the Rust +MediaError+,
      # raisable.
      #
      # - +code+: one of {Codes}, or a provider's own.
      # - +message+: one line for a person, written by us. {#to_s} adds
      #   +" [next step: <step>]"+.
      # - +subject+: one of {SUBJECTS}, when known.
      # - +retryable+, +next_step+: nil means "not proven", never "no".
      # - +status+, +retry_after_ms+: the HTTP status and +Retry-After+.
      # - +provider_message+: what the provider said, truncated. Untrusted
      #   text: wrap it before handing it to a model.
      # - +job_id+, +timeout+ (a {PollTimeout}).
      class MediaError < StandardError
        # The fields, in serde order.
        FIELDS = %i[code message subject retryable next_step status retry_after_ms provider_message job_id
                    timeout].freeze

        attr_reader(*(FIELDS - [:message]))

        # @param code [String]
        # @param message [String]
        # @param fields [Hash] the other {FIELDS}; +next_step+ defaults to
        #   what the code alone proves
        def initialize(code, message, **fields) # rubocop:disable Metrics/AbcSize,Metrics/MethodLength
          unknown = fields.keys - FIELDS
          raise ArgumentError, "unknown media error field #{unknown.first}" unless unknown.empty?

          @code = code.to_s
          @text = message.to_s
          @subject = fields[:subject] && Media.enum(fields[:subject], SUBJECTS, 'subject')
          @retryable = fields[:retryable]
          @next_step = fields.fetch(:next_step) { Media.next_step_for(@code, nil, nil) }
          @next_step &&= Media.enum(@next_step, NEXT_STEPS, 'next step')
          @status, @retry_after_ms, @job_id = fields.values_at(:status, :retry_after_ms, :job_id)
          @provider_message = fields[:provider_message]
          @timeout = fields[:timeout] && PollTimeout.coerce(fields[:timeout])
          super(rendered)
        end

        # @return [String] the message without the next step
        def message = @text

        # @return [String] the message and, when proven, the next step
        def to_s = rendered

        # @return [Boolean] only a proven +retryable+: an unproven one may be a second bill
        def retryable? = retryable == true

        # A copy with +fields+ changed.
        #
        # @return [MediaError]
        def with(**fields)
          current = FIELDS.to_h { |f| [f, f == :message ? @text : public_send(f)] }
          merged = current.merge(fields)
          MediaError.new(merged.delete(:code), merged.delete(:message), **merged)
        end

        # @return [MediaError] with +job_id+ set unless it already is
        def for_job(id) = job_id ? self : with(job_id: id.to_s)

        # Sets +retryable+ and reclassifies the next step if none was proven.
        #
        # @return [MediaError]
        def with_retryable(value)
          with(retryable: value, next_step: next_step || Media.next_step_for(code, status, value))
        end

        # @return [Hash] the serde shape; unset fields are left out
        def to_h
          hash = { 'code' => code, 'message' => @text }
          FIELDS.drop(2).each do |f|
            value = public_send(f)
            hash[f.to_s] = value.is_a?(Symbol) ? value.to_s : value unless value.nil?
          end
          hash['timeout'] = timeout.to_h if timeout
          hash
        end

        # @param hash [Hash] string or symbol keys
        # @return [MediaError]
        def self.from_h(hash)
          fields = (FIELDS - %i[code message]).to_h { |f| [f, Media.get(hash, f)] }.compact
          fields[:next_step] = nil unless fields.key?(:next_step)
          new(Media.get(hash, :code), Media.get(hash, :message), **fields)
        end

        # @return [Boolean]
        def ==(other) = other.is_a?(MediaError) && other.to_h == to_h
        alias eql? ==

        # @return [Integer]
        def hash = to_h.hash

        class << self
          # An HTTP error response. +what+ names the call (+"submit"+,
          # +"poll"+, +"download"+). 429 is {Codes::RATE_LIMITED}, other
          # statuses {Codes::HTTP_STATUS}.
          #
          # @return [MediaError]
          def from_status(what, status, body = '', retry_after_ms: nil)
            code = status == 429 ? Codes::RATE_LIMITED : Codes::HTTP_STATUS
            retryable = Media.status_retryable(status)
            message = body.to_s.strip.empty? ? nil : Media.truncate(body)
            new(code, "media #{what} failed with HTTP #{status}",
                status: status, retryable: retryable, next_step: Media.next_step_for(code, status, retryable),
                retry_after_ms: retry_after_ms, provider_message: message)
          end

          # A connection failure. A failed submit may still have reached the
          # provider and been billed, so unless +idempotent+ its +retryable+
          # stays unproven.
          #
          # @return [MediaError]
          def transport(what, detail, idempotent:)
            fields = idempotent ? { retryable: true, next_step: :retry_later } : {}
            new(Codes::TRANSPORT, "media #{what} failed: #{detail}", **fields)
          end

          # @return [MediaError] a response that could not be read
          def invalid_response(what, detail)
            new(Codes::INVALID_RESPONSE, "media #{what} returned an unreadable response: #{detail}")
          end

          # @param denial [Egress::Denial]
          # @return [MediaError] the egress policy said no; nothing was sent
          def egress(denial) = new(Codes::EGRESS_DENIED, "media egress denied: #{denial}", retryable: false)

          # @return [MediaError] the model makes +has+, not +wanted+
          def kind_mismatch(model, wanted, has)
            new(Codes::KIND_MISMATCH, "model #{model} makes #{has}, not #{wanted}", retryable: false)
          end

          # Waiting stopped at the ceiling. The job may still finish: wait on
          # the same {Job} again rather than submitting a new, paid one.
          #
          # @param timeout [PollTimeout]
          # @return [MediaError]
          def poll_timeout(job_id, timeout)
            message = "media job #{job_id} timed out after #{Media.secs(timeout.elapsed_ms)} waiting for it to " \
                      "finish (last status: #{timeout.last_status}, ceiling #{Media.secs(timeout.ceiling_ms)}); " \
                      "if jobs legitimately take longer, raise #{timeout.setting}"
            new(Codes::POLL_TIMEOUT, message, job_id: job_id.to_s, timeout: timeout)
          end

          # @return [MediaError] the caller cancelled the wait; the job may still be running
          def cancelled(job_id)
            new(Codes::CANCELLED, "waiting for media job #{job_id} was cancelled", job_id: job_id.to_s)
          end
        end

        private

        def rendered = next_step ? "#{@text} [next step: #{next_step}]" : @text
      end
    end
  end
end
