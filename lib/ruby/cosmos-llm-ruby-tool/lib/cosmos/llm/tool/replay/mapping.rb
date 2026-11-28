# frozen_string_literal: true

require 'json'

module Cosmos
  module Llm
    module Tool
      # Replayable tool calls (see +cosmos/llm/tool/replay.rb+).
      module Replay
        # Most rows {Transforms.compact_table} keeps.
        TABLE_MAX_ROWS = 100
        # Most columns {Transforms.compact_table} keeps.
        TABLE_MAX_COLUMNS = 20
        # Most rows {Transforms.compact_table} reads when collecting columns.
        TABLE_SCAN_ROWS = 500
        # The shapings an {OutputMapping} can apply.
        TRANSFORMS = %i[identity compact_table metric_summary].freeze

        # A mapping that does not fit a result, in the Rust +MappingError+
        # shape: +:bad_pointer+ (not +""+ or +/a/b+) or +:not_an_object+ (a
        # +to+ pointer runs through a value that is not an object).
        MappingError = Data.define(:type, :pointer) do
          def initialize(type:, pointer:)
            super(type: type.to_sym, pointer: pointer.to_s)
          end

          # @param hash [Hash]
          # @return [MappingError]
          def self.from_h(hash)
            hash = hash.transform_keys(&:to_s)
            new(type: hash.fetch('type'), pointer: hash.fetch('pointer'))
          end

          # @return [Hash] string keys
          def to_h = { 'type' => type.to_s, 'pointer' => pointer }

          # @return [String]
          def to_s
            return "'#{pointer}' is not a JSON Pointer" if type == :bad_pointer

            "cannot write to '#{pointer}': a parent is not an object"
          end
        end

        # Copies the value at +from+ in the result to +to+ in the data. Both
        # are JSON Pointers (RFC 6901); +""+ is the whole value.
        DataPath = Data.define(:from, :to) do
          def initialize(from:, to:)
            super(from: from.to_s, to: to.to_s)
          end

          # @param hash [Hash]
          # @return [DataPath]
          def self.from_h(hash)
            hash = hash.transform_keys(&:to_s)
            new(from: hash.fetch('from'), to: hash.fetch('to'))
          end

          # @return [Hash] string keys
          def to_h = { 'from' => from, 'to' => to }
        end

        # What to keep of a result, and how to shape it: the {DataPath}
        # copies to make (none keeps the whole result), then a transform
        # (+:identity+, +:compact_table+ or +:metric_summary+). Inert data, as
        # the Rust +OutputMapping+.
        #
        # @example
        #   m = OutputMapping.new(paths: [DataPath.new(from: '/repo/stars', to: '/value')],
        #                         transform: :metric_summary)
        #   m.apply({ 'repo' => { 'stars' => 42 } }).first['value'] # => 42
        OutputMapping = Data.define(:paths, :transform) do
          def initialize(paths: [], transform: :identity)
            transform = transform.to_sym
            raise ArgumentError, "unknown transform #{transform.inspect}" unless TRANSFORMS.include?(transform)

            super(paths: Array(paths).map { |p| p.is_a?(DataPath) ? p : DataPath.from_h(p) }.freeze,
                  transform: transform)
          end

          # @param hash [Hash, nil]
          # @return [OutputMapping]
          def self.from_h(hash)
            hash = (hash || {}).transform_keys(&:to_s)
            new(paths: hash['paths'] || [], transform: hash['transform'] || :identity)
          end

          # @return [Hash] string keys; no +paths+ when empty
          def to_h
            hash = {}
            hash['paths'] = paths.map(&:to_h) unless paths.empty?
            hash.merge('transform' => transform.to_s)
          end

          # Maps +raw+: the data, and the +from+ paths +raw+ lacked.
          #
          # @param raw [Object] JSON data
          # @return [Array(Object, Array<String>)]
          # @raise [Refused] (+:mapping+) for a malformed pointer or a +to+
          #   that cannot be written
          def apply(raw)
            missing = []
            picked = paths.empty? ? raw : pick(raw, missing)
            [Transforms.public_send(transform, picked), missing]
          end

          private

          def pick(raw, missing)
            paths.each_with_object({}) do |path, out|
              Pointer.check!(path.from)
              Pointer.check!(path.to)
              found, value = Pointer.read(raw, path.from)
              found ? Pointer.write!(out, path.to, value) : missing << path.from
            end
          end
        end

        # JSON Pointers (RFC 6901), as far as mappings use them.
        #
        # @api private
        module Pointer
          module_function

          def check!(pointer)
            return if pointer.empty? || pointer.start_with?('/')

            raise Refused, Refusal.new(type: :mapping, error: MappingError.new(type: :bad_pointer, pointer: pointer))
          end

          def tokens(pointer) = pointer.split('/', -1).drop(1).map { |t| t.gsub('~1', '/').gsub('~0', '~') }

          # @return [Array(Boolean, Object)] whether +pointer+ is in +value+, and what is there
          def read(value, pointer)
            tokens(pointer).each do |token|
              case value
              when Hash then return [false, nil] unless value.key?(token)

                             value = value[token]
              when Array then return [false, nil] unless token.match?(/\A(0|[1-9]\d*)\z/) && token.to_i < value.size

                              value = value[token.to_i]
              else return [false, nil]
              end
            end
            [true, value]
          end

          def write!(root, pointer, value)
            return root.replace(value) if pointer.empty? && value.is_a?(Hash)

            *parents, last = tokens(pointer)
            at = parents.reduce(root) do |node, token|
              not_an_object!(pointer) unless node.is_a?(Hash)
              node[token] ||= {}
            end
            not_an_object!(pointer) unless at.is_a?(Hash)
            at[last] = value
          end

          def not_an_object!(pointer)
            raise Refused, Refusal.new(type: :mapping, error: MappingError.new(type: :not_an_object, pointer: pointer))
          end
        end

        # The fixed set of shapings, plain functions over JSON (as the Rust
        # +compact_table+ and +metric_summary+).
        module Transforms
          OBJECT_ARRAY_KEYS = %w[rows items matches results data].freeze
          METRIC_KEYS = %w[value count total score amount].freeze

          module_function

          # @return [Object] +value+ as it is
          def identity(value) = value

          # The first array of objects in +value+ (itself, or under +rows+,
          # +items+, +matches+, +results+ or +data+, or the first found
          # deeper) as +{columns, truncated, count, rows}+: up to
          # {TABLE_MAX_COLUMNS} columns of scalar fields and {TABLE_MAX_ROWS}
          # rows. A nested value in a cell is JSON text.
          #
          # @return [Hash]
          def compact_table(value)
            rows = first_object_array(value) || (value.is_a?(Hash) ? [value] : [])
            keys = columns(rows)
            kept = rows.first(TABLE_MAX_ROWS).map { |row| keys.to_h { |k| [k, cell(row[k])] } }
            { 'columns' => keys.map { |k| { 'key' => k, 'label' => humanize(k) } },
              'truncated' => rows.size > kept.size, 'count' => rows.size, 'rows' => kept }
          end

          # One headline number as +{label, value, unit?, delta?, source}+.
          # The value is a scalar, an array's length, or the first of
          # +value+, +count+, +total+, +score+, +amount+, searched depth
          # first.
          #
          # @return [Hash]
          def metric_summary(value)
            return metric_summary(value.values.first) if value.is_a?(Hash) && value.size == 1 &&
                                                         value.values.first.is_a?(Hash)

            map = value.is_a?(Hash) ? value : {}
            out = { 'label' => label_of(map, %w[label name title]) || 'Metric', 'value' => metric_value(value) || '' }
            unit = label_of(map, %w[unit])
            delta = label_of(map, %w[delta])
            out['unit'] = unit if unit
            out['delta'] = delta if delta
            out.merge('source' => value)
          end

          def scalar?(value) = !value.is_a?(Array) && !value.is_a?(Hash)

          def object_rows(items) = items.grep(Hash).first(TABLE_SCAN_ROWS)

          def first_object_array(value)
            case value
            when Array then object_rows(value)
            when Hash
              key = OBJECT_ARRAY_KEYS.find { |k| value[k].is_a?(Array) }
              key ? object_rows(value[key]) : value.each_value.lazy.filter_map { |v| first_object_array(v) }.first
            end
          end

          def columns(rows)
            rows.each_with_object([]) do |row, keys|
              row.each do |k, v|
                return keys if keys.size >= TABLE_MAX_COLUMNS

                keys << k if scalar?(v) && !keys.include?(k)
              end
            end
          end

          def cell(value) = scalar?(value) ? value : JSON.generate(value)

          def humanize(key)
            out = +''
            prev_lower = false
            key.each_char do |c|
              if ['_', '-'].include?(c)
                out << ' ' unless out.end_with?(' ')
                prev_lower = false
                next
              end
              out << ' ' if c.match?(/[A-Z]/) && prev_lower
              prev_lower = c.match?(/[a-z0-9]/)
              out << c
            end
            out = out.strip
            out.empty? ? key : out[0].upcase + out[1..]
          end

          def metric_value(value)
            case value
            when Numeric, String then value
            when Array then value.size
            when Hash
              key = METRIC_KEYS.find { |k| value[k].is_a?(Numeric) || (value[k].is_a?(String) && !value[k].empty?) }
              key ? value[key] : value.each_value.lazy.filter_map { |v| metric_value(v) }.first
            end
          end

          def label_of(map, keys)
            keys.each do |k|
              v = map[k]
              return v if v.is_a?(String)
              return JSON.generate(v) if v.is_a?(Numeric)
            end
            nil
          end
        end
      end
    end
  end
end
