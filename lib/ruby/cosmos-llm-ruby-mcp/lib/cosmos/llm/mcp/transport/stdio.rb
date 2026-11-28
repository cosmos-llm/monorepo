# frozen_string_literal: true

require 'json'
require 'open3'

module Cosmos
  module Llm
    module MCP
      # How messages reach a server. A transport carries JSON-RPC hashes; the
      # {Session} numbers the requests and reads the replies.
      #
      # Every transport has the same five methods:
      #
      # - +open(&on_message)+ connects; +on_message+ gets each message the
      #   server sends on its own (a notification, or a request to us) and
      #   returns the reply to send, or nil;
      # - +request(message, timeout:)+ sends a request and returns its reply;
      # - +notify(message)+ sends a notification;
      # - +alive?+ and +close+.
      #
      # A custom transport (+Server.transport+) implements these too.
      module Transport
        # A server run as a subprocess, speaking newline-delimited JSON-RPC
        # on its stdin and stdout (as the Rust +ToolServer+ and its relay
        # do). The command runs without a shell. A reader thread hands each
        # reply to the request waiting on its id; stderr is kept (its last
        # lines) for error messages.
        #
        # @example
        #   Transport::Stdio.new(command: 'npx', args: ['-y', '@modelcontextprotocol/server-everything'])
        class Stdio
          # Lines of stderr kept for error messages.
          STDERR_LINES = 20

          # Seconds +close+ waits for the process to exit before it signals.
          CLOSE_GRACE = 2

          # @return [Array<String>] the command and its arguments
          attr_reader :argv

          # @param command [String, Array<String>] the program, or the program
          #   and its arguments
          # @param args [Array<String>] more arguments
          # @param env [Hash{String=>String}] added to the environment
          # @param cwd [String, nil] the working directory
          def initialize(command:, args: [], env: {}, cwd: nil)
            @argv = [*Array(command), *args].map(&:to_s)
            raise ArgumentError, 'an MCP stdio server needs a command' if @argv.empty?

            @env = env.to_h { |k, v| [k.to_s, v&.to_s] }
            @cwd = cwd
            @pending = {}
            @lock = Mutex.new
            @write_lock = Mutex.new
            @stderr_tail = []
            @closed = true
          end

          # @return [Symbol]
          def kind = :stdio

          # Starts the process.
          #
          # @yield [Hash] each message that is not a reply
          # @return [self]
          # @raise [ConnectionError] when it cannot start
          def open(&on_message)
            @on_message = on_message
            options = @cwd ? { chdir: @cwd } : {}
            @stdin, @stdout, @stderr, @wait = Open3.popen3(@env, [@argv.first, @argv.first], *@argv.drop(1),
                                                           **options)
            @closed = false
            @reader = Thread.new { read_loop }
            @stderr_reader = Thread.new { drain_stderr }
            self
          rescue SystemCallError => e
            raise ConnectionError, "could not start MCP server #{@argv.first}: #{e.message}"
          end

          # @param message [Hash] a request with an +id+
          # @param timeout [Numeric, nil] seconds
          # @return [Hash] the reply
          # @raise [ConnectionError] when the process exits first
          # @raise [TimeoutError] when no reply comes in time
          def request(message, timeout: nil)
            queue = Queue.new
            open = @lock.synchronize { @pending[message['id']] = queue unless @closed }
            raise ConnectionError, gone_message unless open

            write(message)
            reply = queue.pop(timeout: timeout)
            return reply if reply.is_a?(Hash)
            raise ConnectionError, gone_message if reply == :closed

            raise TimeoutError, "MCP server #{@argv.first} did not answer #{message['method']} in #{timeout}s"
          ensure
            @lock.synchronize { @pending.delete(message['id']) }
          end

          # @param message [Hash]
          # @return [void]
          def notify(message) = write(message)

          # @return [Boolean] whether the process is running and reading
          def alive? = !@closed && @wait&.alive?

          # Closes stdin, waits a moment, then terminates the process.
          #
          # @return [void]
          def close
            fail_pending
            @stdin&.close unless @stdin&.closed?
            return unless @wait

            stop_process
            [@reader, @stderr_reader].each { |t| t&.join(CLOSE_GRACE) }
            [@stdout, @stderr].each { |io| io.close unless io.closed? }
          rescue IOError
            nil
          end

          # @return [String] the last lines the server wrote to stderr
          def stderr_tail = @lock.synchronize { @stderr_tail.join }

          private

          def write(message)
            @write_lock.synchronize { @stdin.write("#{JSON.generate(message)}\n") }
          rescue IOError, SystemCallError => e
            fail_pending
            raise ConnectionError, "#{gone_message} (#{e.class.name.split('::').last})"
          end

          def read_loop
            while (line = @stdout.gets)
              message = parse(line)
              dispatch(message) if message
            end
          rescue IOError, SystemCallError
            nil
          ensure
            fail_pending
          end

          def parse(line)
            line = line.strip
            return nil if line.empty?

            message = JSON.parse(line)
            message.is_a?(Hash) ? message : nil
          rescue JSON::ParserError
            nil
          end

          def dispatch(message)
            if message.key?('id') && !message.key?('method')
              queue = @lock.synchronize { @pending[message['id']] }
              queue&.push(message)
            else
              reply = @on_message&.call(message)
              write(reply) if reply
            end
          rescue ConnectionError
            nil
          end

          def drain_stderr
            while (line = @stderr.gets)
              @lock.synchronize do
                @stderr_tail << line
                @stderr_tail.shift while @stderr_tail.size > STDERR_LINES
              end
            end
          rescue IOError, SystemCallError
            nil
          end

          def fail_pending
            @lock.synchronize do
              @closed = true
              @pending.each_value { |queue| queue.push(:closed) }
            end
          end

          def stop_process
            return if @wait.join(CLOSE_GRACE)

            signal('TERM')
            signal('KILL') unless @wait.join(CLOSE_GRACE)
            @wait.join
          end

          def signal(name)
            Process.kill(name, @wait.pid)
          rescue SystemCallError
            nil
          end

          def gone_message
            tail = stderr_tail.strip
            status = @wait && !@wait.alive? ? " (#{@wait.value})" : ''
            msg = "MCP server #{@argv.first} is not running#{status}"
            tail.empty? ? msg : "#{msg}: #{tail.lines.last(3).join.strip}"
          end
        end
      end
    end
  end
end
