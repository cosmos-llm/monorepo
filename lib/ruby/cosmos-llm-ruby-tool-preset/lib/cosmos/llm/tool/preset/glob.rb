# frozen_string_literal: true

require 'cosmos/llm/tool'

module Cosmos
  module Llm
    module Tool
      module Preset
        # Glob pattern matching tool
        #
        # Finds files whose paths match a glob (see {Preset.path_matcher} for
        # the syntax, which +list+ and +grep+'s +file_pattern+ share).
        #
        # @example Using the glob tool
        #   tool = Cosmos::Llm::Tool::Preset.glob(filesystem)
        #   result = tool.call(pattern: '**/*.rb')
        #
        # @param filesystem [Workspace, VirtualFilesystem::Store, VirtualFilesystem::Filesystem]
        #   what to search, coerced with {Workspace.for}
        # @return [Cosmos::Llm::Tool::Definition] A glob pattern matching tool
        def self.glob(filesystem)
          workspace = Workspace.for(filesystem)
          Cosmos::Llm::Tool.define(:glob, register: false) do
            description 'Find files matching glob patterns in the virtual filesystem'
            effect :read_only

            parameter :pattern,
                      type: :string,
                      required: true,
                      description: 'Glob pattern to match files (e.g., "*.rb", "src/**/*.js", "**/*test*")'

            execute { |params| workspace.deliver(:glob, Preset::Glob.run(workspace, params[:pattern])) }
          end
        end

        # The glob tool's implementation.
        # @api private
        module Glob
          # @param workspace [Workspace]
          # @param pattern [String]
          # @return [Hash]
          def self.run(workspace, pattern)
            matcher = Preset.path_matcher(pattern)
            paths = workspace.entries(pattern).map { |entry| entry[:path] }.select { |path| matcher.call(path) }
            { success: true, paths: paths, count: paths.length, pattern: pattern }
          rescue StandardError => e
            { success: false, error: e.message, pattern: pattern }
          end
        end

        # A predicate for paths matching a glob, shared by +glob+, +list+ and
        # +grep+'s +file_pattern+:
        #
        # - a pattern with a +/+ is matched against the whole root-relative
        #   path ({Preset.glob_regex}): +src/*.rb+ is +src+'s own files, and
        #   +src/**/*.rb+ is every +.rb+ file under +src+, +src/main.rb+
        #   included (+**/+ matches zero or more directories);
        # - a pattern without one is also matched against each file's base
        #   name, so +*.rb+ finds Ruby files at any depth (as ripgrep's
        #   +--glob+ and +.gitignore+ do).
        #
        # @param pattern [String]
        # @return [Proc] path => Boolean
        def self.path_matcher(pattern)
          regex = glob_regex(pattern.to_s)
          return ->(path) { regex.match?(path) } if pattern.to_s.include?('/')

          ->(path) { regex.match?(path) || regex.match?(File.basename(path)) }
        end

        # Splits a glob into tokens: +**/+, a trailing +/**+, +**+, +*+, +?+,
        # a +{a,b}+ alternation, a +[abc]+ class, a run of literal
        # characters, or any other single character (taken literally).
        # @api private
        GLOB_TOKEN = %r{\*\*/|/\*\*\z|\*\*|\*|\?|\{[^\}]*\}|\[[^\]/]+\]|[^*?\{\[/]+|.}m.freeze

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
        # - +[abc]+, +[a-z]+ match one listed character; +[!abc]+ or +[^abc]+
        #   one that is not listed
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
          return glob_class_source(token) if token.length > 1 && token.start_with?('[')
          return Regexp.escape(token) unless token.start_with?('{') && token.end_with?('}')

          alternatives = token[1...-1].split(',').map { |alt| glob_source(alt.strip) }
          "(?:#{alternatives.join('|')})"
        end

        # @api private
        def self.glob_class_source(token)
          inner = token[1...-1]
          negate = inner.start_with?('!', '^') && inner.length > 1
          inner = inner[1..] if negate
          "[#{'^/' if negate}#{inner.gsub(/[\\\[\]^]/) { |char| "\\#{char}" }}]"
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
