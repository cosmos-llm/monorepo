# frozen_string_literal: true

require 'cosmos/llm/tool'
require_relative 'workspace'

module Cosmos
  module Llm
    module Tool
      module Preset
        # Write file contents preset tool
        #
        # Creates or replaces a file in the workspace's store. Replacing a
        # file needs a prior +read+ of its current content (see
        # {FileTracker}): an unread or changed file is refused with a message
        # telling the model to read it. A new file needs no read.
        #
        # With +dry_run: true+ the tool changes nothing and needs no read: it
        # returns what it would write (+content+, +created+, +updated+,
        # +previous_size+) for the caller to apply, as it did before it wrote
        # to the store.
        #
        # @example Writing a new Ruby file
        #   tool = Cosmos::Llm::Tool::Preset.write(filesystem)
        #   result = tool.call(file_path: 'src/new.rb', content: 'puts "hello"')
        #   # result[:success] => true, result[:created] => true, result[:size] => 13
        #
        # @example Describe only
        #   tool = Cosmos::Llm::Tool::Preset.write(filesystem, dry_run: true)
        #   tool.call(file_path: 'existing.txt', content: 'new content')
        #   # => { success: true, updated: true, previous_size: 11, content: 'new content', dry_run: true, ... }
        #
        # @param filesystem [Workspace, VirtualFilesystem::Store, VirtualFilesystem::Filesystem]
        #   coerced with {Workspace.for}
        # @param dry_run [Boolean] describe the write instead of making it
        # @return [Cosmos::Llm::Tool::Definition] A write file tool definition
        def self.write(filesystem, dry_run: false)
          workspace = Workspace.for(filesystem)
          Cosmos::Llm::Tool.define(:write, register: false) do
            description 'Write content to a file in the virtual filesystem, creating or updating as needed. ' \
                        'An existing file must be read first. Prefer edit for changing part of a file.'
            effect dry_run ? :read_only : :mutating

            parameter :file_path, type: :string, required: true,
                                  description: 'The path to the file to write (relative to virtual filesystem ' \
                                               'root). Must be a non-empty string.'
            parameter :content, type: :string, required: true,
                                description: 'The content to write to the file. Must be a string (supports both ' \
                                             'text and binary content).'

            execute { |params| Preset::Write.run(workspace, params, dry_run: dry_run) }
          end
        end

        # The write tool's implementation.
        # @api private
        module Write
          module_function

          # @param workspace [Workspace]
          # @param params [Hash] +file_path+, +content+
          # @param dry_run [Boolean]
          # @return [Hash]
          def run(workspace, params, dry_run: false)
            file_path = params[:file_path]
            content = params[:content]
            error = invalid(file_path, content)
            return { success: false, error: error } if error

            dry_run ? describe(workspace, file_path, content) : write(workspace, file_path, content)
          rescue StandardError => e
            { success: false, error: e.message, file_path: file_path }
          end

          # Report bad arguments as a failed result, like the other presets,
          # rather than raising out of the tool call.
          # @api private
          def invalid(file_path, content)
            unless file_path.is_a?(String) && !file_path.empty?
              return 'file_path parameter is required and must be a non-empty string'
            end

            'content parameter must be a string' unless content.is_a?(String)
          end

          # @api private
          def describe(workspace, file_path, content)
            existing = workspace.find(file_path)
            summary(file_path, content, existing).merge(content: content, dry_run: true)
          end

          # @api private
          def write(workspace, file_path, content)
            workspace.store.synchronize do
              existing = workspace.find(file_path)
              stale = workspace.stale_message(file_path, existing)
              next { success: false, error: stale, file_path: file_path } if stale

              workspace.write_all(file_path => content)
              summary(file_path, content, existing)
            end
          end

          # @api private
          def summary(file_path, content, existing)
            { success: true, file_path: file_path, size: content.bytesize, created: existing.nil?,
              updated: !existing.nil?, previous_size: existing&.content&.bytesize }
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
