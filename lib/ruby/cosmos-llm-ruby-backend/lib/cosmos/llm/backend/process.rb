# frozen_string_literal: true

module Cosmos
  module Llm
    module Backend
      # How much of stderr is kept for error messages.
      STDERR_TAIL_BYTES = 8 * 1024

      # Why a process could not be started.
      class SpawnError < StandardError; end

      # How a process ended: its exit code (nil when killed by a signal) and
      # the last {STDERR_TAIL_BYTES} of stderr.
      ExitInfo = Data.define(:code, :stderr_tail) do
        # Whether it exited 0.
        def success? = code == 0 # rubocop:disable Style/NumericPredicate
      end

      # A running backend. The prompt has been (or is being) delivered; read
      # its stdout until EOF ({#read} returns nil), then {#wait}.
      #
      # The process runs in its own process group, so {#kill} also stops
      # anything it started. Mirrors the Rust +BackendProcess+.
      class BackendProcess
        # Starts an invocation: writes the prompt file if there is one,
        # spawns the process with piped stdout and stderr, and writes the
        # stdin payload from a thread (so a large prompt cannot deadlock
        # against a full stdout pipe) before closing stdin.
        #
        # For a +:protocol+ invocation stdin stays open as the protocol
        # channel: {#write} to it, and {#close_stdin} when done.
        #
        # @param inv [Invocation]
        # @return [BackendProcess]
        # @raise [SpawnError]
        def self.spawn(inv)
          write_prompt_file(inv.prompt_file)
          new(inv)
        end

        # @api private
        def self.write_prompt_file(file)
          File.write(file.path, file.contents) if file
        rescue SystemCallError => e
          raise SpawnError, "could not write prompt file #{file.path}: #{e.message}"
        end

        # @return [Integer] the process id
        attr_reader :pid

        def initialize(inv)
          @prompt_file = inv.prompt_file&.path
          start(inv)
        rescue SystemCallError => e
          remove_prompt_file
          raise SpawnError, "could not start #{inv.program}: #{e.message}"
        end

        # Reads the next chunk of stdout.
        #
        # @param timeout [Numeric, nil] seconds to wait for output; nil waits
        # @return [String, nil, Symbol] bytes, nil at EOF, or +:timeout+
        def read(timeout: nil)
          return nil if @stdout.closed?
          return :timeout unless @stdout.wait_readable(timeout)

          @stdout.readpartial(16 * 1024)
        rescue IOError
          nil
        end

        # Reads all of stdout to EOF.
        #
        # @return [String]
        def read_to_end
          out = +''
          while (chunk = read)
            out << chunk
          end
          out
        end

        # Kills the process group.
        def kill = Probe.kill_group(@pid)

        # Writes to the open stdin of a +:protocol+ process.
        #
        # @param bytes [String]
        # @return [Boolean] false when stdin is not open (closed, or the
        #   process stopped reading)
        def write(bytes)
          return false unless @stdin_pipe && !@stdin_pipe.closed?

          @stdin_pipe.write(bytes)
          @stdin_pipe.flush
          true
        rescue Errno::EPIPE, IOError
          false
        end

        # Closes the open stdin of a +:protocol+ process: the agent's sign
        # that we are done.
        def close_stdin
          @stdin_pipe.close if @stdin_pipe && !@stdin_pipe.closed?
        rescue IOError
          nil
        end

        # Waits for the process to exit and collects the stderr tail. The
        # prompt file is removed.
        #
        # @param grace [Numeric, nil] seconds to wait before the process
        #   group is killed; nil waits as long as it takes
        # @return [ExitInfo]
        def wait(grace: nil)
          @stdout.close unless @stdout.closed?
          close_stdin
          kill if grace && !@waiter.join(grace)
          status = @waiter.value
          @stdin_thread&.join
          # A grandchild can keep stderr open after the process exits; don't
          # wait on it for long.
          tail = @stderr_thread.join(2) ? @stderr_thread.value : ''
          Probe.kill_group(@pid)
          ExitInfo.new(code: status.exitstatus, stderr_tail: tail)
        ensure
          remove_prompt_file
        end

        private

        def start(inv)
          out_r, out_w = IO.pipe
          err_r, err_w = IO.pipe
          protocol = inv.prompt_method == :protocol
          in_r, in_w = inv.stdin || protocol ? IO.pipe : [File::NULL, nil]
          begin
            @pid = Probe.spawn_retrying(inv.env, inv.program, inv.args, chdir: inv.cwd, in: in_r, out: out_w,
                                                                        err: err_w)
          ensure
            [out_w, err_w].each(&:close)
            in_r.close if in_r.is_a?(IO)
          end
          @stdout = out_r
          @stdout.binmode
          @waiter = Process.detach(@pid)
          @stderr_thread = Thread.new { tail_of(err_r) }
          if protocol
            @stdin_pipe = in_w
            @stdin_pipe.sync = true
          else
            @stdin_thread = in_w && Thread.new { write_stdin(in_w, inv.stdin) }
          end
        rescue SystemCallError
          [out_r, err_r, in_w].each { |io| io.close if io.is_a?(IO) && !io.closed? }
          raise
        end

        # A CLI that exits without reading stdin closes the pipe; that is
        # its business, and its exit status will say so.
        def write_stdin(pipe, payload)
          pipe.write(payload)
        rescue Errno::EPIPE, IOError
          nil
        ensure
          pipe.close unless pipe.closed?
        end

        def tail_of(io)
          tail = +''
          loop do
            tail << io.readpartial(4096)
            tail = tail.byteslice(-STDERR_TAIL_BYTES, STDERR_TAIL_BYTES) if tail.bytesize > STDERR_TAIL_BYTES * 2
          end
        rescue IOError
          tail = tail.byteslice(-STDERR_TAIL_BYTES, STDERR_TAIL_BYTES) if tail.bytesize > STDERR_TAIL_BYTES
          io.close unless io.closed?
          Probe.lossy(tail)
        end

        def remove_prompt_file
          File.delete(@prompt_file) if @prompt_file && File.exist?(@prompt_file)
        rescue SystemCallError
          nil
        end
      end
    end
  end
end
