# frozen_string_literal: true

require 'json'
require 'yaml'

require_relative 'errors'

module Cosmos
  module Llm
    module Evaluate
      # One case of a dataset, in the Pydantic Evals shape: +name+, +inputs+,
      # +expected_output+, +metadata+.
      #
      # +inputs+ is a hash of named inputs, or any other value (a string, or
      # an array of turns for a multi-turn case), which the program then
      # receives as +input:+. +expected_output+ is a hash of label fields, or
      # one value, which becomes the label +expected_output+.
      #
      # @example
      #   Case.from_h('name' => 'add', 'inputs' => { 'question' => '2+2?' }, 'expected_output' => { 'answer' => '4' })
      #       .to_example.inputs  # => { question: '2+2?' }
      Case = Data.define(:name, :inputs, :expected_output, :metadata) do
        def initialize(name: nil, inputs: {}, expected_output: nil, metadata: {})
          super(name: name&.to_s, inputs: inputs, expected_output: expected_output, metadata: metadata || {})
        end

        # @param hash [Hash] string or symbol keys
        # @return [Case]
        def self.from_h(hash)
          hash = hash.transform_keys(&:to_s)
          new(name: hash['name'], inputs: hash.fetch('inputs', {}), expected_output: hash['expected_output'],
              metadata: hash['metadata'])
        end

        # @return [Boolean] whether the inputs are a list of turns
        def multi_turn?
          inputs.is_a?(Array)
        end

        # The case as an {Predict::Example}: inputs marked as inputs, the
        # expected output as labels. Name and metadata stay on the case.
        #
        # @return [Cosmos::Llm::Predict::Example]
        # @raise [DatasetError] when an input and a label share a name
        def to_example
          input_values = inputs.is_a?(Hash) ? symbolize(inputs) : { input: inputs }
          labels = case expected_output
                   when nil then {}
                   when Hash then symbolize(expected_output)
                   else { expected_output: expected_output }
                   end
          clash = input_values.keys & labels.keys
          unless clash.empty?
            raise DatasetError,
                  "case #{name.inspect}: #{clash.join(', ')} is both an input and a label"
          end

          Predict::Example.new(**input_values, **labels).with_inputs(*input_values.keys)
        end

        # @return [Hash] the Pydantic Evals shape; nil and empty fields left out
        def to_h
          { 'name' => name, 'inputs' => inputs, 'expected_output' => expected_output,
            'metadata' => (metadata unless metadata.empty?) }.compact
        end

        private

        def symbolize(hash)
          hash.to_h { |k, v| [k.to_s.to_sym, v] }
        end
      end

      # A file of {Case}s, mapped to {Predict::Example}s for the evaluator.
      #
      # JSON Lines (+.jsonl+, +.ndjson+), JSON (+.json+) and YAML (+.yml+,
      # +.yaml+, read with +YAML.safe_load+: no Ruby objects, no aliases) are
      # read. A JSON or YAML file holds a list of cases, or an object with a
      # +cases+ list and an optional +name+ (the Pydantic Evals file shape;
      # other top-level keys, such as +evaluators+, are ignored).
      #
      # A row with an +inputs+ key is a case. Any other row is a flat record,
      # the shape the Rust +devset+ reads: pass +inputs:+ to say which keys
      # are inputs, and the rest become labels; without it every key is an
      # input.
      #
      # A Dataset is Enumerable over its examples, so it can be handed to
      # {Evaluate.run} as the devset.
      #
      # @example
      #   dataset = Dataset.load('evals/support.yml')
      #   Evaluate.run(program, dataset, metric: metric)
      class Dataset
        include Enumerable

        # Extensions and the format each selects.
        FORMATS = { 'jsonl' => :jsonl, 'ndjson' => :jsonl, 'json' => :json, 'yml' => :yaml, 'yaml' => :yaml }.freeze

        # @return [String, nil] the dataset's name
        attr_reader :name

        # @return [Array<Case>] the cases, in file order
        attr_reader :cases

        # @return [Array<Cosmos::Llm::Predict::Example>] one example per case
        attr_reader :examples

        # @param cases [Array<Case>] the cases
        # @param name [String, nil] the dataset's name
        def initialize(cases, name: nil)
          @cases = cases.freeze
          @name = name
          @examples = cases.map(&:to_example).freeze
        end

        # Reads a dataset file, choosing the format by extension.
        #
        # @param path [String] the file
        # @param inputs [Array<Symbol, String>, nil] input keys for flat rows
        # @param format [Symbol, nil] +:jsonl+, +:json+, or +:yaml+, overriding
        #   the extension
        # @return [Dataset] named after the file's +name+, else its basename
        # @raise [DatasetError] for an unreadable file or a malformed row
        def self.load(path, inputs: nil, format: nil)
          format ||= FORMATS[File.extname(path).delete_prefix('.').downcase]
          raise DatasetError, "#{path}: unknown dataset format; use #{FORMATS.keys.join(', ')}" unless format

          text = File.read(path)
          parse(text, format: format, inputs: inputs, source: path,
                      default_name: File.basename(path, File.extname(path)))
        rescue Errno::ENOENT, Errno::EACCES, Errno::EISDIR => e
          raise DatasetError, "#{path}: #{e.message}"
        end

        # Parses dataset text.
        #
        # @param text [String] the file's content
        # @param format [Symbol] +:jsonl+, +:json+, or +:yaml+
        # @param inputs [Array<Symbol, String>, nil] input keys for flat rows
        # @param source [String] what error messages call the text
        # @param default_name [String, nil] the name when the text gives none
        # @return [Dataset]
        # @raise [DatasetError]
        def self.parse(text, format:, inputs: nil, source: '(dataset)', default_name: nil)
          name, rows = case format.to_sym
                       when :jsonl then [nil, jsonl_rows(text, source)]
                       when :json then document_rows(parse_json(text, source), source)
                       when :yaml then document_rows(parse_yaml(text, source), source)
                       else raise DatasetError, "#{source}: unknown dataset format #{format.inspect}"
                       end
          cases = rows.map.with_index do |(row, where), i|
            to_case(row, inputs, "#{source}#{where || " case #{i + 1}"}")
          end
          new(cases, name: name || default_name)
        end

        # @api private
        def self.jsonl_rows(text, source)
          text.each_line.with_index(1).filter_map do |line, number|
            next if line.strip.empty?

            [parse_json(line, "#{source}:#{number}"), ":#{number}"]
          end
        end

        # @api private
        def self.document_rows(document, source)
          document = document.transform_keys(&:to_s) if document.is_a?(Hash)
          list = document.is_a?(Hash) ? document['cases'] : document
          unless list.is_a?(Array)
            raise DatasetError,
                  "#{source}: expected a list of cases or an object with a 'cases' list"
          end

          [document.is_a?(Hash) ? document['name'] : nil, list.map { |row| [row, nil] }]
        end

        # @api private
        def self.parse_json(text, source)
          JSON.parse(text)
        rescue JSON::ParserError => e
          raise DatasetError, "#{source}: invalid JSON: #{e.message.lines.first.strip}"
        end

        # @api private
        def self.parse_yaml(text, source)
          YAML.safe_load(text, permitted_classes: [], aliases: false)
        rescue Psych::Exception => e
          raise DatasetError, "#{source}: invalid YAML: #{e.message}"
        end

        # @api private
        def self.to_case(row, inputs, where)
          raise DatasetError, "#{where}: expected an object, got #{row.inspect[0, 60]}" unless row.is_a?(Hash)

          row = row.transform_keys(&:to_s)
          return Case.from_h(row) if row.key?('inputs')

          keys = inputs ? inputs.map(&:to_s) : row.keys
          labels = row.except(*keys)
          Case.new(inputs: row.slice(*keys), expected_output: labels.empty? ? nil : labels)
        rescue DatasetError
          raise
        rescue StandardError => e
          raise DatasetError, "#{where}: #{e.message}"
        end

        # @yield [example] each example
        # @return [Enumerator, self]
        def each(&block)
          return enum_for(:each) unless block

          @examples.each(&block)
          self
        end

        # @return [Integer] how many cases
        def size
          @cases.length
        end
        alias length size

        # @return [Array<Cosmos::Llm::Predict::Example>] the examples
        def to_a
          @examples.dup
        end

        # @return [String]
        def to_s
          "#<Evaluate::Dataset #{@name || '(unnamed)'} cases=#{size}>"
        end
        alias inspect to_s
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
