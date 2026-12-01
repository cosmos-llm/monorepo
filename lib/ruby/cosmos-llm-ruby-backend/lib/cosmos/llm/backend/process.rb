# frozen_string_literal: true

require 'fileutils'

module Cosmos
  module Llm
    module Backend
      # How much of stderr is kept for error messages.
      STDERR_TAIL_BYTES = 8 * 1024

      # Why a process could not be started.
      class SpawnError < StandardError; end

      # How a process ended: its exit code (nil when killed by a signal), the
      # signal that ended it (15 for +SIGTERM+, 9 for +SIGKILL+; nil when it
      # exited) and the last {STDERR_TAIL_BYTES} of stderr.
      ExitInfo = Data.define(:code, :stderr_tail, :signal) do
        def initialize(code:, stderr_tail:, signal: nil)
          super
        end

        # Whether it exited 0.
        def success? = code == 0 # rubocop:disable Style/NumericPredicate
      end

      # A running backend. The prompt has been (or is being) delivered; read
      # its stdout until EOF ({#read} returns nil), then {#wait}.
      #
      # The process runs in its own process group, so {#kill} also stops
      # anything it started. Mirrors the Rust +BackendProcess+.
      class BackendProcess
        # Starts an invocation: writes the prompt file if there is one, the
        # MCP files ({Invocation#files}, merged into what is there) and the
        # Claude MCP config ({Invocation#mcp_config}, readable only by us),
        # spawns the process with piped stdout and stderr, and writes the
        # stdin payload from a thread (so a large prompt cannot deadlock
        # against a full stdout pipe) before closing stdin.
        #
        # For a +:protocol+ invocation stdin stays open as the protocol
        # channel: {#write} to it, and {#close_stdin} when done. With
        # +stdin_jsonl+ steering it stays open after the payload for
        # {#write_line}, until {#close_stdin}.
        #
        # First of all the run's own directory ({Invocation#temp_cwd}) is
        # made and its scratch files ({Invocation#scratch_files}) written.
        # Neither may exist already, so a planted file or link is never
        # followed. Both are removed with the prompt file.
        #
        # @param inv [Invocation]
        # @return [BackendProcess]
        # @raise [SpawnError]
        def self.spawn(inv)
          scratch = make_scratch(inv)
          begin
            write_prompt_file(inv.prompt_file)
            written = write_mcp(inv)
          rescue SpawnError
            remove_scratch(scratch)
            raise
          end
          new(inv, written, scratch)
        end

        # Makes the run's directory and writes its scratch files.
        #
        # @return [Array<String>] what to remove afterwards: files, then the
        #   directory
        # @api private
        def self.make_scratch(inv)
          made = []
          path = inv.cwd
          if inv.temp_cwd
            Dir.mkdir(path, 0o700)
            made << path
          end
          inv.scratch_files.each do |f|
            path = f.path
            File.open(path, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |io| io.write(f.contents) }
            made.unshift(path)
          end
          made
        rescue SystemCallError => e
          remove_scratch(made)
          raise SpawnError, "could not create #{path}: #{e.message}"
        end

        # @api private
        def self.remove_scratch(paths)
          paths.each do |p|
            File.directory?(p) && !File.symlink?(p) ? FileUtils.rm_rf(p) : File.delete(p)
          rescue SystemCallError
            nil
          end
        end

        # @api private
        def self.write_prompt_file(file, perm: 0o644)
          File.write(file.path, file.contents, perm: perm) if file
        rescue SystemCallError => e
          raise SpawnError, "could not write prompt file #{file.path}: #{e.message}"
        end

        # @api private
        def self.write_mcp(inv)
          write_prompt_file(inv.mcp_config, perm: 0o600)
          begin
            Mcp.write_files(inv.cwd, inv.files)
          rescue Mcp::InjectError => e
            File.delete(inv.mcp_config.path) if inv.mcp_config && File.exist?(inv.mcp_config.path)
            raise SpawnError, e.message
          end
        end

        # @return [Integer] the process id
        attr_reader :pid

        def initialize(inv, written = nil, scratch = [])
          @prompt_file = inv.prompt_file&.path
          @mcp_config = inv.mcp_config&.path
          @written = written
          @scratch = scratch
          start(inv)
        rescue SystemCallError => e
          remove_files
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

        # Kills the process group, and puts back the files written for it.
        def kill
          Probe.kill_group(@pid)
          remove_files
        end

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

        # Whether stdin is still open for {#write_line} (+stdin_jsonl+
        # steering).
        def stdin_open? = !@lines.nil? && !@lines.closed? && @stdin_thread.alive?

        # Queues a line for a stdin kept open for steering, after the
        # payload and any earlier lines.
        #
        # @param line [String]
        # @return [Boolean] false when stdin is not open
        def write_line(line)
          return false unless stdin_open?

          @lines.push(line)
          true
        rescue ClosedQueueError
          false
        end

        # Closes stdin: the open stdin of a +:protocol+ process (the agent's
        # sign that we are done), or one kept open for steering, once the
        # queued lines are written.
        def close_stdin
          @lines&.close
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
          ExitInfo.new(code: status.exitstatus, stderr_tail: tail, signal: status.termsig)
        ensure
          remove_files
        end

        # Ends a process whose stdin is the protocol channel, by the rules
        # the protocol drivers follow ({Driver}): close stdin, wait +grace+
        # seconds for it to exit, then send +SIGTERM+ and wait +term_grace+,
        # then kill it. {ExitInfo#signal} says which step ended it.
        #
        # @param grace [Numeric] seconds after closing stdin
        # @param term_grace [Numeric] seconds after +SIGTERM+
        # @return [ExitInfo]
        def shutdown(grace:, term_grace:)
          close_stdin
          unless @waiter.join(grace)
            terminated = begin
              Process.kill('TERM', @pid)
              true
            rescue Errno::ESRCH, Errno::EPERM
              false
            end
            kill unless terminated && @waiter.join(term_grace)
          end
          wait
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
            @lines = Thread::Queue.new if in_w && inv.steering.type == :stdin_jsonl
            @stdin_thread = in_w && Thread.new { write_stdin(in_w, inv.stdin, @lines) }
          end
        rescue SystemCallError
          [out_r, err_r, in_w].each { |io| io.close if io.is_a?(IO) && !io.closed? }
          raise
        end

        # A CLI that exits without reading stdin closes the pipe; that is
        # its business, and its exit status will say so.
        def write_stdin(pipe, payload, lines)
          pipe.write(payload)
          return unless lines

          pipe.flush
          while (line = lines.pop)
            pipe.write(line)
            pipe.flush
          end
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

        def remove_files
          @written&.restore
          [@prompt_file, @mcp_config].each do |path|
            File.delete(path) if path && File.exist?(path)
          rescue SystemCallError
            nil
          end
          BackendProcess.remove_scratch(@scratch) if @scratch
          @scratch = nil
        end
      end
    end
  end
end
