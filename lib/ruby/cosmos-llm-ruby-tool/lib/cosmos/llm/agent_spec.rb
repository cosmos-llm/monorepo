# frozen_string_literal: true

require 'json'
require 'cosmos/llm'

module Cosmos
  module Llm
    # An agent definition as data: the IR a JSON or markdown agent file
    # lowers into, and what {Agent.from_spec} builds an {Agent} class from.
    #
    # Mirrors the Rust +AgentSpec+ (+cosmos-llm-agent-core/src/subagent.rs+)
    # and round-trips its +tests/golden/agent_spec.json+. It holds names,
    # never handles: +tools+ are tool names, resolved against the tools
    # {Agent.from_spec} is given when the class is built.
    #
    # Rust fields, always written (nil as +null+, as serde writes them):
    #
    # - +name+, +description+;
    # - +tools+: tool names; nil means every tool on offer;
    # - +model+, +max_steps+ (read also as +max_turns+);
    # - +prompt+: the instructions (read also as +instructions+);
    # - +mode+: +read_only+, +ask+, +auto_edit+ or +full_auto+, the
    #   approval mode the agent runs under ({Tool::ApprovalPolicy}).
    #
    # +layer+ is written only when set. Ruby-only fields, written only when
    # set (the Rust reader ignores them): +provider+, +inputs+ (input names),
    # +temperature+, +max_tokens+, +thinking+ (a {Reasoning}), +schema+ (a
    # {ResponseSchema}), +caching+ (a {CachePolicy}) and +params+.
    #
    # Keys may use +-+ for +_+ (+max-steps+), as in the Rust loaders.
    # Unknown keys are ignored.
    #
    # @example
    #   spec = Cosmos::Llm::AgentSpec.from_h('name' => 'explore', 'tools' => %w[read grep], 'mode' => 'read_only',
    #                                        'prompt' => 'Search, do not edit.')
    #   Cosmos::Llm::AgentSpec.from_h(spec.to_h) == spec # => true
    AgentSpec = Data.define(:name, :description, :tools, :model, :max_steps, :prompt, :mode, :layer,
                            :provider, :inputs, :temperature, :max_tokens, :thinking, :schema, :caching,
                            :params) do
      def initialize(name: '', description: '', tools: nil, model: nil, max_steps: nil, prompt: '', mode: nil,
                     layer: nil, provider: nil, inputs: nil, temperature: nil, max_tokens: nil, thinking: nil,
                     schema: nil, caching: nil, params: nil)
        super(name: name.to_s, description: description.to_s, tools: AgentSpec.names(tools),
              model: model&.to_s, max_steps: max_steps&.then { |n| Integer(n) }, prompt: prompt.to_s,
              mode: AgentSpec.mode(mode), layer: layer&.to_s, provider: provider&.to_sym,
              inputs: AgentSpec.names(inputs)&.map(&:to_sym)&.freeze, temperature: temperature&.then { |t| Float(t) },
              max_tokens: max_tokens&.then { |n| Integer(n) }, thinking: Reasoning.coerce(thinking),
              schema: ResponseSchema.coerce(schema), caching: CachePolicy.coerce(caching),
              params: params && JSON.parse(JSON.generate(params)).freeze)
      end

      # @param hash [Hash] string or symbol keys
      # @return [AgentSpec]
      def self.from_h(hash)
        hash = hash.to_h { |k, v| [k.to_s.tr('-', '_'), v] }
        hash['max_steps'] = hash.delete('max_turns') if hash.key?('max_turns') && !hash.key?('max_steps')
        hash['prompt'] = hash.delete('instructions') if hash.key?('instructions') && !hash.key?('prompt')
        known = members.map(&:to_s)
        new(**hash.slice(*known).compact.transform_keys(&:to_sym))
      end

      # The specs a file defines. +.json+ holds one map, a list of maps or
      # +{"agents": [...]}+; +.md+ holds front matter (+name+,
      # +description+, +tools+, +model+, +max-steps+, ...) with the body as
      # the prompt, as Claude Code writes agent files. A single unnamed
      # agent is named after the file.
      #
      # TrongoScript has no Ruby binding yet, so a +.trongo+ file raises.
      #
      # @param path [String]
      # @return [Array<AgentSpec>]
      # @raise [ArgumentError] for a file that does not hold agents
      def self.load(path)
        path = path.to_s
        text = File.read(path, encoding: Encoding::UTF_8)
        fallback = File.basename(path, '.*')
        case File.extname(path)
        when '.json' then from_value(JSON.parse(text), fallback_name: fallback)
        when '.md', '.markdown' then [from_markdown(text, fallback_name: fallback)]
        when '.trongo'
          raise ArgumentError, "#{path}: TrongoScript has no Ruby binding yet; write the agent as JSON or markdown"
        else raise ArgumentError, "#{path}: an agent file is .json or .md"
        end
      end

      # Lowers a parsed JSON value: one map, a list, or +{"agents": [...]}+.
      #
      # @param value [Hash, Array]
      # @param fallback_name [String] names a single unnamed agent
      # @return [Array<AgentSpec>]
      # @raise [ArgumentError]
      def self.from_value(value, fallback_name: '')
        items = case value
                when Array then value
                when Hash then agents_of(value)
                else raise ArgumentError, 'an agent file must hold a map or a list of maps'
                end
        items.map do |item|
          raise ArgumentError, 'an agent must be a map' unless item.is_a?(Hash)

          spec = from_h(item)
          next spec unless spec.name.empty?
          raise ArgumentError, 'every agent in a list needs a name' unless items.size == 1

          spec.with(name: fallback_name)
        end
      end

      # Lowers a markdown agent file: front matter, then the prompt.
      #
      # @param text [String]
      # @param fallback_name [String] used when the front matter has no name
      # @return [AgentSpec]
      def self.from_markdown(text, fallback_name: '')
        fields, body = AgentSpec::Frontmatter.parse(text)
        spec = from_h(fields.merge('prompt' => body))
        spec.name.empty? ? spec.with(name: fallback_name) : spec
      end

      # @api private
      def self.agents_of(hash)
        key = hash.key?('agents') ? 'agents' : (:agents if hash.key?(:agents))
        return [hash] unless key
        raise ArgumentError, 'agents must be a list' unless hash[key].is_a?(Array)

        hash[key]
      end

      # A list of names: an Array, or a String split on commas and spaces
      # (the Rust +listify+).
      #
      # @api private
      def self.names(value)
        return nil if value.nil?

        list = value.is_a?(String) ? value.split(/[,\s]+/) : Array(value)
        list.map(&:to_s).reject(&:empty?).freeze
      end

      # @api private
      def self.mode(value)
        return nil if value.nil?

        mode = value.to_s.tr('-', '_')
        mode = 'read_only' if mode == 'readonly'
        raise ArgumentError, "unknown approval mode #{value.inspect}" unless AgentSpec::MODES.include?(mode.to_sym)

        mode.to_sym
      end

      # @return [Hash] string keys: the Rust fields always, the rest when set
      def to_h
        hash = { 'name' => name, 'description' => description, 'tools' => tools&.dup, 'model' => model,
                 'max_steps' => max_steps, 'prompt' => prompt, 'mode' => mode&.to_s }
        hash['layer'] = layer if layer
        extras = { 'provider' => provider&.to_s, 'inputs' => inputs&.map(&:to_s), 'temperature' => temperature,
                   'max_tokens' => max_tokens, 'thinking' => thinking&.to_h, 'schema' => schema&.to_h,
                   'caching' => caching&.to_h, 'params' => params }
        hash.merge(extras.compact)
      end

      # @return [String] {#to_h} as JSON
      def to_json(*args) = to_h.to_json(*args)
    end

    # The approval modes an {AgentSpec} names (the Rust +ApprovalMode+).
    AgentSpec::MODES = %i[read_only ask auto_edit full_auto].freeze

    # A port of the Rust front-matter reader (+cosmos-llm-agent-core/src/defs.rs+),
    # not YAML: +key: value+ lines, +[a, b]+ and +- item+ lists, booleans and
    # integers, +-+ in keys read as +_+. Without front matter the map is empty
    # and the body is the whole text.
    #
    # @api private
    module AgentSpec::Frontmatter # rubocop:disable Style/ClassAndModuleChildren
      FENCE = '---'
      BOM = [0xFEFF].pack('U')

      # @param text [String]
      # @return [Array(Hash, String)] the fields and the body
      def self.parse(text)
        text = text.delete_prefix(BOM)
        lines = text.lines(chomp: true)
        return [{}, text] unless lines.first&.rstrip == FENCE

        close = lines.drop(1).index { |line| line.rstrip == FENCE }
        return [{}, text] unless close

        body = lines.drop(close + 2).join("\n")
        body += "\n" if text.end_with?("\n")
        [fields(lines[1..close]), body.sub(/\A\n+/, '')]
      end

      def self.fields(lines)
        map = {}
        i = 0
        while i < lines.size
          line = lines[i]
          i += 1
          next if line.strip.empty? || line.strip.start_with?('#') || !line.include?(':')

          key, value = line.split(':', 2)
          key = key.strip.tr('-', '_')
          value = value.strip
          if value.empty?
            items = []
            while i < lines.size && (item = lines[i].strip.delete_prefix('- ')) != lines[i].strip
              items << scalar(item)
              i += 1
            end
            map[key] = items.empty? ? '' : items
          elsif value.start_with?('[') && value.end_with?(']')
            map[key] = value[1..-2].split(',').map(&:strip).reject(&:empty?).map { |v| scalar(v) }
          else
            map[key] = scalar(value)
          end
        end
        map
      end

      def self.scalar(text)
        text = text.strip
        return text[1..-2] if text.size >= 2 && %w[" '].any? { |q| text.start_with?(q) && text.end_with?(q) }
        return true if text == 'true'
        return false if text == 'false'

        Integer(text, 10)
      rescue ArgumentError
        text
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
