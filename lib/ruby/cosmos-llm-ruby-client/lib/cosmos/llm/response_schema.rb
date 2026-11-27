# frozen_string_literal: true

require 'json'

module Cosmos
  module Llm
    # A request for output that matches a JSON Schema: what
    # {Chat#with_schema} and {Client#with_schema} set.
    #
    # - +name+: a label some APIs require. It is cut down to the characters
    #   OpenAI accepts (letters, digits, +_+ and +-+, at most 64).
    # - +schema+: the JSON Schema, with string keys.
    # - +strict+: whether the API should enforce the schema exactly, where it
    #   has such a switch (OpenAI's +strict+). Anthropic and Gemini always
    #   enforce it.
    #
    # In a {CompletionRequest} it travels as +extra['response_format']+, in
    # the OpenAI shape ({#to_response_format}). That is how the Rust client
    # carries it too (the Rust predict adapter puts it there), so the request
    # IR stays the same JSON in both languages. Each {Protocol} lowers it to
    # its own field, or raises {UnsupportedParameterError}.
    #
    # @example
    #   s = Cosmos::Llm::ResponseSchema.coerce({ type: 'object', properties: { n: { type: 'integer' } } })
    #   s.to_response_format['type'] # => "json_schema"
    ResponseSchema = Data.define(:name, :schema, :strict) do
      def initialize(schema:, name: nil, strict: true)
        unless schema.is_a?(Hash)
          raise ArgumentError, "a response schema must be a JSON Schema Hash, got #{schema.class}"
        end

        super(name: ResponseSchema.sanitize_name(name), schema: ResponseSchema.deep_freeze(ResponseSchema.json(schema)),
              strict: strict ? true : false)
      end

      # Builds a schema from what callers have to hand:
      #
      # - nil (returns nil, which removes a schema),
      # - a {ResponseSchema},
      # - an object with +output_json_schema+ (a +Cosmos::Llm::Signature+),
      #   named after it,
      # - an object with +to_json_schema+, or +to_h+ giving a Hash,
      # - a Hash: a JSON Schema, the +{ name:, schema:, strict: }+ wrapper, or
      #   an OpenAI +response_format+ (+{ type: 'json_schema', json_schema: ... }+).
      #
      # +name:+ and +strict:+ given here win over what the value carries.
      #
      # @param value [Object]
      # @param name [String, nil]
      # @param strict [Boolean, nil]
      # @return [ResponseSchema, nil]
      # @raise [ArgumentError] for anything else
      def self.coerce(value, name: nil, strict: nil)
        return nil if value.nil?

        found = from_value(value)
        return found if name.nil? && strict.nil?

        found.with(name: name || found.name, strict: strict.nil? ? found.strict : strict)
      end

      # @api private
      def self.from_value(value)
        return value if value.is_a?(ResponseSchema)
        return from_hash(json(value)) if value.is_a?(Hash)
        if value.respond_to?(:output_json_schema)
          return new(schema: value.output_json_schema, name: value.respond_to?(:name) ? value.name : nil)
        end
        return from_value(value.to_json_schema) if value.respond_to?(:to_json_schema)

        raise ArgumentError, "cannot use #{value.inspect} as a response schema: pass a JSON Schema Hash, " \
                             'a Signature, or an object that responds to to_json_schema'
      end
      private_class_method :from_value

      # @api private
      def self.from_hash(hash)
        hash = hash['json_schema'] if hash['type'] == 'json_schema' && hash['json_schema'].is_a?(Hash)
        if hash['schema'].is_a?(Hash) && !hash.key?('type')
          return new(schema: hash['schema'], name: hash['name'], strict: hash.fetch('strict', true))
        end

        new(schema: hash)
      end
      private_class_method :from_hash

      # Reads an OpenAI +response_format+ back. Formats that carry no schema
      # (+json_object+, +text+) give nil.
      #
      # @param format [Hash, nil] string or symbol keys
      # @return [ResponseSchema, nil]
      def self.from_response_format(format)
        return nil unless format.is_a?(Hash)

        format = json(format)
        inner = format['json_schema']
        return nil unless format['type'] == 'json_schema' && inner.is_a?(Hash) && inner['schema'].is_a?(Hash)

        new(schema: inner['schema'], name: inner['name'], strict: inner.fetch('strict', true))
      end

      # @param hash [Hash] the {#to_h} shape
      # @return [ResponseSchema]
      def self.from_h(hash)
        from_hash(json(hash))
      end

      # @param name [String, Symbol, nil]
      # @return [String]
      def self.sanitize_name(name)
        cleaned = name.to_s.gsub(/[^A-Za-z0-9_-]+/, '_').gsub(/\A_+|_+\z/, '')[0, 64]
        cleaned.nil? || cleaned.empty? ? ResponseSchema::DEFAULT_NAME : cleaned
      end

      # @api private
      def self.json(value) = JSON.parse(JSON.generate(value))

      # @api private
      def self.deep_freeze(value)
        case value
        when Hash then value.each_value { |v| deep_freeze(v) }
        when Array then value.each { |v| deep_freeze(v) }
        end
        value.freeze
      end

      # @return [Hash] +name+, +schema+ and +strict+, string keys
      def to_h = { 'name' => name, 'schema' => schema, 'strict' => strict }

      # The OpenAI +response_format+, which is also the request IR's form.
      #
      # @return [Hash]
      def to_response_format
        { 'type' => 'json_schema', 'json_schema' => { 'name' => name, 'strict' => strict, 'schema' => schema } }
      end
    end

    # The name sent when none is given.
    ResponseSchema::DEFAULT_NAME = 'response'

    class ResponseSchema
      # What a {Protocol} says about structured output. A protocol that lowers
      # +response_format+ overrides {#accepts_response_format?}; the default
      # accepts none, so a protocol that has no such field raises
      # {UnsupportedParameterError} instead of sending it to an API that would
      # ignore or reject it.
      module ProtocolSupport
        # The +response_format+ of a schema request, for {#structured_output?}.
        PROBE = { 'type' => 'json_schema' }.freeze

        # Whether this protocol can send +format+, a request's
        # +response_format+ ({CompletionRequest#response_format}).
        #
        # @param _format [Hash] string keys
        # @return [Boolean]
        def accepts_response_format?(_format) = false

        # Whether this wire format can ask for output matching a JSON Schema
        # ({CompletionRequest#schema}). Whether a given model honours it is a
        # question for the model registry (-1051); this answers for the format.
        #
        # @return [Boolean]
        def structured_output? = accepts_response_format?(PROBE)

        # @param request [CompletionRequest]
        # @return [String, nil] +'response_format'+ when the request has one
        #   this protocol cannot send
        def rejected_response_format(request)
          format = request.response_format
          'response_format' if format && !accepts_response_format?(format)
        end
      end
    end
  end
end
