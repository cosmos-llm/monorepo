# frozen_string_literal: true

require 'cosmos/llm/virtual_filesystem'

module Cosmos
  module Llm
    module Tool
      module Preset
        # A {Workspace}'s write log: the files its tools wrote, for an
        # output contract (+Cosmos::Llm::Tool::OutputContract+,
        # +lib/TODO/-1120+; the Rust +FileTracker::run_writes+).
        #
        # @example Check that a run wrote its report
        #   since = ws.write_mark
        #   Cosmos::Llm::Tool::Loop.run(client: client, tools: [Preset.write(ws)], user: 'Write the report')
        #   ws.check_output_contract({ path: 'report.md', must_be_written_this_run: true }, since: since)
        module WorkspaceWrites
          # The paths written, in order, thread-safe.
          # @api private
          class Log
            def initialize
              @paths = []
              @lock = Mutex.new
            end

            def add(paths)
              @lock.synchronize { @paths.concat(paths) }
            end

            def size
              @lock.synchronize { @paths.size }
            end

            def since(mark)
              @lock.synchronize { @paths.drop(mark) }
            end
          end

          # Logs +paths+ as written by a tool. {Workspace#write_all} calls
          # it; so does a tool that writes another way (+exec+'s output
          # files).
          #
          # @param paths [Array<String>]
          # @return [void]
          def note_writes(paths)
            @write_log.add(paths.map { |path| VirtualFilesystem::Store.normalize_path(path.to_s) })
          end

          # How many writes the log holds: pass it to {#run_writes} later to
          # see only what was written after this point (a run's start).
          #
          # @return [Integer]
          def write_mark
            @write_log.size
          end

          # The files the tools wrote since +since+ ({#write_mark}), each
          # once, in the order first written.
          #
          # @param since [Integer] a {#write_mark}; 0 is every write
          # @return [Cosmos::Llm::Tool::RunWrites]
          def run_writes(since: 0)
            Cosmos::Llm::Tool::RunWrites.new(paths: @write_log.since(since))
          end

          # Checks +contract+ against this workspace and what the tools
          # wrote since +since+.
          #
          # @param contract [Cosmos::Llm::Tool::OutputContract, Hash, String]
          # @param succeeded [Boolean] whether the run itself finished
          # @param since [Integer] a {#write_mark}
          # @return [Cosmos::Llm::Tool::DeliverableCheck]
          def check_output_contract(contract, succeeded: true, since: 0)
            Cosmos::Llm::Tool::OutputContract.coerce(contract).check(succeeded, self, run_writes(since: since))
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
