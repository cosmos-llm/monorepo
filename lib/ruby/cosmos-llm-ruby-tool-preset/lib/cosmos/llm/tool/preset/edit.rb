# frozen_string_literal: true

require 'cosmos/llm/tool'
require_relative 'workspace'
require_relative 'diff'

module Cosmos
  module Llm
    module Tool
      # Pre-defined tools; see +cosmos/llm/tool/preset.rb+.
      module Preset
        # Exact-match edit preset tool
        #
        # Replaces +old_string+ with +new_string+ in a file. +old_string+ must
        # occur exactly once unless +replace_all+ is set; with no match, or
        # several, nothing changes and the error says why. An empty
        # +old_string+ creates a file that does not exist yet.
        #
        # +edits+ applies several replacements at once, each naming its own
        # +file_path+ or using the top-level one. They apply in order, and
        # the files are written only when every one of them succeeds: one
        # failing edit leaves every file unchanged, and the error names it.
        #
        # Every existing file touched must have been read in its current
        # version first ({FileTracker}). A file using CRLF line endings is
        # matched on LF and written back with CRLF.
        #
        # @example One edit
        #   tool = Cosmos::Llm::Tool::Preset.edit(filesystem)
        #   tool.call(file_path: 'src/a.rb', old_string: 'def foo', new_string: 'def bar')
        # @example Several files at once
        #   tool.call(edits: [
        #     { file_path: 'src/a.rb', old_string: 'foo', new_string: 'bar', replace_all: true },
        #     { file_path: 'test/a_test.rb', old_string: 'foo', new_string: 'bar', replace_all: true }
        #   ])
        #
        # @param filesystem [Workspace, VirtualFilesystem::Store, VirtualFilesystem::Filesystem]
        #   coerced with {Workspace.for}
        # @return [Cosmos::Llm::Tool::Definition]
        def self.edit(filesystem)
          workspace = Workspace.for(filesystem)
          Cosmos::Llm::Tool.define(:edit, register: false) do
            description Preset::Edit::DESCRIPTION
            effect :mutating
            Preset::Edit::PARAMETERS.each { |name, options| parameter(name, **options) }
            execute { |params| Preset::Edit.run(workspace, params) }
          end
        end

        # The edit tool's implementation: plan every change in memory, then
        # write them all at once.
        # @api private
        module Edit
          DESCRIPTION = 'Edit files by exact string replacement. old_string must match the file exactly, ' \
                        'including whitespace and indentation, and must be unique unless replace_all is set; ' \
                        'include surrounding lines to make it unique. Read a file before editing it. Use ' \
                        'edits for several changes, applied all or nothing.'

          EDIT_SCHEMA = {
            type: 'object',
            properties: {
              'file_path' => { type: 'string', description: 'The file, if not the top-level file_path' },
              'old_string' => { type: 'string' },
              'new_string' => { type: 'string' },
              'replace_all' => { type: 'boolean' }
            },
            required: %w[old_string new_string]
          }.freeze

          PARAMETERS = {
            file_path: { type: :string, required: false,
                         description: 'The file to edit (relative to the virtual filesystem root)' },
            old_string: { type: :string, required: false,
                          description: 'The exact text to replace, as the file has it (without the line-number ' \
                                       'prefixes read adds). Empty to create a new file.' },
            new_string: { type: :string, required: false,
                          description: 'The text to replace it with; must differ from old_string' },
            replace_all: { type: :boolean, required: false,
                           description: 'Replace every occurrence instead of requiring exactly one (default false)' },
            edits: { type: :array, required: false, items: EDIT_SCHEMA,
                     description: 'Several edits applied in order, all or nothing, instead of ' \
                                  'old_string/new_string. Each may name its own file_path.' }
          }.freeze

          KEYS = %i[file_path old_string new_string replace_all].freeze

          # A failed edit, with the message for the model.
          class Failure < StandardError; end

          module_function

          # @param workspace [Workspace]
          # @param params [Hash]
          # @return [Hash]
          def run(workspace, params)
            edits = requested_edits(params)
            workspace.store.synchronize do
              plans = plan(workspace, edits)
              workspace.write_all(plans.to_h { |plan| [plan[:path], plan[:after]] })
              result(plans)
            end
          rescue StandardError => e
            { success: false, error: e.message }
          end

          # The edits asked for, each a checked Hash with symbol keys.
          # @api private
          def requested_edits(params)
            list = params[:edits] || []
            return [check(fields(params, params, nil))] if list.empty?

            list.each_with_index.map { |raw, index| check(fields(raw, params, list.size > 1 ? index : nil)) }
          end

          # One edit's fields (from symbol or string keys), defaulting its
          # file to the top-level +file_path+.
          # @api private
          def fields(raw, params, index)
            edit = KEYS.to_h { |key| [key, raw.key?(key) ? raw[key] : raw[key.to_s]] }
            edit.merge(file_path: edit[:file_path] || params[:file_path], index: index)
          end

          # @api private
          def check(edit)
            path = edit[:file_path]
            fail_edit(edit.merge(file_path: nil), 'file_path is required') unless path.is_a?(String) && !path.empty?
            bad = %i[old_string new_string].find { |key| !edit[key].is_a?(String) }
            fail_edit(edit, "#{bad} must be a string") if bad
            fail_edit(edit, 'old_string and new_string are the same') if edit[:old_string] == edit[:new_string]
            edit
          end

          # One plan per file: its content before and after every edit to it.
          # @api private
          def plan(workspace, edits)
            edits.group_by { |edit| VirtualFilesystem::Store.normalize_path(edit[:file_path]) }.map do |path, group|
              file = workspace.find(path)
              stale = workspace.stale_message(group.first[:file_path], file)
              fail_edit(group.first.merge(file_path: nil), stale) if stale
              plan_file(path, file, group)
            end
          end

          # @api private
          def plan_file(path, file, edits)
            before = file&.content.to_s
            crlf = before.include?("\r\n")
            counts = { replacements: 0, added: 0, removed: 0 }
            text = edits.each_with_index.reduce(lf(before, crlf)) do |current, (edit, i)|
              Replace.apply(current, lf_edit(edit, crlf), file.nil? && i.zero?, counts)
            end
            { path: path, after: crlf ? text.gsub("\n", "\r\n") : text, created: file.nil?, **counts }
          end

          # @api private
          def lf(text, crlf)
            crlf ? text.gsub("\r\n", "\n") : text
          end

          # @api private
          def lf_edit(edit, crlf)
            edit.merge(old_string: lf(edit[:old_string], crlf), new_string: lf(edit[:new_string], crlf))
          end

          # @api private
          def fail_edit(edit, message)
            where = [edit[:index] && "edit #{edit[:index] + 1}", edit[:file_path]].compact.join(' in ')
            raise Failure, where.empty? ? message : "#{where}: #{message}"
          end

          # @api private
          def result(plans)
            files = plans.map do |plan|
              { file_path: plan[:path], created: plan[:created], replacements: plan[:replacements],
                lines_added: plan[:added], lines_removed: plan[:removed] }
            end
            summary = files.map { |f| "#{f[:file_path]} (+#{f[:lines_added]} -#{f[:lines_removed]})" }.join(', ')
            base = { success: true, message: "Edited #{summary}", files: files }
            files.size == 1 ? base.merge(files.first) : base
          end

          # Applies one edit to a file's text.
          # @api private
          module Replace
            MISSING_FILE = 'File not found. Create it with write, or with an empty old_string.'
            NOT_EMPTY = 'old_string is empty, which only creates a new file, and this file already has ' \
                        'content. Quote the text to replace.'

            module_function

            # @param text [String] the file's text so far (LF line endings)
            # @param edit [Hash] a checked edit (LF line endings)
            # @param missing [Boolean] whether the file does not exist yet
            # @param counts [Hash] replacement and line counts, updated in place
            # @return [String] the new text
            # @raise [Failure]
            def apply(text, edit, missing, counts)
              old = edit[:old_string]
              new = edit[:new_string]
              return create(text, edit, counts) if old.empty?

              Edit.fail_edit(edit, MISSING_FILE) if missing
              times = occurrences(text, edit)
              tally(counts, old, new, times)
              edit[:replace_all] ? text.gsub(old) { new } : text.sub(old) { new }
            end

            # @api private
            def create(text, edit, counts)
              Edit.fail_edit(edit, NOT_EMPTY) unless text.empty?
              tally(counts, '', edit[:new_string], 1)
              edit[:new_string]
            end

            # How many times the edit replaces +old_string+.
            # @api private
            def occurrences(text, edit)
              found = text.scan(edit[:old_string]).size
              Edit.fail_edit(edit, not_found_message(text, edit[:old_string])) if found.zero?
              return found if edit[:replace_all] || found == 1

              Edit.fail_edit(edit, "old_string occurs #{found} times. Add surrounding lines to make it unique, " \
                                   'or set replace_all.')
            end

            # @api private
            def not_found_message(text, old)
              hint = if old.match?(/^ *\d+\t/)
                       'It seems to include the line-number prefixes read adds; leave them out.'
                     elsif squeeze(text).include?(squeeze(old))
                       'It matches if whitespace is ignored: copy the indentation exactly as the file has it.'
                     else
                       'Read the file again and quote its current text exactly.'
                     end
              "old_string was not found in the file. #{hint}"
            end

            # @api private
            def squeeze(text)
              text.gsub(/\s+/, ' ').strip
            end

            # @api private
            def tally(counts, old, new, times)
              changes = Preset::Diff.lcs_diff(old.lines, new.lines)
              counts[:replacements] += times
              counts[:added] += times * changes.count { |change| change[:type] == :ins }
              counts[:removed] += times * changes.count { |change| change[:type] == :del }
            end
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
