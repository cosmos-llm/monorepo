# frozen_string_literal: true

module Cosmos
  module Llm
    module Evaluate
      # A metric's score together with what it cost and why.
      #
      # A metric may return a plain number; one that calls a model (a judge)
      # returns a Score so the evaluator can put the model's usage on the
      # evaluator side of the cost split and keep the {Judgment} on the row.
      # +to_f+ makes it usable anywhere a number is.
      #
      # @example
      #   Score.new(value: 0.5, usage: prediction.usage, detail: judgment).to_f  # => 0.5
      Score = Data.define(:value, :usage, :detail) do
        def initialize(value:, usage: nil, detail: nil)
          super(value: value.to_f, usage: usage, detail: detail)
        end

        # @return [Float]
        def to_f
          value
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
