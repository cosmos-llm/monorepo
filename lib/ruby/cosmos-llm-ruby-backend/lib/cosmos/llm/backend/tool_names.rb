# frozen_string_literal: true

require 'json'

module Cosmos
  module Llm
    module Backend
      # Version of the tool-name file envelope.
      TOOL_NAME_MAP_V = 1

      # One canonical name and the backend names that map onto it, compared
      # case-insensitively (ASCII).
      ToolNameRule = Data.define(:canonical, :names) do
        # @return [ToolNameRule]
        def self.from_h(hash)
          hash = Wire.hash(hash, 'tool name rule')
          new(canonical: hash.fetch('canonical').to_s, names: Wire.strings(hash.fetch('names'), 'names'))
        end

        # @return [Hash]
        def to_h = { 'canonical' => canonical, 'names' => names }
      end

      # Mapping each backend's tool names onto ours, as data. Mirrors the
      # Rust +ToolNameMap+; the built-in map is the crate's
      # +data/tool_names.json+.
      #
      # Claude Code says +Bash+, Codex +command_execution+, Gemini CLI
      # +run_shell_command+; frontends and policies want one name. The map
      # sends them onto the coding-tools names (+bash+, +edit+, +write+,
      # +read+, +grep+, ...), so a new CLI needs a data entry, not code. The
      # raw name is kept on the event's +origin+.
      #
      # @example
      #   map = Cosmos::Llm::Backend::ToolNameMap.builtin
      #   map.canonical('Bash')              # => "bash"
      #   map.canonical('run_shell_command') # => "bash"
      #   map.canonical('mcp__crm__find')    # => "mcp__crm__find"
      ToolNameMap = Data.define(:v, :rules) do
        def initialize(rules:, v: TOOL_NAME_MAP_V)
          super(v: Integer(v), rules: rules.map { |r| r.is_a?(ToolNameRule) ? r : ToolNameRule.from_h(r) }.freeze)
        end

        # The built-in map: the canonical file in the Rust crate, else the
        # gem's copy ({DataFiles}).
        #
        # @return [ToolNameMap]
        def self.builtin
          @builtin ||= from_h(JSON.parse(File.read(DataFiles.path('tool_names.json'))))
        end

        # A map with no rules: every name is kept.
        #
        # @return [ToolNameMap]
        def self.empty = new(rules: [])

        # @return [ToolNameMap]
        def self.from_h(hash)
          hash = Wire.hash(hash, 'tool name map')
          new(v: hash.fetch('v'), rules: hash.fetch('rules'))
        end

        # Our name for +name+, or +name+ itself when no rule lists it. The
        # first rule naming the tool wins.
        #
        # @param name [String]
        # @return [String]
        def canonical(name)
          name = name.to_s
          rule = rules.find { |r| r.names.any? { |n| n.casecmp(name).zero? } }
          rule ? rule.canonical : name
        end

        # @return [Hash]
        def to_h = { 'v' => v, 'rules' => rules.map(&:to_h) }
      end
    end
  end
end
