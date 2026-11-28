# frozen_string_literal: true

require 'digest'
require 'json'

module Cosmos
  module Llm
    # What a policy can read about one tool call without knowing the tool.
    # Mirrors the Rust +ToolHints+ (+cosmos-llm-rust-tool/src/spec.rs+):
    # +paths+ is written only when there are some.
    #
    # @example
    #   Cosmos::Llm::ToolHints.new(read_only: true).to_h # => { "read_only" => true, "destructive" => false }
    ToolHints = Data.define(:read_only, :destructive, :paths) do
      def initialize(read_only: false, destructive: false, paths: [])
        super(read_only: read_only ? true : false, destructive: destructive ? true : false,
              paths: Array(paths).map(&:to_s).freeze)
      end

      # @param hash [Hash, ToolHints, nil]
      # @return [ToolHints]
      def self.coerce(hash)
        return hash if hash.is_a?(ToolHints)

        hash = (hash || {}).transform_keys(&:to_s)
        new(read_only: hash['read_only'], destructive: hash['destructive'], paths: hash['paths'] || [])
      end

      # @return [Hash] string keys
      def to_h
        hash = { 'read_only' => read_only, 'destructive' => destructive }
        hash['paths'] = paths unless paths.empty?
        hash
      end
    end

    # Which later calls a {Decision.allow_always} covers. Mirrors the Rust
    # +ApprovalScope+ (tagged by +type+):
    #
    # - +:tool+: every call to +name+;
    # - +:input+: calls to +name+ with exactly +input+;
    # - +:path+: calls to +name+ whose {ToolHints#paths} all lie under +prefix+.
    #
    # @example
    #   scope = Cosmos::Llm::ApprovalScope.tool('shell')
    #   scope.covers?('shell', { 'command' => 'ls' }) # => true
    ApprovalScope = Data.define(:type, :name, :input, :prefix) do
      def initialize(type:, name:, input: nil, prefix: nil)
        type = type.to_sym
        raise ArgumentError, "unknown approval scope #{type.inspect}" unless ApprovalScope::TYPES.include?(type)

        super(type: type, name: name.to_s, input: input.nil? ? nil : JSON.parse(JSON.generate(input)).freeze,
              prefix: prefix&.to_s)
      end

      # @return [ApprovalScope] every call to +name+
      def self.tool(name) = new(type: :tool, name: name)

      # @return [ApprovalScope] calls to +name+ with exactly +input+
      def self.input(name, input) = new(type: :input, name: name, input: input)

      # @return [ApprovalScope] calls to +name+ under +prefix+
      def self.path(name, prefix) = new(type: :path, name: name, prefix: prefix)

      # @param hash [Hash] string or symbol keys
      # @return [ApprovalScope]
      def self.from_h(hash)
        hash = hash.transform_keys(&:to_s)
        new(type: hash.fetch('type'), name: hash.fetch('name'), input: hash['input'], prefix: hash['prefix'])
      end

      # Whether a call to +tool+ with +input+ (and +hints+) is covered.
      #
      # @param tool [String, Symbol]
      # @param input [Hash]
      # @param hints [ToolHints, nil]
      # @return [Boolean]
      def covers?(tool, input, hints = nil)
        return false unless name == tool.to_s

        case type
        when :tool then true
        when :input then self.input == JSON.parse(JSON.generate(input || {}))
        when :path then under_prefix?(hints ? hints.paths : [])
        end
      end

      # @return [Hash] string keys
      def to_h
        hash = { 'type' => type.to_s, 'name' => name }
        hash['input'] = input unless input.nil?
        hash['prefix'] = prefix if prefix
        hash
      end

      private

      def under_prefix?(paths)
        root = prefix.delete_suffix('/')
        !paths.empty? && paths.all? { |path| path == root || path.start_with?("#{root}/") }
      end
    end

    # The kinds of {ApprovalScope}.
    ApprovalScope::TYPES = %i[tool input path].freeze

    # The answer to an {ApprovalRequest}. Mirrors the Rust +Decision+
    # (tagged by +type+):
    #
    # - +:allow+: run this call;
    # - +:allow_always+: run it, and every later call +scope+ covers;
    # - +:deny+: do not run it; +reason+ goes back to the model;
    # - +:abort+: do not run it nor any other open call of the turn, and end
    #   the turn. Every call still gets a result.
    #
    # @example
    #   Cosmos::Llm::Decision.deny('not now').to_h # => { "type" => "deny", "reason" => "not now" }
    Decision = Data.define(:type, :scope, :reason) do
      def initialize(type:, scope: nil, reason: nil)
        type = type.to_sym
        raise ArgumentError, "unknown decision #{type.inspect}" unless Decision::TYPES.include?(type)
        raise ArgumentError, 'allow_always needs a scope' if type == :allow_always && scope.nil?

        scope = ApprovalScope.from_h(scope) if scope.is_a?(Hash)
        super(type: type, scope: scope, reason: reason&.to_s)
      end

      # @return [Decision]
      def self.allow = new(type: :allow)

      # @param scope [ApprovalScope]
      # @return [Decision]
      def self.allow_always(scope) = new(type: :allow_always, scope: scope)

      # @param reason [String, nil] why, in words the model can act on
      # @return [Decision]
      def self.deny(reason = nil) = new(type: :deny, reason: reason)

      # @return [Decision]
      def self.abort = new(type: :abort)

      # @param hash [Hash] string or symbol keys
      # @return [Decision]
      def self.from_h(hash)
        hash = hash.transform_keys(&:to_s)
        new(type: hash.fetch('type'), scope: hash['scope'], reason: hash['reason'])
      end

      # Whether the call may run.
      #
      # @return [Boolean]
      def allowed? = %i[allow allow_always].include?(type)

      # @return [Hash] string keys
      def to_h
        hash = { 'type' => type.to_s }
        hash['scope'] = scope.to_h if scope
        hash['reason'] = reason if reason
        hash
      end
    end

    # The kinds of {Decision}.
    Decision::TYPES = %i[allow allow_always deny abort].freeze

    # What a person (or a policy) is asked about one tool call before it
    # runs. Mirrors the Rust +ApprovalRequest+ (+call_id+, +tool+, +input+,
    # +preview+, +hints+, +origin+). +preview+ is the tool's own summary for
    # the prompt (a command, a diff), when it gives one.
    #
    # +origin+ says who would run the call, in the Rust +ToolOrigin+ serde
    # shape: nil (or +{"type" => "native"}+) for our own loop, which is left
    # off the wire as in Rust, or +{"type" => "backend", "id", "tool"}+ for a
    # foreign agent (+cosmos-llm-backend+'s ACP client) asking before it
    # runs one of its own tools.
    #
    # @example
    #   req = Cosmos::Llm::ApprovalRequest.new(call_id: 'c1', tool: 'shell', input: { 'command' => 'rm -rf build' })
    #   req.to_h['hints'] # => { "read_only" => false, "destructive" => false }
    ApprovalRequest = Data.define(:call_id, :tool, :input, :preview, :hints, :origin) do
      def initialize(call_id:, tool:, input: {}, preview: nil, hints: ToolHints.new, origin: nil) # rubocop:disable Metrics/ParameterLists
        origin = origin.nil? ? nil : JSON.parse(JSON.generate(origin)).freeze
        origin = nil if origin.is_a?(Hash) && origin['type'] == 'native'
        super(call_id: call_id.to_s, tool: tool.to_s, input: JSON.parse(JSON.generate(input || {})).freeze,
              preview: preview.nil? ? nil : JSON.parse(JSON.generate(preview)), hints: ToolHints.coerce(hints),
              origin: origin)
      end

      # @param hash [Hash] string or symbol keys
      # @return [ApprovalRequest]
      def self.from_h(hash)
        hash = hash.transform_keys(&:to_s)
        new(call_id: hash.fetch('call_id'), tool: hash.fetch('tool'), input: hash['input'] || {},
            preview: hash['preview'], hints: hash['hints'], origin: hash['origin'])
      end

      # @return [Hash] string keys
      def to_h
        hash = { 'call_id' => call_id, 'tool' => tool, 'input' => input }
        hash['preview'] = preview unless preview.nil?
        hash['hints'] = hints.to_h
        hash['origin'] = origin if origin
        hash
      end

      # The scope +remember: true+ grants: every call to this tool.
      #
      # @return [ApprovalScope]
      def tool_scope = ApprovalScope.tool(tool)

      # SHA-256 of {#to_h} as JSON: the call id, the tool, the input, the
      # preview, the hints and, for a foreign agent's call, the origin. A
      # single-use approval is bound to it (see +ChatInput+), so a call whose
      # input or preview changed after it was approved is a different
      # request. Keys keep the order they are
      # stored in (JSON round trips keep it), so a reordered input counts as
      # changed too, which errs on the side of asking again.
      #
      # @return [String] +"sha256:<hex>"+
      def digest = "sha256:#{Digest::SHA256.hexdigest(JSON.generate(to_h))}"
    end
  end
end
