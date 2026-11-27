# frozen_string_literal: true

module Cosmos
  module Llm
    # Fail-closed policy for tool payloads. See {Cosmos::Llm::Observe}.
    module Observe
      # What a {PayloadPolicy} may do with one tool's payloads.
      #
      # - +:pass+: keep the payload unchanged.
      # - +:mask+: lexical redaction plus home-path masking ({Redactor#mask}).
      # - +:drop+: replace the payload with +[REDACTED:tool_<direction>:<family>]+.
      PAYLOAD_ACTIONS = %i[pass mask drop].freeze

      # Which side of a tool call a payload is: the arguments the model sent,
      # or what the tool returned.
      DIRECTIONS = %i[input output].freeze

      # The bounded set of labels {Observe.tool_family} returns.
      TOOL_FAMILIES = %w[shell file_read file_write search web think mcp unknown_tool].freeze

      # Tool names (lowercased) by family.
      #
      # @api private
      FAMILY_NAMES = {
        'shell' => %w[bash shell sh execute exec terminal run_command job_output job_kill],
        'file_read' => %w[read read_file view cat ls list list_dir],
        'file_write' => %w[write write_file create_file edit edit_file multi_edit multiedit str_replace_edit
                           apply_patch notebook_edit notebookedit],
        'search' => %w[grep glob search find],
        'web' => %w[webfetch web_fetch fetch web_search websearch],
        'think' => %w[think thinking]
      }.flat_map { |family, names| names.map { |n| [n, family] } }.to_h.freeze

      # Prefixes that mark an MCP tool.
      #
      # @api private
      MCP_PREFIXES = %w[mcp__ mcp. mcp: mcp/].freeze

      # The built-in shell and file tools {PayloadPolicy.builtin} masks.
      BUILTIN_MASKED_TOOLS = %w[bash job_output job_kill read write edit multi_edit list glob grep].freeze

      # Maps a tool name onto a label from {TOOL_FAMILIES}.
      #
      # Matching ignores ASCII case and surrounding white space. Names
      # starting with +mcp__+ (or +mcp.+, +mcp:+, +mcp/+) are +mcp+; anything
      # unrecognised is +unknown_tool+. The raw name is never part of the
      # result.
      #
      # @param name [String, Symbol]
      # @return [String]
      # @example
      #   Cosmos::Llm::Observe.tool_family('Bash')                  # => "shell"
      #   Cosmos::Llm::Observe.tool_family('mcp__acme__fetch')      # => "mcp"
      #   Cosmos::Llm::Observe.tool_family('/home/alice/bin/thing') # => "unknown_tool"
      def self.tool_family(name)
        n = trim(name).downcase(:ascii)
        return 'mcp' if n.start_with?(*MCP_PREFIXES)

        FAMILY_NAMES.fetch(n, 'unknown_tool')
      end

      # The placeholder for a dropped payload.
      #
      # @param tool [String, Symbol]
      # @param direction [Symbol, String] +:input+ or +:output+
      # @return [String] +[REDACTED:tool_<direction>:<family>]+
      # @example
      #   Cosmos::Llm::Observe.tool_placeholder('mcp__x__y', :input) # => "[REDACTED:tool_input:mcp]"
      def self.tool_placeholder(tool, direction)
        direction = enum(direction, DIRECTIONS, 'direction')
        "#{PLACEHOLDER_PREFIX}tool_#{direction}:#{tool_family(tool)}]"
      end

      # Masks every string inside +value+: hash values and array items are
      # walked, hash keys are kept, and other scalars are returned as they are.
      #
      # @param redactor [Redactor]
      # @param value [Object] a JSON-like value
      # @param counts [Hash{String => Integer}] updated in place
      # @return [Object] the masked copy
      def self.mask_value(redactor, value, counts)
        case value
        when String
          text, c = redactor.mask(value)
          merge_counts(counts, c)
          text
        when Array then value.map { |v| mask_value(redactor, v, counts) }
        when Hash then value.transform_values { |v| mask_value(redactor, v, counts) }
        else value
        end
      end

      # Per-tool payload actions: plain data, the same shape as the Rust
      # +PayloadPolicy+.
      #
      # Tools not listed in +tools+ get +default+, which is +:drop+ unless
      # changed. {PayloadPolicy.new} with no arguments lists nothing, so every
      # payload is dropped; {PayloadPolicy.builtin} masks the built-in shell
      # and file tools.
      #
      # Serde shape:
      #
      #   {"default": "drop", "tools": {"bash": "mask", "my_tool": "pass"}}
      #
      # @example
      #   policy = Cosmos::Llm::Observe::PayloadPolicy.builtin
      #   r = Cosmos::Llm::Observe::Redactor.builtin
      #   policy.redact_text(r, 'bash', :input, 'cat /home/alice/.env').first
      #   # => "cat [REDACTED:local_path]"
      #   policy.redact_text(r, 'mcp__crm__lookup', :input, '{"id": 42}').first
      #   # => "[REDACTED:tool_input:mcp]"
      PayloadPolicy = Data.define(:default, :tools) do
        def initialize(default: :drop, tools: {})
          tools = (tools || {}).to_h do |name, action|
            [name.to_s.freeze, Observe.enum(action, PAYLOAD_ACTIONS, 'payload action')]
          end
          super(default: Observe.enum(default || :drop, PAYLOAD_ACTIONS, 'payload action'),
                tools: tools.sort.to_h.freeze)
        end

        # Masks {BUILTIN_MASKED_TOOLS} and drops everything else.
        #
        # @return [PayloadPolicy]
        def self.builtin
          new(tools: BUILTIN_MASKED_TOOLS.to_h { |t| [t, :mask] })
        end

        # @param hash [Hash] string or symbol keys
        # @return [PayloadPolicy]
        def self.from_h(hash)
          new(default: Observe.fetch(hash, :default), tools: Observe.fetch(hash, :tools) || {})
        end

        # @param json [String]
        # @return [PayloadPolicy]
        def self.from_json(json)
          from_h(JSON.parse(json))
        end

        # @return [Hash] the serde shape; an empty +tools+ is omitted
        def to_h
          h = { 'default' => default.to_s }
          h['tools'] = tools.transform_values(&:to_s) unless tools.empty?
          h
        end

        # @return [String]
        def to_json(*args)
          to_h.to_json(*args)
        end

        # @param tool [String, Symbol]
        # @param action [Symbol, String]
        # @return [PayloadPolicy] a copy with +tool+ set to +action+
        def with_tool(tool, action)
          with(tools: tools.merge(tool.to_s => action))
        end

        # @param action [Symbol, String]
        # @return [PayloadPolicy] a copy whose unlisted tools get +action+
        def with_default(action)
          with(default: action)
        end

        # @param tool [String, Symbol]
        # @return [Boolean] whether +tool+ is listed explicitly
        def lists?(tool)
          !lookup(tool).nil?
        end

        # @param tool [String, Symbol]
        # @return [Symbol] the action for +tool+
        def action(tool)
          lookup(tool) || default
        end

        # A tool name that is safe to export: the name itself when the policy
        # lists it, else its {Observe.tool_family}.
        #
        # @param tool [String, Symbol]
        # @return [String]
        def safe_tool_name(tool)
          lists?(tool) ? Observe.trim(tool) : Observe.tool_family(tool)
        end

        # Applies the policy to a text payload.
        #
        # @param redactor [Redactor]
        # @param tool [String, Symbol]
        # @param direction [Symbol] +:input+ or +:output+
        # @param text [String]
        # @return [Array(String, Hash{String => Integer})]
        def redact_text(redactor, tool, direction, text)
          case action(tool)
          when :pass then [text.to_s.dup, {}]
          when :mask then redactor.mask(text)
          else dropped(tool, direction)
          end
        end

        # Applies the policy to a JSON-like payload.
        #
        # +mask+ redacts every string in the value (hash keys are kept);
        # +drop+ replaces the whole value with the placeholder string.
        #
        # @param redactor [Redactor]
        # @param tool [String, Symbol]
        # @param direction [Symbol] +:input+ or +:output+
        # @param value [Object]
        # @return [Array(Object, Hash{String => Integer})]
        def redact_value(redactor, tool, direction, value)
          case action(tool)
          when :pass then [value, {}]
          when :mask
            counts = {}
            masked = Observe.mask_value(redactor, value, counts)
            [masked, Observe.sorted_counts(counts)]
          else dropped(tool, direction)
          end
        end

        private

        def lookup(tool)
          tool = Observe.trim(tool)
          tools.fetch(tool) do
            folded = tool.downcase(:ascii)
            tools.find { |name, _| Observe.trim(name).downcase(:ascii) == folded }&.last
          end
        end

        def dropped(tool, direction)
          direction = Observe.enum(direction, DIRECTIONS, 'direction')
          [Observe.tool_placeholder(tool, direction), { "tool_#{direction}" => 1 }]
        end
      end
    end
  end
end
