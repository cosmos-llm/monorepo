# frozen_string_literal: true

require 'cosmos/llm/tool'
require_relative 'workspace'

module Cosmos
  module Llm
    module Tool
      module Preset
        # Read file contents preset tool
        #
        # Returns a page of a file as line-numbered text: +limit+ lines from
        # the 0-based line +offset+, and no more than the workspace's
        # +page_chars+ characters. When more lines remain the result has
        # +truncated: true+ and the +next_offset+ to ask for. Reading a file
        # records its digest, which +write+ and +edit+ check before they
        # change it. Spilled results (+results/...+) are paged without the
        # character limit.
        #
        # @example Using the read tool
        #   tool = Cosmos::Llm::Tool::Preset.read(filesystem)
        #   result = tool.call(file_path: 'src/main.rb', offset: 100, limit: 50)
        #
        # @param filesystem [Workspace, VirtualFilesystem::Store, VirtualFilesystem::Filesystem]
        #   what to read, coerced with {Workspace.for}
        # @return [Cosmos::Llm::Tool::Definition] A read file tool
        def self.read(filesystem)
          workspace = Workspace.for(filesystem)
          Cosmos::Llm::Tool.define(:read, register: false) do
            description 'Read file contents from the virtual filesystem with options for specific lines and ' \
                        'portions. Output lines are prefixed with their line number and a tab; the prefix is ' \
                        'not part of the file. Read a file before writing or editing it.'
            effect :read_only

            parameter :file_path, type: :string, required: true,
                                  description: 'The path to the file to read (relative to virtual filesystem root)'
            parameter :offset, type: :number, required: false,
                               description: 'The line number to start reading from (0-based)'
            parameter :limit, type: :number, required: false,
                              description: 'The number of lines to read (default: 2000)'

            execute { |params| Preset::Read.run(workspace, params) }
          end
        end

        # The read tool's implementation.
        # @api private
        module Read
          DEFAULT_LIMIT = 2000

          module_function

          # @param workspace [Workspace]
          # @param params [Hash] +file_path+, +offset+, +limit+
          # @return [Hash]
          def run(workspace, params)
            file_path = params[:file_path]
            file = workspace.find(file_path)
            return { success: false, error: 'File not found in virtual filesystem', file_path: file_path } unless file

            content = file.content
            return { success: false, error: 'File content is nil', file_path: file_path } if content.nil?

            page = page(content, params, workspace.spill_path?(file_path) ? nil : workspace.page_chars)
            workspace.record_read(file_path, content)
            { success: true, file_path: file_path, **page, size: content.bytesize, attributes: file.attributes }
          rescue StandardError => e
            { success: false, error: e.message, file_path: file_path }
          end

          # Binary content (holding a NUL byte) is returned raw, counted as one line.
          # @api private
          def page(content, params, max_chars)
            return binary_page(content) if content.include?("\x00")

            lines = content.lines
            start = [params[:offset].to_i, 0].max
            selected = fit(numbered(lines, start, (params[:limit] || DEFAULT_LIMIT).to_i), max_chars)
            text_page(selected, start, lines.size)
          end

          # @api private
          def text_page(selected, start, total)
            stop = start + selected.size
            result = { content: selected.join, total_lines: total, read_lines: selected.size,
                       start_line: start + 1, end_line: stop }
            stop < total && !selected.empty? ? result.merge(truncated: true, next_offset: stop) : result
          end

          # @api private
          def binary_page(content)
            { content: content, total_lines: 1, read_lines: 1, start_line: 1, end_line: 1 }
          end

          # The +limit+ lines from +start+, each prefixed with its 1-based
          # number (padded to the widest number in the file) and a tab.
          # @api private
          def numbered(lines, start, limit)
            width = [lines.size.to_s.length, 1].max
            (lines[start, [limit, 0].max] || []).each_with_index.map do |line, index|
              "#{(start + index + 1).to_s.rjust(width)}\t#{line}"
            end
          end

          # As many lines as fit in +max_chars+, and always the first (cut to
          # +max_chars+ when it alone is longer).
          # @api private
          def fit(lines, max_chars)
            return lines if max_chars.nil?

            total = 0
            kept = lines.take_while { |line| (total += line.length) <= max_chars }
            kept.empty? && !lines.empty? ? ["#{lines.first[0, max_chars]}\n"] : kept
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
