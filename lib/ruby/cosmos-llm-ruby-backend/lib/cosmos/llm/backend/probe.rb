# frozen_string_literal: true

module Cosmos
  module Llm
    module Backend
      # Running a short probe command with a timeout. Mirrors the Rust
      # crate's private +exec+ module.
      # @api private
      module Probe
        # Largest amount of probe output kept, per stream.
        MAX_OUTPUT = 1 << 20

        # How a probe ended: +:exited+ (with +code+, nil when killed by a
        # signal; +output+ is stdout, then stderr, joined by a newline),
        # +:timed_out+, or +:spawn_failed+ (with +error+).
        Result = Data.define(:status, :code, :output, :stdout, :error) do
          def self.exited(code, stdout, stderr)
            new(status: :exited, code: code, output: "#{stdout}\n#{stderr}", stdout: stdout, error: nil)
          end

          def self.timed_out = new(status: :timed_out, code: nil, output: '', stdout: '', error: nil)

          def self.spawn_failed(error) = new(status: :spawn_failed, code: nil, output: '', stdout: '', error: error)

          def exited? = status == :exited
          def success? = exited? && code.zero?
        end

        module_function

        # Runs +program args+ with stdin closed, in its own process group,
        # and kills the group after +timeout+ seconds.
        #
        # @return [Result]
        def run(program, args, env: {}, timeout: 5)
          out_r, out_w = IO.pipe
          err_r, err_w = IO.pipe
          pid = spawn_retrying(env, program, args, in: File::NULL, out: out_w, err: err_w)
          out_w.close
          err_w.close
          readers = [out_r, err_r].map { |io| Thread.new { read_capped(io) } }
          waiter = Process.detach(pid)
          unless waiter.join(timeout)
            kill_group(pid)
            waiter.join
            readers.each { |t| t.join(1) || t.kill }
            return Result.timed_out
          end
          # A grandchild may still hold the pipes open; it goes with the group.
          kill_group(pid)
          stdout, stderr = readers.map { |t| t.join(2)&.value || '' }
          Result.exited(waiter.value.exitstatus, stdout, stderr)
        rescue SystemCallError => e
          [out_w, err_w].each { |io| io.close unless io.closed? }
          Result.spawn_failed(e.message)
        ensure
          [out_r, err_r].each { |io| io.close unless io.nil? || io.closed? }
        end

        # Spawns without a shell, retrying a few times on +ETXTBSY+: an
        # executable that was just written (an install in progress, or a
        # test's fake CLI) can be briefly busy while another thread's fork
        # still holds it open.
        #
        # @return [Integer] the pid
        def spawn_retrying(env, program, args, **redirects)
          attempt = 0
          begin
            Process.spawn(env, [program.to_s, program.to_s], *args.map(&:to_s), pgroup: true, **redirects)
          rescue Errno::ETXTBSY
            attempt += 1
            raise if attempt > 5

            sleep(0.02 * attempt)
            retry
          end
        end

        # Kills a process group, ignoring one that is already gone.
        def kill_group(pid)
          Process.kill('KILL', -pid)
        rescue Errno::ESRCH, Errno::EPERM
          nil
        end

        def read_capped(io)
          buf = +''
          loop do
            chunk = io.readpartial(65_536)
            buf << chunk if buf.bytesize < MAX_OUTPUT
          end
        rescue IOError
          lossy(buf.byteslice(0, MAX_OUTPUT))
        end

        # @return [String] UTF-8, invalid bytes replaced
        def lossy(bytes)
          bytes.dup.force_encoding(Encoding::UTF_8).scrub('�')
        end
      end
    end
  end
end
