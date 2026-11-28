# frozen_string_literal: true

module Cosmos
  module Llm
    module Tool
      # A small approval policy by mode, after the Rust +PolicyEngine+
      # modes (+lib/rust/TODO/done/150-safety-policy.md+), for
      # +Chat#with_approval_policy+ or +Loop.run(approver:)+. It reads only
      # the {ApprovalRequest}: the tool name and the {ToolHints} its effect
      # gives (+effect :read_only+ is read-only, +:mutating+ destructive).
      #
      # Evaluation: +deny+ names, then +allow+ names, then read-only calls
      # (always allowed), then the mode:
      #
      # | mode         | any other call                        |
      # |--------------|---------------------------------------|
      # | +:read_only+ | denied                                |
      # | +:ask+       | a person decides                      |
      # | +:full_auto+ | left to the tool (+requires_approval+) |
      #
      # Rust's +auto-edit+ needs the edit/shell distinction, which Ruby
      # tools do not declare yet, and path rules need workspace roots; both
      # are left out.
      #
      # @example
      #   chat.with_approval_policy(Tool::ApprovalPolicy.new(mode: :ask, allow: %w[grep], deny: %w[exec]))
      class ApprovalPolicy
        # The modes, strictest first.
        MODES = %i[read_only ask full_auto].freeze

        # @return [Symbol]
        attr_reader :mode

        # @param mode [Symbol] one of {MODES}
        # @param allow [Array<String, Symbol>] tools that always run
        # @param deny [Array<String, Symbol>] tools that never run
        def initialize(mode: :ask, allow: [], deny: [])
          @mode = mode.to_sym
          raise ArgumentError, "unknown approval mode #{mode.inspect}" unless MODES.include?(@mode)

          @allow = allow.map(&:to_s)
          @deny = deny.map(&:to_s)
        end

        # @param request [ApprovalRequest]
        # @return [Decision, Boolean, nil] as +Chat#with_approval_policy+ reads it
        def call(request)
          return Decision.deny("#{request.tool} is not allowed by policy") if @deny.include?(request.tool)
          return false if @allow.include?(request.tool) || request.hints.read_only

          case mode
          when :read_only then Decision.deny("#{request.tool} is not read-only, and this session is read-only")
          when :ask then true
          end
        end

        # @return [Proc]
        def to_proc = method(:call).to_proc
      end
    end
  end
end
