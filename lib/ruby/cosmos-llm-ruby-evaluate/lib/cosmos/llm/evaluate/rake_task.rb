# frozen_string_literal: true

require 'rake'
require 'rake/tasklib'

require 'cosmos/llm/evaluate'
require_relative 'ci'

module Cosmos
  module Llm
    module Evaluate
      # Defines +rake cosmos_llm:eval[Name]+, which loads the suite files,
      # runs the named {Suite} (every suite when no name is given) through
      # {CI.run}, writes +<report_dir>/<suite>.json+, and exits 1 when a
      # pass rate is below its threshold.
      #
      # The task's second argument, or the +THRESHOLD+ environment variable,
      # overrides the suites' thresholds.
      #
      # @example Rakefile
      #   require 'cosmos/llm/evaluate/rake_task'
      #   Cosmos::Llm::Evaluate::RakeTask.new do |task|
      #     task.pattern = 'evals/**/*_eval.rb'
      #     task.report_dir = 'tmp/evals'
      #   end
      #
      #   # rake cosmos_llm:eval[support]
      #   # rake 'cosmos_llm:eval[support,0.9]'
      class RakeTask < ::Rake::TaskLib
        # @return [String, Array<String>] globs of suite files to load
        attr_accessor :pattern

        # @return [String] where reports are written
        attr_accessor :report_dir

        # @return [Symbol] the namespace
        attr_accessor :namespace_name

        # @param namespace_name [Symbol] the task namespace
        # @yield [self] to configure the task
        def initialize(namespace_name = :cosmos_llm)
          super()
          @namespace_name = namespace_name
          @pattern = 'evals/**/*_eval.rb'
          @report_dir = CI::DEFAULT_REPORT_DIR
          yield self if block_given?
          define
        end

        # Loads the suite files.
        #
        # @return [Array<String>] the files loaded
        def load_suites
          Array(@pattern).flat_map { |glob| Dir.glob(glob) }.sort.each { |file| require File.expand_path(file) }
        end

        # Runs the task's body: loads suites, runs them, exits on failure.
        #
        # @param name [String, nil] the suite name
        # @param threshold [String, nil] a threshold override
        # @return [void]
        def execute(name, threshold)
          load_suites
          threshold ||= ENV.fetch('THRESHOLD', nil)
          status = CI.run(name, report_dir: @report_dir, threshold: threshold&.to_f)
          exit(status) unless status.zero?
        end

        private

        def define
          namespace @namespace_name do
            desc 'Run evaluation suites, write JSON reports, and fail below the threshold'
            task :eval, %i[name threshold] do |_task, args|
              execute(args[:name], args[:threshold])
            end
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
