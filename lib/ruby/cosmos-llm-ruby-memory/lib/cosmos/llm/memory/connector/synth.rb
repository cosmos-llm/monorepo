# frozen_string_literal: true

require 'json'

module Cosmos
  module Llm
    module Memory
      # See {Connector}.
      module Connector
        # The +limit+ used when a limit-like field has no hint and no default.
        DEFAULT_LIMIT = 10

        # What the caller knows that a schema may ask for (the Rust
        # +ArgHints+).
        #
        # - +queries+: search terms for query-like fields (+query+, +q+,
        #   +search+, ...). A tool with such a field is called once per
        #   query, up to the per-tool budget; the first is used for a single
        #   call.
        # - +limit+: for limit-like fields (+limit+, +max_results+,
        #   +page_size+, ...); {DEFAULT_LIMIT} when nil.
        # - +since+ / +until+: for start- and end-date fields, as the tool
        #   expects them, usually ISO 8601 dates.
        # - +values+: values by exact field name, such as a workspace id.
        #   They win over every guess.
        #
        # @example
        #   hints = Cosmos::Llm::Memory::Connector::ArgHints.new.query('payments').with_limit(5).value('team_id', 'T42')
        #   hints.queries # => ["payments"]
        ArgHints = Data.define(:queries, :limit, :since, :until, :values) do
          def initialize(queries: [], limit: nil, since: nil, until: nil, values: {})
            super(queries: queries.map(&:to_s).freeze, limit: limit&.then { |n| Integer(n) },
                  since: since&.to_s, until: binding.local_variable_get(:until)&.to_s,
                  values: Connector.plain(values.to_h.transform_keys(&:to_s)).freeze)
          end

          # @return [ArgHints] with +text+ added to the queries
          def query(text) = with(queries: [*queries, text.to_s])

          # @return [ArgHints] with the value of +field+ set
          def value(field, value) = with(values: values.merge(field.to_s => value))

          # @return [ArgHints] with this limit
          def with_limit(count) = with(limit: Integer(count))

          # @return [ArgHints] with this start date
          def with_since(date) = with(since: date.to_s)

          # @return [ArgHints] with this end date
          def with_until(date) = with(until: date.to_s)

          # @api private
          # @return [ArgHints] these hints with only +q+ as the query
          def with_only_query(text) = with(queries: text.nil? ? [] : [text])

          # @return [Hash] the Rust serde shape; empty fields are left out
          def to_h
            hash = {}
            hash['queries'] = queries.dup unless queries.empty?
            hash['limit'] = limit unless limit.nil?
            hash['since'] = since unless since.nil?
            hash['until'] = self.until unless self.until.nil?
            hash['values'] = values.dup unless values.empty?
            hash
          end

          # @return [String]
          def to_json(*args) = to_h.to_json(*args)

          # @param hash [Hash]
          # @return [ArgHints]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_s)
            new(queries: h.fetch('queries', []), limit: h['limit'], since: h['since'], until: h['until'],
                values: h.fetch('values', {}))
          end
        end

        # What {ToolArgSynth.from_schema} came up with (the Rust
        # +Synthesized+, tagged by +type+): {Args} or {Skip}.
        module Synthesized
          # Arguments to call the tool with. +uses_query+ says a query-like
          # field was filled, so other queries could be tried.
          Args = Data.define(:args, :uses_query) do
            def initialize(args:, uses_query: false)
              super(args: Connector.plain(args).freeze, uses_query: uses_query == true)
            end

            # @return [Hash]
            def to_h
              hash = { 'type' => 'args', 'args' => args }
              hash['uses_query'] = true if uses_query
              hash
            end

            # @return [String]
            def to_json(*args) = to_h.to_json(*args)
          end

          # The tool cannot be called without guessing: +field+ (a dotted
          # path) is required and could not be filled, for +reason+.
          Skip = Data.define(:field, :reason) do
            # @return [Hash]
            def to_h = { 'type' => 'skip', 'field' => field, 'reason' => reason }

            # @return [String]
            def to_json(*args) = to_h.to_json(*args)
          end

          # @param hash [Hash]
          # @return [Args, Skip]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_s)
            case h['type']
            when 'args' then Args.new(args: h.fetch('args'), uses_query: h.fetch('uses_query', false))
            when 'skip' then Skip.new(field: h.fetch('field'), reason: h.fetch('reason'))
            else raise ArgumentError, "unknown synthesized type #{h['type'].inspect}"
            end
          end
        end

        # Tool arguments from a JSON Schema, without a model (the Rust
        # +ToolArgSynth+). A pure function, useful beyond memory: smoke
        # testing an MCP server, for one.
        module ToolArgSynth
          QUERY = %w[query q search search_query keyword keywords term terms text].freeze
          LIMIT = %w[limit max_results maxresults page_size pagesize per_page count top_k n max].freeze
          SINCE = %w[since after start start_date startdate from from_date oldest].freeze
          UNTIL = %w[until before end end_date enddate to to_date latest].freeze
          private_constant :QUERY, :LIMIT, :SINCE, :UNTIL

          # A required field that cannot be filled.
          Missing = Class.new(StandardError) do
            attr_reader :field

            def initialize(field, reason)
              @field = field
              super(reason)
            end
          end
          private_constant :Missing

          class << self
            # Arguments for a tool whose input schema is +schema+, or a skip.
            #
            # Each required field is filled, in this order, from: a hint
            # value by name; the schema's +default+ or +const+; its first
            # +enum+ value; a query, limit or date hint when the name says it
            # is one (a limit falls back to {DEFAULT_LIMIT}, clamped to the
            # schema's bounds); a boolean +false+; or, for a nested object,
            # its own required fields. Anything else, and any id-like field
            # (+id+, +*_id+, +uuid+, +url+, +path+, ...) without a hint, is a
            # {Synthesized::Skip}.
            #
            # Optional fields are left out, except query, limit and date
            # fields when there is a hint for them (a limit always), and
            # fields with a hint value.
            #
            # @param schema [Hash] a JSON Schema
            # @param hints [ArgHints]
            # @return [Synthesized::Args, Synthesized::Skip]
            # @example
            #   search = { 'type' => 'object', 'required' => ['query'],
            #              'properties' => { 'query' => { 'type' => 'string' },
            #                                'limit' => { 'type' => 'integer', 'maximum' => 5 } } }
            #   ToolArgSynth.from_schema(search, ArgHints.new.query('ledger')).args
            #   # => {"query"=>"ledger", "limit"=>5}
            def from_schema(schema, hints = ArgHints.new)
              state = { uses_query: false }
              args = object(Connector.plain(schema), hints, '', state)
              Synthesized::Args.new(args: args, uses_query: state[:uses_query])
            rescue Missing => e
              Synthesized::Skip.new(field: e.field, reason: e.message)
            end

            # The role a field's name and format suggest.
            #
            # @api private
            # @return [Symbol] +:query+, +:limit+, +:since+, +:until+, +:id_like+ or +:other+
            def role(name, schema)
              n = name.downcase.tr('-', '_')
              format = schema.is_a?(Hash) && schema['format'].is_a?(String) ? schema['format'] : ''
              if QUERY.include?(n) then :query
              elsif LIMIT.include?(n) then :limit
              elsif SINCE.include?(n) then :since
              elsif UNTIL.include?(n) then :until
              elsif id_like?(name) || %w[uuid uri url].include?(format) then :id_like
              else :other
              end
            end

            # +id+, +uuid+, +*_id+, +*Id+, +*_ids+, +key+, +path+, +url+,
            # +uri+, +slug+, +handle+: fields naming one specific thing,
            # which cannot be guessed.
            #
            # @param name [String]
            # @return [Boolean]
            def id_like?(name)
              n = name.downcase
              %w[id ids uuid key path url uri slug handle].include?(n) ||
                %w[_id _ids -id _key _url _path].any? { |s| n.end_with?(s) } ||
                %w[Id Ids ID].any? { |s| name.end_with?(s) }
            end

            # The required fields of an object schema.
            #
            # @api private
            # @return [Array<String>]
            def required(schema)
              list = schema.is_a?(Hash) ? schema['required'] : nil
              list.is_a?(Array) ? list.grep(String) : []
            end

            private

            def type_of(schema)
              return '' unless schema.is_a?(Hash)

              case (t = schema['type'])
              when String then t
              when Array then t.grep(String).find { |x| x != 'null' } || ''
              else schema.key?('properties') ? 'object' : ''
              end
            end

            def object(schema, hints, prefix, state)
              props = schema.is_a?(Hash) && schema['properties'].is_a?(Hash) ? schema['properties'] : {}
              required = required(schema)
              args = {}
              required.each do |name|
                value = fill(name, props[name], hints, true, "#{prefix}#{name}", state)
                args[name] = value unless value.nil?
              end
              props.each do |name, field|
                next if required.include?(name)

                begin
                  value = fill(name, field, hints, false, "#{prefix}#{name}", state)
                rescue Missing
                  next
                end
                args[name] = value unless value.nil?
              end
              args
            end

            # A value for one field; nil leaves an optional field out.
            def fill(name, field, hints, required, path, state)
              return hints.values[name] if hints.values.key?(name)

              ty = type_of(field)
              role = role(name, field)
              case role
              when :query
                return query(hints, required, path, state) if ['string', ''].include?(ty)
              when :limit
                return clamp(hints.limit || DEFAULT_LIMIT, field) if ['integer', 'number', ''].include?(ty)
              when :since, :until
                return date(role == :since ? hints.since : hints.until, required, path) if ['string', ''].include?(ty)
              end
              return nil unless required

              guess(name, field, ty, role, hints, path, state)
            end

            def query(hints, required, path, state)
              q = hints.queries.first
              raise Missing.new(path, 'a required query and no query hint') if q.nil? && required
              return nil if q.nil?

              state[:uses_query] = true
              q
            end

            def date(hint, required, path)
              raise Missing.new(path, 'a required date and no date hint') if hint.nil? && required

              hint
            end

            def guess(_name, field, type, role, hints, path, state)
              field = {} unless field.is_a?(Hash)
              return field['default'] if field.key?('default')
              return field['const'] if field.key?('const')
              return field['enum'].first if field['enum'].is_a?(Array) && !field['enum'].empty?
              raise Missing.new(path, 'an id-like field with no hint') if role == :id_like

              case type
              when 'boolean' then false
              when 'object' then object(field, hints, "#{path}.", state)
              else raise Missing.new(path, 'a required field that cannot be guessed')
              end
            end

            def clamp(n, field) # rubocop:disable Naming/MethodParameterName
              bound = ->(k) { field.is_a?(Hash) && field[k].is_a?(Integer) && !field[k].negative? ? field[k] : nil }
              hi = bound['maximum']
              lo = bound['minimum'] || 1
              lo = [lo, hi].min if hi
              n = [n, lo].max
              hi ? [n, hi].min : n
            end
          end
        end

        # +value+ as plain JSON data: string keys, no symbols.
        #
        # @api private
        def self.plain(value) = JSON.parse(JSON.generate(value))
      end
    end
  end
end
