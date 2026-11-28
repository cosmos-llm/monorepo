# frozen_string_literal: true

require 'set'

require 'cosmos/llm/observe'

require_relative 'dataset'

module Cosmos
  module Llm
    module Evaluate
      # Why a record was left out of a dataset; the Rust +ExclusionReason+,
      # tagged by +type+: +filtered+, +incomplete+ (+reasons+, the record's
      # completeness plus any +cross_ledger_collision+), or
      # +needs_promotion+ (+sensitivity+).
      ExclusionReason = Data.define(:type, :reasons, :sensitivity) do
        def initialize(type:, reasons: [], sensitivity: nil)
          type = type.to_sym
          unless %i[filtered incomplete needs_promotion].include?(type)
            raise DatasetError, "unknown exclusion reason #{type.inspect}"
          end

          super(type: type, reasons: type == :incomplete ? Array(reasons).map(&:to_sym).freeze : [].freeze,
                sensitivity: type == :needs_promotion ? Observe::Sensitivity.coerce(sensitivity) : nil)
        end

        # @param hash [Hash]
        # @return [ExclusionReason]
        def self.from_h(hash)
          h = hash.transform_keys(&:to_s)
          new(type: h.fetch('type'), reasons: h['reasons'] || [], sensitivity: h['sensitivity'])
        end

        # @return [Hash] the serde shape
        def to_h
          case type
          when :incomplete then { 'type' => 'incomplete', 'reasons' => reasons.map(&:to_s) }
          when :needs_promotion then { 'type' => 'needs_promotion', 'sensitivity' => sensitivity.to_s }
          else { 'type' => 'filtered' }
          end
        end
      end

      # One record left out of a dataset, and why; the Rust +Exclusion+.
      Exclusion = Data.define(:run_id, :reason) do
        def initialize(run_id:, reason:)
          super(run_id: run_id.to_s, reason: reason.is_a?(ExclusionReason) ? reason : ExclusionReason.from_h(reason))
        end

        # @param hash [Hash]
        # @return [Exclusion]
        def self.from_h(hash)
          h = hash.transform_keys(&:to_s)
          new(run_id: h.fetch('run_id'), reason: h.fetch('reason'))
        end

        # @return [Hash] the serde shape
        def to_h
          { 'run_id' => run_id, 'reason' => reason.to_h }
        end
      end

      # Devsets from eval records; see {Dataset.from_records}.
      class Dataset
        # What {RecordsBuilder#build} produced: the devset, the run ids
        # behind each example (in the same order), and every record left
        # out, with why. Enumerable over the examples, so it can be handed to
        # {Evaluate.run} as the devset.
        Built = Data.define(:examples, :included, :excluded) do
          include Enumerable

          # @yield [example]
          def each(&block)
            examples.each(&block)
          end

          # @return [Array<Cosmos::Llm::Predict::Example>]
          def to_a
            examples.dup
          end
        end

        # A devset from +cosmos-llm-observe+ {Observe::EvalRecord}s, which
        # are already redacted; the Rust +Dataset::from_records+. The
        # record's inputs become the example's inputs, and its outputs the
        # labels (the reference answer). Hashes in the record shape are read
        # with {Observe::EvalRecord.from_h}.
        #
        # @example
        #   built = Dataset.from_records(records).filter(&:success?).build
        #   built.examples                       # the devset
        #   built.excluded.map { |e| e.to_h }    # who was left out, and why
        #
        # @param records [Array<Observe::EvalRecord, Hash>]
        # @return [RecordsBuilder]
        def self.from_records(records)
          RecordsBuilder.new(records)
        end

        # Builds a devset from eval records with three rules, in order:
        #
        # 1. A record the {#filter} rejects is +filtered+.
        # 2. Under {#require_complete} (the default), a record with any
        #    completeness reason is +incomplete+. Records that share a run id
        #    but differ are all +cross_ledger_collision+; exact duplicates are
        #    kept once.
        # 3. A record at +:private+ sensitivity or above needs {#promote}. It
        #    is never included automatically.
        #
        # An input stored as an object becomes the record value's serde shape
        # (with +"type" => "object"+ and the sha256), for a program to resolve
        # against the object store; a missing one becomes nil.
        class RecordsBuilder
          # @param records [Array<Observe::EvalRecord, Hash>]
          def initialize(records)
            @records = records.map { |r| r.is_a?(Hash) ? Observe::EvalRecord.from_h(r) : r }.freeze
            @filter = nil
            @require_complete = true
            @promoted = Set.new
          end

          # Keeps only records the block accepts.
          #
          # @yield [record]
          # @return [self]
          def filter(&keep)
            @filter = keep
            self
          end

          # @param require [Boolean] whether incomplete records are left out (the default)
          # @return [self]
          def require_complete(require = true) # rubocop:disable Style/OptionalBooleanParameter
            @require_complete = require
            self
          end

          # Allows +record+ (or a run id) in although it is private or above.
          #
          # @return [self]
          def promote(record)
            @promoted << (record.respond_to?(:run_id) ? record.run_id : record.to_s)
            self
          end

          # Runs the rules.
          #
          # @return [Built]
          def build
            collided = collisions
            examples = []
            included = []
            excluded = []
            seen = Set.new
            @records.each do |record|
              id = record.run_id
              collision = collided.include?(id)
              next if !collision && !seen.add?(id)

              reason = exclusion(record, collision, seen)
              next if reason == :skip

              if reason
                excluded << Exclusion.new(run_id: id, reason: reason)
              else
                examples << example(record)
                included << id
              end
            end
            Built.new(examples: examples.freeze, included: included.freeze, excluded: excluded.freeze)
          end

          private

          def collisions
            @records.group_by(&:run_id).select { |_, rs| rs.any? { |r| r != rs.first } }.keys.to_set
          end

          def exclusion(record, collision, seen)
            return ExclusionReason.new(type: :filtered) if @filter && !@filter.call(record)

            if @require_complete
              reasons = record.completeness.dup
              reasons << :cross_ledger_collision if collision
              return ExclusionReason.new(type: :incomplete, reasons: reasons) unless reasons.empty?
            elsif collision && !seen.add?(record.run_id)
              # Without completeness, the first of a colliding run wins.
              return :skip
            end
            return nil unless Observe::Sensitivity.needs_promotion?(record.sensitivity)
            return nil if @promoted.include?(record.run_id)

            ExclusionReason.new(type: :needs_promotion, sensitivity: record.sensitivity)
          end

          def example(record)
            values = record.inputs.to_h { |field, value| [field.to_sym, value.example_value] }
            input_keys = values.keys
            record.outputs.each { |field, value| values[field.to_sym] = value unless values.key?(field.to_sym) }
            Predict::Example.new(**values).with_inputs(*input_keys)
          end
        end
      end
    end
  end
end
