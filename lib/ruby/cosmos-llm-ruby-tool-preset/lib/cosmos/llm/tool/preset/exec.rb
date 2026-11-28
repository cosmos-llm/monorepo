# frozen_string_literal: true

require 'cosmos/llm/tool'
require 'json'
require_relative 'sandbox_policy'
require_relative 'sandbox'
require_relative 'escalation'
require_relative 'exec_container'

module Cosmos
  module Llm
    module Tool
      # Pre-defined tools (see +cosmos/llm/tool/preset.rb+).
      module Preset
        # The +exec+ tool: shell commands in a sandbox over a {Workspace}.
        #
        # Each call copies the workspace's changed files into a run
        # directory, runs +/bin/sh -c command+ there under a {SandboxPolicy}
        # through a {Sandbox} backend ({Sandbox::Gvisor} by default), and
        # reads back what the command changed ({ExecContainer}):
        #
        # - **Changes** are written to the workspace's store (+apply_changes+,
        #   on by default) without refreshing the read stamps, so the file
        #   tools see them as changed since the model last read them, and
        #   +edit+ asks for a fresh +read+. Deletions are applied too. Binary
        #   files are not written to the store; images and PDFs come back as
        #   attachments.
        # - **Output**: stdout and stderr are each kept head and tail (20,000
        #   characters by default), and streamed line by line as tool
        #   progress (+Tool.progress+) in a loop.
        # - **Network**: a command refused the network by +network: none+ is
        #   reported with +network_blocked: true+ and a note.
        # - **Escalation**: with +escalate_to:+, the model may name a wider
        #   sandbox per call; each such call needs a single-use approval (see
        #   {Escalation}).
        # - **Effect** per call: +:read_only+ for commands
        #   {Tool::ShellEffect.command_effect} reads as only reading (+cat+,
        #   +ls+, +git diff+), +:unknown+ otherwise.
        #
        # An unsupported host or policy makes the call an error: nothing
        # runs, and it never falls back to running unsandboxed.
        #
        # @example
        #   ws = Preset.workspace(fs)
        #   exec = Preset.exec(ws, escalate_to: [Preset::SandboxPolicy.online])
        #   exec.call(command: 'ruby main.rb')[:stdout]
        #
        # @param source [Workspace, VirtualFilesystem::Store, VirtualFilesystem::Filesystem]
        # @param allowlist [Array<String>, nil] if given, only commands whose
        #   first word is listed run
        # @param sandbox [SandboxPolicy] the default policy
        # @param escalate_to [Array<SandboxPolicy>] wider policies a call may ask for
        # @param backend [#run, #supported?] see {Sandbox}
        # @param apply_changes [Boolean] write the command's changes to the store
        # @param attachments [Boolean] return changed images and PDFs as attachments
        # @param verify [Boolean] raise {Sandbox::Unsupported} now when the
        #   backend cannot run here or cannot enforce a policy
        # @return [Cosmos::Llm::Tool::Definition]
        def self.exec(source, allowlist: nil, sandbox: SandboxPolicy.isolated, escalate_to: [], # rubocop:disable Metrics/ParameterLists
                      backend: Sandbox.default, apply_changes: true, attachments: true, verify: false)
          Sandbox.verify!(backend, sandbox, *escalate_to) if verify
          container = ExecContainer.new(source, backend: backend, apply_changes: apply_changes)
          Exec.new(container, Escalation.new(sandbox, escalate_to), allowlist: allowlist,
                                                                    attachments: attachments).definition
        end

        # Images and PDFs a run wrote, as content blocks for the tool result.
        #
        # @api private
        module Attachments
          # The most attachments one call returns.
          MAX = 8
          # The largest file returned as an attachment.
          MAX_BYTES = 5 * 1024 * 1024
          # Media types returned as attachments.
          TYPES = %r{\A(?:image/|application/pdf\z)}.freeze

          # @param path [String]
          # @return [Boolean] whether a file at +path+ is returned as an attachment
          def self.type?(path)
            type = Cosmos::Llm::Tool::Attachment.media_type_for(path)
            !type.nil? && type.match?(TYPES)
          end

          # @param files [Array<Array(String, String)>] +[path, bytes]+ pairs
          # @return [Array<Object>] image and document blocks
          def self.blocks(files)
            files.filter_map { |path, bytes| block(path, bytes) }.first(MAX)
          end

          # @api private
          def self.block(path, bytes)
            return nil unless bytes && type?(path) && bytes.bytesize <= MAX_BYTES

            type = Cosmos::Llm::Tool::Attachment.media_type_for(path)
            if type.start_with?('image/')
              Cosmos::Llm::Tool.image(bytes, media_type: type)
            else
              Cosmos::Llm::Tool.document(bytes, media_type: type)
            end
          end

          # +result+, or an {Outcome} holding it as JSON followed by +blocks+.
          #
          # @param result [Hash]
          # @param blocks [Array<Object>]
          # @return [Hash, Outcome]
          def self.result(result, blocks)
            return result if blocks.empty?

            Cosmos::Llm::Tool::Outcome.new(content: [JSON.generate(result), *blocks],
                                           is_error: result[:success] == false && result.key?(:error),
                                           display: result)
          end
        end

        # The +exec+ tool's definition and handler.
        #
        # @api private
        class Exec
          # What the model reads about the tool.
          DESCRIPTION = 'Run a shell command in a sandbox over the workspace files. Changed files are written ' \
                        'back to the workspace; read a file again before editing it.'

          # The command of a call's raw input.
          def self.command_of(input)
            input['command'] || input[:command]
          end

          def initialize(container, escalation, allowlist:, attachments:)
            @container = container
            @escalation = escalation
            @allowlist = allowlist
            @attachments = attachments
          end

          # @return [Cosmos::Llm::Tool::Definition]
          def definition
            tool = Cosmos::Llm::Tool.define(:exec, register: false)
            tool.description DESCRIPTION
            declare_parameters(tool)
            @escalation.declare(tool) { |input| { 'command' => Exec.command_of(input).to_s } }
            tool.effect { |input| Cosmos::Llm::Tool::ShellEffect.command_effect(Exec.command_of(input)) }
            handler = self
            tool.execute { |params| handler.call(params) }
            tool
          end

          # @param params [Hash]
          # @return [Hash, Outcome]
          def call(params)
            command = params[:command]
            return { success: false, error: 'command is required and must be a non-empty string' } unless
              command.is_a?(String) && !command.empty?

            allowlist_error(command) || run(command, @escalation.policy_for(params), params[:timeout])
          rescue Escalation::UnknownSandbox => e
            { success: false, error: e.message, command: command, sandboxes: @escalation.names }
          end

          private

          def declare_parameters(tool)
            tool.parameter :command, type: :string, required: true,
                                     description: 'Shell command to run (e.g. "ruby main.rb", "ls -la src/")'
            tool.parameter :timeout, type: :number, required: false,
                                     description: "Seconds to wait (default and maximum: the sandbox's limit, " \
                                                  "#{@escalation.default.timeout_ms / 1000} s by default)"
          end

          def run(command, policy, timeout)
            result = @container.run(command, timeout, policy: policy, on_line: Sandbox.progress_lines)
            files = result.delete(:attachment_files) || []
            Attachments.result(result, @attachments ? Attachments.blocks(files) : [])
          end

          def allowlist_error(command)
            return nil unless @allowlist

            argv0 = command.split.first
            return nil if @allowlist.include?(argv0)

            { success: false, error: "Command '#{argv0}' is not in the allowlist", command: command,
              allowlist: @allowlist }
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
