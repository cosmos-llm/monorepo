# frozen_string_literal: true

module Cosmos
  module Llm
    module Backend
      # What the protocol drivers ({CodexApp}, {PiRpc}) share: their limits,
      # and the line channel to the process. Mirrors the Rust +driver+
      # module.
      #
      # == Process lifetime
      #
      # Both servers outlive a turn: the Codex app-server waits for the next
      # +turn/start+, and pi stays up after +agent_end+. So once the turn is
      # over (or the run fails or is cancelled) a driver ends the process the
      # same way every time ({BackendProcess#shutdown}):
      #
      # 1. close stdin, which both treat as "the host is done";
      # 2. wait {DriverSettings#exit_grace_ms} for it to exit;
      # 3. send +SIGTERM+ and wait {DriverSettings#term_grace_ms};
      # 4. kill it.
      #
      # {ExitInfo#signal} says which step ended it.
      #
      # == Watchdog and timeouts
      #
      # As for ACP: {DriverSettings#silence_limit_ms} fails a run whose
      # process prints nothing for that long (time spent waiting on our
      # approver or a person does not count), and requests other than the
      # prompt time out after {DriverSettings#request_timeout_ms}. Both
      # failures are marked retryable.
      module Driver
        # How often the cancel token and the steering queue are checked
        # while the process is quiet.
        POLL_SECONDS = 0.05

        # Limits for a protocol-driver run. Mirrors the Rust
        # +DriverSettings+; {#to_h} is its serde shape.
        #
        # @example
        #   Cosmos::Llm::Backend::Driver::DriverSettings.new.unarchive_timeout_ms # => 1500
        DriverSettings = Data.define(:silence_limit_ms, :request_timeout_ms, :cancel_grace_ms, :exit_grace_ms,
                                     :term_grace_ms, :unarchive_timeout_ms) do
          def initialize(silence_limit_ms: 600_000, request_timeout_ms: 120_000, cancel_grace_ms: 5_000,
                         exit_grace_ms: 5_000, term_grace_ms: 2_000, unarchive_timeout_ms: 1_500)
            super(silence_limit_ms: Integer(silence_limit_ms), request_timeout_ms: Integer(request_timeout_ms),
                  cancel_grace_ms: Integer(cancel_grace_ms), exit_grace_ms: Integer(exit_grace_ms),
                  term_grace_ms: Integer(term_grace_ms), unarchive_timeout_ms: Integer(unarchive_timeout_ms))
          end

          # @return [DriverSettings]
          def self.from_h(hash)
            hash = Wire.hash(hash, 'driver settings')
            new(**hash.slice(*members.map(&:to_s)).transform_keys(&:to_sym))
          end

          # @return [Float, nil] seconds; nil when disabled
          def silence = silence_limit_ms.positive? ? silence_limit_ms / 1000.0 : nil

          # @return [Float, nil] seconds; nil when disabled
          def request = request_timeout_ms.positive? ? request_timeout_ms / 1000.0 : nil

          # @return [Float] seconds
          def cancel_grace = cancel_grace_ms / 1000.0

          # @return [Float] seconds
          def exit_grace = exit_grace_ms / 1000.0

          # @return [Float] seconds
          def term_grace = term_grace_ms / 1000.0

          # @return [Float] seconds
          def unarchive = unarchive_timeout_ms / 1000.0

          # @return [Hash]
          def to_h = members.to_h { |m| [m.to_s, public_send(m)] }
        end

        # Why a driver stopped before its turn ended: +:rpc+ (an error
        # answer, in +error+), +:protocol+ (a nonsensical answer or a
        # refused prompt), +:eof+, +:silent+, +:timed_out+, +:cancelled+ or
        # +:io+.
        # @api private
        class Halt < StandardError
          attr_reader :kind, :error

          def initialize(kind, error = nil)
            @kind = kind
            @error = error
            super(error.to_s.empty? ? kind.to_s : "#{kind}: #{error}")
          end
        end

        # The line channel to a protocol process: reads JSON lines with the
        # watchdog, a deadline, the cancel token and an optional steering
        # handle checked between reads.
        # @api private
        class Line
          attr_reader :settings, :process

          def initialize(process, settings, cancel)
            @process = process
            @settings = settings
            @cancel = cancel
            @cancel_seen = false
            @framer = JsonLines.new
            @queue = []
            @eof = false
            touch
          end

          # Whether the cancel token has fired.
          def cancelled? = @cancel_seen

          # Time spent on our side (an approver, a person) is not silence.
          def touch
            @last_activity = Driver.now
          end

          # Writes one JSON line.
          #
          # @raise [Halt] +:io+ when stdin is closed
          def write(message)
            return if @process.write("#{JSON.generate(message)}\n")

            raise Halt.new(:io, "the backend's stdin is closed")
          end

          # The next thing that happens.
          #
          # @param deadline [Float, nil] a monotonic time
          # @param steer [SteerHandle, nil] an open handle whose messages
          #   wake the read
          # @return [Array] +[:msg, Hash]+, +[:text, String]+, +[:eof]+,
          #   +[:cancel]+ (once), +[:deadline]+, +[:silent]+ or
          #   +[:steer, Array<String>]+
          def next(deadline, steer: nil)
            loop do
              return @queue.shift unless @queue.empty?
              return [:eof] if @eof

              if @cancel && !@cancel_seen && @cancel.cancelled?
                @cancel_seen = true
                return [:cancel]
              end
              if steer
                texts = steer.take
                return [:steer, texts] unless texts.empty?
              end
              got = read(deadline, steer)
              return got if got
            end
          end

          private

          def read(deadline, steer)
            silence = @settings.silence && (@last_activity + @settings.silence)
            wake = [deadline, silence].compact.min
            timeout = wake && [wake - Driver.now, 0].max
            timeout = [timeout || POLL_SECONDS, POLL_SECONDS].min if (@cancel && !@cancel_seen) || steer
            chunk = @process.read(timeout: timeout)
            if chunk.nil?
              @eof = true
              enqueue(@framer.finish)
            elsif chunk == :timeout
              t = Driver.now
              return [:deadline] if deadline && t >= deadline
              return [:silent] if silence && t >= silence
            else
              @last_activity = Driver.now
              enqueue(@framer.push(chunk))
            end
            nil
          end

          def enqueue(frames)
            frames.each do |f|
              if f.json? then @queue << [:msg, f.value]
              elsif !f.value.strip.empty? then @queue << [:text, f.value]
              end
            end
          end
        end

        module_function

        # @return [Float] the monotonic clock, in seconds
        def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

        # Whether the provider-error pattern table calls a message
        # transient.
        def transient?(message) = Acp.transient?(message.to_s)

        # The +error+ message for a halt, and whether it is worth retrying.
        #
        # @return [Array(String, Boolean)]
        def describe(backend, stage, halt, stderr)
          tail = stderr.to_s.strip
          with_tail = ->(m) { tail.empty? ? m : "#{m}: #{tail}" }
          case halt.kind
          when :rpc then ["#{backend} #{stage} failed: #{halt.error}", transient?(halt.error.message)]
          when :protocol then ["#{backend} #{stage}: #{halt.error}", transient?(halt.error)]
          when :eof then [with_tail.call("#{backend} exited during #{stage}"), false]
          when :silent then ["#{backend} printed nothing for too long during #{stage} (idle timeout)", true]
          when :timed_out then ["#{backend} #{stage} timed out", true]
          when :cancelled then ["#{backend} #{stage} was cancelled", false]
          else [with_tail.call("#{backend} #{stage}: #{halt.error}"), false]
          end
        end

        # The denial text the model sees.
        def denial_text(reason) = reason ? "User denied: #{reason}" : 'User denied this tool call.'

        # Ends the process: killed at once for a wedged or gone server,
        # otherwise by the lifetime rules.
        #
        # @return [ExitInfo]
        def finish_process(process, settings, halt, kill_on: %i[silent timed_out io protocol])
          if halt && kill_on.include?(halt.kind)
            process.kill
            process.wait(grace: 2)
          else
            process.shutdown(grace: settings.exit_grace, term_grace: settings.term_grace)
          end
        end
      end

      # The protocol drivers' limits, at the top level as in Rust.
      DriverSettings = Driver::DriverSettings
    end
  end
end
