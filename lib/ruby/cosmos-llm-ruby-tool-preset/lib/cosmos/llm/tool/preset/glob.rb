# frozen_string_literal: true

require 'cosmos/llm/tool'

module Cosmos
  module Llm
    module Tool
      module Preset
        # Glob pattern matching tool (virtual filesystem)
        #
        # Provides functionality to find files matching glob patterns in the virtual
        # filesystem, similar to Unix glob or find commands.
        #
        # @example Using the glob tool
        #   tool = Cosmos::Llm::Tool::Preset.glob(filesystem)
        #   result = tool.call(pattern: '**/*.rb')
        #
        # @param filesystem [Cosmos::Llm::VirtualFilesystem::Filesystem] The virtual filesystem to search
        # @return [Cosmos::Llm::Tool::Definition] A glob pattern matching tool
        def self.glob(filesystem)
          Cosmos::Llm::Tool.define(:glob, register: false) do
            description 'Find files matching glob patterns in the virtual filesystem'

            parameter :pattern,
                      type: :string,
                      required: true,
                      description: 'Glob pattern to match files (e.g., "*.rb", "src/**/*.js", "**/*test*")'

            execute do |params|
              pattern = params[:pattern]

              begin
                # Get all files from the filesystem
                all_files = filesystem.all_files

                regex = Cosmos::Llm::Tool::Preset.glob_regex(pattern)

                # Filter files matching the pattern
                matched_files = all_files.select { |file_info| regex.match?(file_info[:path]) }

                # Extract just the paths
                paths = matched_files.map { |file_info| file_info[:path] }

                {
                  success: true,
                  paths: paths,
                  count: paths.length,
                  pattern: pattern
                }
              rescue StandardError => e
                {
                  success: false,
                  error: e.message,
                  pattern: pattern
                }
              end
            end
          end
        end

        # Splits a glob into tokens: +**/+, a trailing +/**+, +**+, +*+, +?+,
        # a +{a,b}+ alternation, a run of literal characters, or any other
        # single character (taken literally).
        # @api private
        GLOB_TOKEN = %r{\*\*/|/\*\*\z|\*\*|\*|\?|\{[^\}]*\}|[^*?\{/]+|.}m.freeze

        # Regex source for each wildcard token
        # @api private
        GLOB_WILDCARDS = {
          '**/' => '(?:.*/)?',
          '/**' => '(?:/.*)?',
          '**' => '.*',
          '*' => '[^/]*',
          '?' => '[^/]'
        }.freeze

        # Convert a glob pattern to an anchored regex (helper method)
        #
        # - +**/+ matches zero or more directories
        # - a trailing +/**+ matches the directory itself and everything under it
        # - +**+ elsewhere matches anything, including +/+
        # - +*+ matches anything except +/+
        # - +?+ matches exactly one character except +/+
        # - +{a,b}+ matches either alternative (each may itself contain wildcards)
        #
        # Each token is translated once, so the regex emitted for one wildcard
        # is never rewritten by the rule for another.
        # @api private
        def self.glob_regex(pattern)
          Regexp.new("\\A#{glob_source(pattern)}\\z")
        end

        # @api private
        def self.glob_source(pattern)
          pattern.scan(GLOB_TOKEN).map { |token| glob_token_source(token) }.join
        end

        # @api private
        def self.glob_token_source(token)
          return GLOB_WILDCARDS[token] if GLOB_WILDCARDS.key?(token)
          return Regexp.escape(token) unless token.start_with?('{') && token.end_with?('}')

          alternatives = token[1...-1].split(',').map { |alt| glob_source(alt.strip) }
          "(?:#{alternatives.join('|')})"
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
