# frozen_string_literal: true

require 'cosmos/llm'

module Cosmos
  module Llm
    module Tool
      # The run's verdict: completion and output contract; see {Loop}.
      module Loop
        # @api private
        # @param value [Cosmos::Llm::Integrity::MarkerProtocol, Hash, true, nil]
        # @return [Cosmos::Llm::Integrity::MarkerProtocol, nil]
        def self.done_marker(value)
          case value
          when nil, false then nil
          when true then Cosmos::Llm::Integrity::MarkerProtocol.done
          else Cosmos::Llm::Integrity::MarkerProtocol.from_h(value)
          end
        end

        # How a {Run} reaches its {RunVerdict} (+lib/TODO/-1120+): the last
        # reply's visible text, finish reason and markers, and the paths
        # its successful writing calls named, for the output contract.
        class Run
          # The run's verdict: the one sent when it ended, or, while it
          # runs, what it would be now.
          #
          # @return [RunVerdict]
          def verdict = @verdict || verdict_for(@reason || :finished)

          # @return [RunWrites] the files the run's calls wrote (tracked
          #   with +output_contract:+ only)
          attr_reader :writes

          private

          def setup_verdict(options)
            @contract = options[:output_contract] && OutputContract.coerce(options[:output_contract])
            @contract_fs = options[:output_fs]
            raise ArgumentError, 'output_contract: needs output_fs: to read the file from' if @contract && !@contract_fs

            @writes = RunWrites.new
            @final = { text: '', markers: [], finish_reason: nil }
            @verdict = nil
          end

          # The system prompt, with the done marker's section.
          def marked(system)
            return system unless @done_marker

            section = @done_marker.prompt_section
            system ? "#{system}\n\n#{section}" : section
          end

          # The final turn so far: the reply as the filters let it through.
          def record_final(reply, finish_reason)
            @final = { text: reply&.text.to_s, markers: @output ? @output.markers.dup : [],
                       finish_reason: finish_reason }
          end

          # The files successful writing calls named, when a contract
          # wants them.
          def note_writes(calls, outcomes)
            return unless @contract

            calls.zip(outcomes) do |call, outcome|
              path = RunWrites.target_path(call.input)
              next unless path && !outcome.failed? && call_traits(call.name, call.input).writes?

              @writes = @writes.add(path)
            end
          end

          # Ends the run with +reason+, and sends its verdict.
          def stop!(reason)
            @reason = reason
            @verdict = verdict_for(reason)
            @log.run_verdict(@verdict)
            @on_event&.call(:run_verdict, @verdict)
            reason
          end

          # A run stopped for input reads as interrupted, the Rust stop
          # reason of an +exec+ run that stops for input.
          def verdict_for(reason)
            reason = :interrupted if reason == :awaiting_input
            evidence = CompletionEvidence.new(stop: reason, finish_reason: @final[:finish_reason],
                                              final_text: @final[:text], markers: @final[:markers],
                                              done_marker: @done_marker&.name)
            deliverable = @contract&.check(reason == :finished, @contract_fs, @writes)
            RunVerdict.new(completion: Completion.assess(evidence), deliverable: deliverable)
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
