# frozen_string_literal: true

require_relative 'errors'
require_relative 'dataset'
require_relative 'evaluator'

module Cosmos
  module Llm
    module Evaluate
      # A named evaluation: a program, a dataset, a metric, and the bar the
      # result must clear. The CI runner ({CI}, +rake cosmos_llm:eval[Name]+)
      # runs suites by name.
      #
      # Each subclass registers itself. Its name is the class name, without
      # its namespace and a trailing +Eval+, +Evaluation+ or +Suite+, in
      # snake case (+SupportEvaluation+ is +support+); set another with
      # {.suite_name}.
      #
      # +program+ and +metric+ take an object, or a block. A block with no
      # parameters builds the object when the suite runs, so a client is
      # built at run time (after a test's +stub_replies+, or once
      # credentials are loaded); a block with parameters, or a lambda, is the
      # program or metric itself.
      #
      # A relative +dataset+ path is read from the working directory when it
      # exists there, else from the directory of the file declaring it.
      #
      # @example
      #   class SupportEvaluation < Cosmos::Llm::Evaluate::Suite
      #     dataset 'support.yml'
      #     program { SupportBot.new }
      #     metric { Cosmos::Llm::Evaluate::Metrics.judge(criteria: %w[helpful polite], client: judge_client) }
      #     repetitions 3
      #     threshold 0.9
      #   end
      #
      #   SupportEvaluation.run.pass_rate  # => 0.93
      class Suite
        # Defaults for each setting.
        DEFAULTS = { threshold: 1.0, pass_score: 1.0, repetitions: 1, threads: Evaluator::DEFAULT_THREADS,
                     max_errors: nil, inputs: nil }.freeze

        class << self
          # @api private
          def inherited(subclass)
            super
            Suite.registry << subclass
          end

          # @return [Array<Class>] every suite subclass, in definition order
          def registry
            Suite.instance_variable_get(:@registry) || Suite.instance_variable_set(:@registry, [])
          end

          # The suite registered under +name+: its {.suite_name}, its class
          # name, or its class name without namespace, ignoring case.
          #
          # @param name [String, Symbol]
          # @return [Class]
          # @raise [ConfigurationError] naming the registered suites
          def find(name)
            key = name.to_s.downcase
            found = registry.reverse.find do |suite|
              [suite.suite_name, suite.name.to_s,
               suite.name.to_s.split('::').last].compact.map(&:downcase).include?(key)
            end
            return found if found

            known = registry.map(&:suite_name)
            raise ConfigurationError, "No evaluation suite named #{name.inspect}. " \
                                      "Known: #{known.empty? ? '(none)' : known.join(', ')}"
          end

          # @param value [String, nil] sets the name
          # @return [String] the suite's name
          def suite_name(value = nil)
            @suite_name = value.to_s if value
            @suite_name || default_name
          end

          # Sets or reads the dataset: a path to a {Dataset} file, a Dataset,
          # an array of examples, or a block returning one of those.
          #
          # @param source [String, Dataset, Array, nil]
          # @param inputs [Array<Symbol>, nil] input keys for flat rows
          # @return [Dataset, Array]
          def dataset(source = nil, inputs: nil, &block)
            if source || block
              @dataset_source = source || block
              @dataset_dir = File.dirname(caller_locations(1, 1).first.path)
              setting(:inputs, inputs) if inputs
            end
            load_dataset
          end

          # @param value [#call, nil] the program; or pass a block building one
          # @return [#call]
          def program(value = nil, &block)
            @program = value || block if value || block
            resolve(:@program, 'program')
          end

          # @param value [#call, nil] the metric; or pass a block building one
          # @return [#call]
          def metric(value = nil, &block)
            @metric = value || block if value || block
            resolve(:@metric, 'metric')
          end

          # @!method threshold(value = nil)
          #   The pass rate the suite must reach for CI to pass (default 1.0).
          # @!method pass_score(value = nil)
          #   The score a row needs to count as passing (default 1.0).
          # @!method repetitions(value = nil)
          #   How many times each case runs (default 1).
          # @!method threads(value = nil)
          #   How many rows run concurrently.
          # @!method max_errors(value = nil)
          #   Abort after this many errored rows; nil tolerates any number.
          %i[threshold pass_score repetitions threads max_errors].each do |key|
            define_method(key) { |value = nil| value.nil? ? setting(key) : setting(key, value) }
          end

          # Runs the suite.
          #
          # @param dataset [Dataset, Array, nil] an already loaded dataset;
          #   loads the suite's when nil
          # @param overrides [Hash] +repetitions:+, +threads:+, +max_errors:+,
          #   +progress:+ for this run
          # @return [Result]
          def run(dataset: nil, **overrides)
            options = { repetitions: repetitions, threads: threads, max_errors: max_errors }.merge(overrides)
            Evaluator.new(metric: metric, **options).call(program, dataset || self.dataset)
          end

          # @api private
          def setting(key, value = nil)
            @settings ||= {}
            return @settings[key] = value unless value.nil?
            return @settings[key] if @settings.key?(key)

            superclass.respond_to?(:setting) ? superclass.setting(key) : DEFAULTS[key]
          end

          private

          def default_name
            base = name.to_s.split('::').last.to_s.sub(/(Evaluation|Eval|Suite)\z/, '')
            base = name.to_s if base.empty?
            base.gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase
          end

          # The nearest value of +ivar+ up the suite hierarchy, below Suite.
          def inherited_value(ivar)
            ancestors.each do |klass|
              break if klass == Suite || !(klass.is_a?(Class) && klass < Suite)

              value = klass.instance_variable_get(ivar)
              return [value, klass] unless value.nil?
            end
            [nil, self]
          end

          def resolve(ivar, what)
            value, = inherited_value(ivar)
            raise ConfigurationError, "Suite #{suite_name} has no #{what}" if value.nil?

            value.is_a?(Proc) && value.arity.zero? && !value.lambda? ? value.call : value
          end

          def load_dataset
            source, owner = inherited_value(:@dataset_source)
            raise ConfigurationError, "Suite #{suite_name} has no dataset" if source.nil?

            source = source.call if source.is_a?(Proc)
            return source unless source.is_a?(String)

            Dataset.load(dataset_path(source, owner.instance_variable_get(:@dataset_dir)), inputs: setting(:inputs))
          end

          def dataset_path(path, dir)
            return path if File.absolute_path?(path) || File.exist?(path)

            File.expand_path(path, dir)
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
