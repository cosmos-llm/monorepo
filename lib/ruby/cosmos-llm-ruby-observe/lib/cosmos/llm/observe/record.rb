# frozen_string_literal: true

require 'json'

module Cosmos
  module Llm
    # Eval records. See {Cosmos::Llm::Observe}.
    module Observe
      # The eval record format version.
      EVAL_RECORD_V = 1

      # What a record can be missing, in the Rust +Reason+ order:
      #
      # - +prompt_identity_missing+: no prompt digest was captured.
      # - +snapshot_incomplete+: an input body could not be frozen.
      # - +cross_ledger_collision+: two records for the same run disagree
      #   (set by dataset builders).
      # - +trace_not_materialized+: the record was not built from the run's events.
      # - +outcome_missing+: the run ended without a verdict or an error.
      # - +model_missing+: the model was not recorded.
      RECORD_REASONS = %i[prompt_identity_missing snapshot_incomplete cross_ledger_collision
                          trace_not_materialized outcome_missing model_missing].freeze

      # How a run ended; the Rust +RecordOutcome+. +unknown+ is the default.
      RECORD_OUTCOMES = %i[success truncated asked_user unfinished no_signal deliverable_invalid failed
                           unknown].freeze

      # One input field's value; the Rust +RecordValue+, tagged by +type+:
      #
      # - +inline+: a JSON value, masked (+value+);
      # - +object+: a body in an {ObjectStore} (+object+, an {ObjectRef},
      #   whose fields are flattened into the serde shape);
      # - +missing+: a body that should have been frozen but could not be
      #   (+detail+, masked).
      RecordValue = Data.define(:type, :value, :object, :detail) do
        def initialize(type:, value: nil, object: nil, detail: nil)
          type = Observe.enum(type, %i[inline object missing], 'record value type')
          object = ObjectRef.from_h(object) if object.is_a?(Hash)
          super(type: type, value: type == :inline ? value : nil, object: type == :object ? object : nil,
                detail: type == :missing ? detail.to_s : nil)
        end

        # @api private
        def self.inline(value) = new(type: :inline, value: value)

        # @api private
        def self.object(ref) = new(type: :object, object: ref)

        # @api private
        def self.missing(detail) = new(type: :missing, detail: detail)

        # @param hash [Hash]
        # @return [RecordValue]
        def self.from_h(hash)
          h = Observe.plain_json(hash)
          case h['type']
          when 'inline' then inline(h['value'])
          when 'object' then object(ObjectRef.from_h(h))
          when 'missing' then missing(h['detail'])
          else raise ArgumentError, "unknown record value type #{h['type'].inspect}"
          end
        end

        # @return [Hash] the serde shape
        def to_h
          case type
          when :inline then { 'type' => 'inline', 'value' => Observe.sorted_json(value) }
          when :object then { 'type' => 'object', **object.to_h }
          else { 'type' => 'missing', 'detail' => detail }
          end
        end

        # @return [Object] the value an evaluator sees: the inline value, the
        #   object's serde shape, or nil for a missing body
        def example_value
          case type
          when :inline then value
          when :object then to_h
          end
        end
      end

      # Token usage across a run; the Rust +RecordUsage+.
      RecordUsage = Data.define(:prompt_tokens, :completion_tokens, :total_tokens, :cost) do
        def initialize(prompt_tokens:, completion_tokens:, total_tokens: nil, cost: nil)
          prompt_tokens = Integer(prompt_tokens)
          completion_tokens = Integer(completion_tokens)
          super(prompt_tokens: prompt_tokens, completion_tokens: completion_tokens,
                total_tokens: total_tokens.nil? ? prompt_tokens + completion_tokens : Integer(total_tokens),
                cost: cost&.to_f)
        end

        # @param hash [Hash]
        # @return [RecordUsage]
        def self.from_h(hash) = new(**members.to_h { |m| [m, Observe.fetch(hash, m)] })

        # @return [Hash] the serde shape; a nil cost is left out
        def to_h
          { 'prompt_tokens' => prompt_tokens, 'completion_tokens' => completion_tokens,
            'total_tokens' => total_tokens, 'cost' => cost }.compact
        end
      end

      # One finished run as a devset candidate, redacted; the Rust
      # +EvalRecord+.
      #
      # It holds what went into a run and what came out of it, in a form an
      # evaluator can replay: inputs by field ({RecordValue}s: inline values,
      # or {ObjectRef}s for bodies frozen in an {ObjectStore}), outputs by
      # field, the prompt digest (+-1101+), the model, token usage, the
      # outcome, and feedback labels (+-1125+).
      #
      # **Records are redacted.** The only ways to make one are
      # {RecordBuilder} and {EvalRecorder}, which mask every string they are
      # given with {Redactor#mask}; +new+ is private. Fields are read
      # through readers, so a record cannot be edited into holding raw text.
      # A record read back with {.from_h} is as redacted as when it was
      # written; use {#rescrub} on records from anywhere else.
      #
      # **Completeness is honest.** {#completeness} lists what is missing
      # (see {RECORD_REASONS}). A dataset built with +require_complete+
      # leaves such records out.
      class EvalRecord
        # @return [Integer] the format version, {EVAL_RECORD_V}
        attr_reader :v
        # @return [String]
        attr_reader :run_id
        # @return [Hash{String => RecordValue}] by field, sorted
        attr_reader :inputs
        # @return [Hash{String => Object}] by field, sorted
        attr_reader :outputs
        # @return [String, nil] the prompt digest, when captured
        attr_reader :prompt_digest
        # @return [String, nil] the model, when recorded
        attr_reader :model
        # @return [RecordUsage, nil]
        attr_reader :usage
        # @return [Symbol] one of {RECORD_OUTCOMES}
        attr_reader :outcome
        # @return [Symbol] the declared level, raised to that of any object it refers to
        attr_reader :sensitivity
        # @return [Array<FeedbackLabel>] one per score name, reasons masked
        attr_reader :labels
        # @return [Array<Symbol>] what is missing; empty for a complete record
        attr_reader :completeness

        private_class_method :new

        # A builder for run +run_id+.
        #
        # @param run_id [String]
        # @param redactor [Redactor]
        # @return [RecordBuilder]
        def self.builder(run_id, redactor: Redactor.builtin) = RecordBuilder.new(run_id, redactor: redactor)

        # Reads a record as written by {#to_h}: no masking is applied, so
        # use {#rescrub} for one from a source not known to have redacted it.
        #
        # @param hash [Hash]
        # @return [EvalRecord]
        def self.from_h(hash)
          h = Observe.plain_json(hash)
          new(v: h.fetch('v', EVAL_RECORD_V), run_id: h.fetch('run_id'),
              inputs: h.fetch('inputs', {}).transform_values { |val| RecordValue.from_h(val) },
              outputs: h.fetch('outputs', {}), prompt_digest: h['prompt_digest'], model: h['model'],
              usage: h['usage'] && RecordUsage.from_h(h['usage']), outcome: h.fetch('outcome', 'unknown'),
              sensitivity: h.fetch('sensitivity', Sensitivity::DEFAULT),
              labels: Array(h['labels']).map { |l| FeedbackLabel.from_h(l) },
              completeness: Array(h['completeness']))
        end

        # @param json [String]
        # @return [EvalRecord]
        def self.from_json(json) = from_h(JSON.parse(json))

        # @api private
        def initialize(run_id:, inputs:, outputs:, outcome:, sensitivity:, completeness:, v: EVAL_RECORD_V, # rubocop:disable Naming/MethodParameterName
                       prompt_digest: nil, model: nil, usage: nil, labels: [])
          @v = Integer(v)
          @run_id = run_id.to_s
          @inputs = inputs.to_h { |k, val| [k.to_s, val] }.sort.to_h.freeze
          @outputs = outputs.to_h { |k, val| [k.to_s, val] }.sort.to_h.freeze
          @prompt_digest = prompt_digest&.to_s
          @model = model&.to_s
          @usage = usage
          @outcome = Observe.enum(outcome, RECORD_OUTCOMES, 'record outcome')
          @sensitivity = Sensitivity.coerce(sensitivity)
          @labels = labels.dup
          @completeness = completeness.map { |r| Observe.enum(r, RECORD_REASONS, 'record reason') }.freeze
        end

        # @return [Boolean] whether nothing is missing
        def complete? = completeness.empty?

        # @return [Boolean] whether the run succeeded
        def success? = outcome == :success

        # Adds +feedback+ as a label, replacing an earlier one of the same
        # name. The reason is masked.
        #
        # @param feedback [Feedback]
        # @param redactor [Redactor]
        # @return [Boolean] false, changing nothing, when the feedback is for another run
        def add_feedback(feedback, redactor: Redactor.builtin) # rubocop:disable Naming/PredicateMethod
          return false unless feedback.run_id == run_id

          label = feedback.label
          label = label.with(reason: redactor.mask(label.reason).first) unless label.reason.nil?
          @labels = @labels.reject { |l| l.name == label.name } << label
          true
        end

        # Masks every string again: for a record read from a source not known
        # to have redacted it. Idempotent. Object bodies are not touched; they
        # were masked (or marked unredacted) when stored.
        #
        # @param redactor [Redactor]
        # @return [EvalRecord] a masked copy
        def rescrub(redactor: Redactor.builtin)
          mask = ->(value) { Observe.mask_value(redactor, value, {}) }
          inputs = @inputs.transform_values do |val|
            case val.type
            when :inline then RecordValue.inline(mask.call(val.value))
            when :missing then RecordValue.missing(mask.call(val.detail))
            else val
            end
          end
          labels = @labels.map { |l| l.reason.nil? ? l : l.with(reason: mask.call(l.reason)) }
          self.class.send(:new, **fields, run_id: mask.call(run_id), inputs: inputs,
                                          outputs: @outputs.transform_values(&mask), labels: labels)
        end

        # @return [Hash] the serde shape, in the Rust field order
        def to_h
          { 'v' => v, 'run_id' => run_id, 'inputs' => inputs.transform_values(&:to_h),
            'outputs' => Observe.sorted_json(outputs), 'prompt_digest' => prompt_digest, 'model' => model,
            'usage' => usage&.to_h, 'outcome' => outcome.to_s, 'sensitivity' => sensitivity.to_s,
            'labels' => (labels.map(&:to_h) unless labels.empty?),
            'completeness' => completeness.map(&:to_s) }.compact
        end

        def to_json(*) = to_h.to_json(*)

        # @param other [Object]
        # @return [Boolean]
        def ==(other) = other.is_a?(EvalRecord) && other.to_h == to_h
        alias eql? ==

        # @return [Integer]
        def hash = to_h.hash

        # @return [String]
        def inspect = "#<#{self.class.name} #{run_id} #{outcome} completeness=#{completeness.inspect}>"

        private

        def fields
          { v: v, run_id: run_id, inputs: inputs, outputs: outputs, prompt_digest: prompt_digest, model: model,
            usage: usage, outcome: outcome, sensitivity: sensitivity, labels: labels, completeness: completeness }
        end
      end

      # Builds an {EvalRecord}, masking everything it is given; the Rust
      # +RecordBuilder+.
      #
      # @example
      #   record = Cosmos::Llm::Observe::EvalRecord.builder('run-1')
      #                                             .input('question', 'Email bob@example.com?')
      #                                             .output('answer', 'done').model('m-1').outcome(:success).traced
      #                                             .build
      #   record.inputs['question'].value  # => "Email [REDACTED:email]?"
      #   record.completeness              # => [:prompt_identity_missing]
      class RecordBuilder
        # @param run_id [String]
        # @param redactor [Redactor]
        def initialize(run_id, redactor: Redactor.builtin)
          @redactor = redactor
          @run_id = mask_text(run_id.to_s)
          @inputs = {}
          @outputs = {}
          @prompt_digest = nil
          @model = nil
          @usage = nil
          @outcome = :unknown
          @sensitivity = Sensitivity::DEFAULT
          @labels = []
          @snapshot_failed = false
          @traced = false
        end

        # @return [Redactor] the redactor everything is masked with
        attr_reader :redactor

        # Sets an inline input, masked.
        #
        # @return [self]
        def input(field, value)
          @inputs[field.to_s] = RecordValue.inline(mask(value))
          self
        end

        # Sets an input to a stored body.
        #
        # @param object [ObjectRef]
        # @return [self]
        def input_object(field, object)
          @inputs[field.to_s] = RecordValue.object(object.is_a?(ObjectRef) ? object : ObjectRef.from_h(object))
          self
        end

        # Records that an input's body could not be frozen, which makes the
        # record +snapshot_incomplete+.
        #
        # @return [self]
        def input_missing(field, detail)
          @snapshot_failed = true
          @inputs[field.to_s] = RecordValue.missing(mask_text(detail.to_s))
          self
        end

        # Freezes +bytes+ into +store+ as input +field+, or records the
        # failure as {#input_missing}. The Rust +RecordBuilder::freeze+
        # (+freeze+ is taken in Ruby).
        #
        # @param store [ObjectStore]
        # @return [self]
        def freeze_bytes(field, store, bytes, media_type, sensitivity: Sensitivity::DEFAULT)
          object_result(field) { store.put(bytes, media_type, sensitivity: sensitivity, redactor: @redactor) }
        end

        # Freezes the file at +path+ into +store+ as input +field+, or
        # records the failure.
        #
        # @param store [ObjectStore]
        # @return [self]
        def freeze_file(field, store, path, media_type, sensitivity: Sensitivity::DEFAULT)
          object_result(field) { store.freeze_file(path, media_type, sensitivity: sensitivity, redactor: @redactor) }
        end

        # Sets an output, masked.
        #
        # @return [self]
        def output(field, value)
          @outputs[field.to_s] = mask(value)
          self
        end

        # The prompt's digest, e.g. +PlanDigest#whole+ from cosmos-llm-context.
        #
        # @return [self]
        def prompt_digest(digest)
          @prompt_digest = digest.to_s
          self
        end

        # @return [self]
        def model(model)
          @model = model.to_s
          self
        end

        # @param usage [RecordUsage, Hash]
        # @return [self]
        def usage(usage)
          @usage = usage.is_a?(RecordUsage) ? usage : RecordUsage.from_h(usage)
          self
        end

        # @param outcome [Symbol] one of {RECORD_OUTCOMES}
        # @return [self]
        def outcome(outcome)
          @outcome = Observe.enum(outcome, RECORD_OUTCOMES, 'record outcome')
          self
        end

        # The declared sensitivity; objects can only raise it.
        #
        # @return [self]
        def sensitivity(level)
          @sensitivity = Sensitivity.coerce(level)
          self
        end

        # Marks the record as built from the run's own events.
        #
        # @return [self]
        def traced
          @traced = true
          self
        end

        # Adds a feedback label (see {EvalRecord#add_feedback}).
        #
        # @param feedback [Feedback]
        # @return [self]
        def feedback(feedback)
          return self unless feedback.run_id == @run_id

          label = feedback.label
          label = label.with(reason: mask_text(label.reason)) unless label.reason.nil?
          @labels = @labels.reject { |l| l.name == label.name } << label
          self
        end

        # @return [EvalRecord] the record, with its sensitivity and completeness worked out
        def build
          objects = @inputs.values.select { |val| val.type == :object }.map { |val| val.object.sensitivity }
          EvalRecord.send(:new, run_id: @run_id, inputs: @inputs, outputs: @outputs, prompt_digest: @prompt_digest,
                                model: @model, usage: @usage, outcome: @outcome,
                                sensitivity: Sensitivity.max(@sensitivity, *objects), labels: @labels,
                                completeness: reasons)
        end

        private

        def reasons
          [(:prompt_identity_missing if @prompt_digest.nil?), (:snapshot_incomplete if @snapshot_failed),
           (:trace_not_materialized unless @traced), (:outcome_missing if @outcome == :unknown),
           (:model_missing if @model.nil?)].compact
        end

        def object_result(field)
          input_object(field, yield)
        rescue ObjectError => e
          input_missing(field, e.message)
        end

        def mask(value) = Observe.mask_value(@redactor, Observe.plain_json(value), {})

        def mask_text(text) = @redactor.mask(text).first
      end
    end
  end
end
