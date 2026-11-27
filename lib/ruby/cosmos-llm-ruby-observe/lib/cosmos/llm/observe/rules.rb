# frozen_string_literal: true

require 'json'

module Cosmos
  module Llm
    # The rule-set IR: redaction rules as plain data. See {Cosmos::Llm::Observe}.
    module Observe
      # Version of the rule-file envelope this gem reads.
      RULE_SET_V = 1

      # The checks a rule may name in +validator+.
      VALIDATORS = %i[luhn].freeze

      # The constraints a rule may name in +boundary+.
      BOUNDARIES = %i[digit].freeze

      # Reads +key+ from a hash with string or symbol keys.
      #
      # @api private
      def self.fetch(hash, key)
        hash.fetch(key.to_s) { hash[key.to_sym] }
      end

      # Coerces an enum value from JSON (a string) to one of +allowed+.
      #
      # @api private
      # @raise [ArgumentError] for a value not in +allowed+
      def self.enum(value, allowed, what)
        return nil if value.nil?

        sym = value.to_sym
        return sym if allowed.include?(sym)

        raise ArgumentError, "unknown #{what} #{value.inspect} (expected one of #{allowed.join(', ')})"
      end

      # One redaction rule: plain data, the same shape as the Rust
      # +RuleSpec+.
      #
      # - +kind+: the label in the placeholder, +[REDACTED:<kind>]+. Several
      #   rules may share a kind.
      # - +pattern+: the regular expression, in the subset both engines read
      #   the same way (see {Rule}).
      # - +validator+: +:luhn+ or nil; a check the matched text must also pass.
      # - +boundary+: +:digit+ or nil; the match may not touch an ASCII digit
      #   on either side (the portable stand-in for a look-around).
      #
      # @example
      #   RuleSpec.from_h('kind' => 'card', 'pattern' => '[0-9]{16}', 'validator' => 'luhn')
      RuleSpec = Data.define(:kind, :pattern, :validator, :boundary) do
        def initialize(kind:, pattern:, validator: nil, boundary: nil)
          super(kind: kind.to_s.freeze, pattern: pattern.to_s.freeze,
                validator: Observe.enum(validator, VALIDATORS, 'validator'),
                boundary: Observe.enum(boundary, BOUNDARIES, 'boundary'))
        end

        # @param hash [Hash] string or symbol keys
        # @return [RuleSpec]
        def self.from_h(hash)
          new(kind: Observe.fetch(hash, :kind), pattern: Observe.fetch(hash, :pattern),
              validator: Observe.fetch(hash, :validator), boundary: Observe.fetch(hash, :boundary))
        end

        # @return [Hash{String => String}] the serde shape; absent options are omitted
        def to_h
          h = { 'kind' => kind, 'pattern' => pattern }
          h['validator'] = validator.to_s if validator
          h['boundary'] = boundary.to_s if boundary
          h
        end
      end

      # A set of redaction rules: the top-level shape of the rules file.
      #
      # - +v+: envelope version, {RULE_SET_V}.
      # - +version+: version of the rules themselves, recorded alongside
      #   redaction counts so an audit can tell which rules ran.
      # - +rules+: lexical rules for any text, in order. Earlier rules win, so
      #   specific shapes (+sk-lf-+) come before generic ones (+sk-+).
      # - +path_rules+: home-directory path rules, applied by {Redactor#mask}
      #   but not by {Redactor#redact}.
      RuleSet = Data.define(:v, :version, :rules, :path_rules) do
        def initialize(version:, rules:, v: RULE_SET_V, path_rules: []) # rubocop:disable Naming/MethodParameterName
          super(v: Integer(v), version: version.to_s.freeze,
                rules: rules.map { |r| r.is_a?(RuleSpec) ? r : RuleSpec.from_h(r) }.freeze,
                path_rules: (path_rules || []).map { |r| r.is_a?(RuleSpec) ? r : RuleSpec.from_h(r) }.freeze)
        end

        # @param hash [Hash] string or symbol keys
        # @return [RuleSet]
        def self.from_h(hash)
          new(v: Observe.fetch(hash, :v), version: Observe.fetch(hash, :version),
              rules: Observe.fetch(hash, :rules) || [], path_rules: Observe.fetch(hash, :path_rules) || [])
        end

        # @param json [String]
        # @return [RuleSet]
        def self.from_json(json)
          from_h(JSON.parse(json))
        end

        # @param path [String] a JSON rules file
        # @return [RuleSet]
        def self.load(path)
          from_json(File.read(path, encoding: Encoding::UTF_8))
        end

        # The built-in rules, read from the Rust crate's
        # +data/redaction_rules.json+, or the gem's copy of it
        # ({BUILTIN_RULES_PATH}).
        #
        # @return [RuleSet]
        def self.builtin
          load(BUILTIN_RULES_PATH)
        end

        # @return [Hash] the serde shape; empty +path_rules+ are omitted
        def to_h
          h = { 'v' => v, 'version' => version, 'rules' => rules.map(&:to_h) }
          h['path_rules'] = path_rules.map(&:to_h) unless path_rules.empty?
          h
        end

        # @return [String]
        def to_json(*args)
          to_h.to_json(*args)
        end
      end

      # Whether the ASCII digits in +text+ pass the Luhn checksum.
      #
      # Non-digits (spaces, dashes) are ignored; the digit count must be 13 to 19.
      #
      # @param text [String]
      # @return [Boolean]
      # @example
      #   Cosmos::Llm::Observe.luhn_valid?('4111 1111 1111 1111') # => true
      #   Cosmos::Llm::Observe.luhn_valid?('4111 1111 1111 1112') # => false
      def self.luhn_valid?(text)
        digits = text.to_s.scan(/[0-9]/).map(&:to_i)
        return false unless (13..19).cover?(digits.length)

        sum = digits.reverse.each_with_index.sum do |d, i|
          next d if i.even?

          d *= 2
          d > 9 ? d - 9 : d
        end
        (sum % 10).zero?
      end
    end
  end
end
