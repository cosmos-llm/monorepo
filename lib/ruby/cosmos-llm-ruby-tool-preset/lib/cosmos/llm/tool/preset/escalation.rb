# frozen_string_literal: true

require_relative 'sandbox_policy'

module Cosmos
  module Llm
    module Tool
      module Preset
        # Per-call sandbox escalation for +exec+ and +run_code+.
        #
        # A tool built with +escalate_to: [policies]+ gains a +sandbox+
        # argument (one of the policy names) and a +reason+. A call that
        # names a sandbox other than the default needs an approval, and that
        # approval is single-use (+single_use_approval+, 1067 approvals):
        #
        # - the approver sees the command or code, the reason, and
        #   {SandboxPolicy#summary} plus the whole policy in the preview;
        # - the approval is bound to the call id, the input (so the code)
        #   and the preview (so the policy as it was approved). The chat
        #   builds the request again just before the run and refuses the call
        #   if it changed;
        # - it is used once, and cannot be remembered (+remember: true+
        #   raises);
        # - a chat's approval policy can deny it but not allow it.
        #
        # An unknown sandbox name is an error; it never falls back to the
        # default.
        class Escalation
          # An unknown sandbox name.
          class UnknownSandbox < ArgumentError; end

          # @return [SandboxPolicy]
          attr_reader :default

          # @param default [SandboxPolicy]
          # @param escalate_to [Array<SandboxPolicy>]
          def initialize(default, escalate_to = [])
            @default = default
            @policies = { default.name => default }
            Array(escalate_to).each do |policy|
              raise ArgumentError, "two sandboxes are named #{policy.name}" if @policies.key?(policy.name)

              @policies[policy.name] = policy
            end
            @policies.freeze
          end

          # @return [Array<String>] the sandbox names, the default first
          def names
            @policies.keys
          end

          # @return [Boolean] whether any wider sandbox can be asked for
          def any?
            @policies.size > 1
          end

          # The sandbox a call names, or nil.
          #
          # @param input [Hash]
          # @return [String, nil]
          def requested(input)
            name = input['sandbox'] || input[:sandbox]
            name.nil? || name.to_s.empty? ? nil : name.to_s
          end

          # Whether the call asks for a known sandbox other than the default.
          #
          # @param input [Hash]
          # @return [Boolean]
          def escalating?(input)
            name = requested(input)
            !name.nil? && name != default.name && @policies.key?(name)
          end

          # The policy a call runs under.
          #
          # @param input [Hash]
          # @return [SandboxPolicy]
          # @raise [UnknownSandbox]
          def policy_for(input)
            name = requested(input) || default.name
            @policies.fetch(name) do
              raise UnknownSandbox, "unknown sandbox #{name.inspect}; choose one of #{names.join(', ')}. " \
                                    'Nothing was run.'
            end
          end

          # The approval preview of a call: +fields+ (the command or code),
          # then the sandbox, the reason and the policy.
          #
          # @param input [Hash]
          # @param fields [Hash]
          # @return [Hash]
          def preview(input, fields)
            policy = policy_for(input)
            reason = input['reason'] || input[:reason]
            preview = fields.merge('sandbox' => policy.name, 'allows' => policy.summary, 'policy' => policy.to_h)
            preview['reason'] = reason.to_s if reason
            preview
          rescue UnknownSandbox => e
            fields.merge('error' => e.message)
          end

          # Adds the +sandbox+ and +reason+ parameters and the approval
          # settings to a tool definition, when there is anything to escalate
          # to.
          #
          # @param definition [Cosmos::Llm::Tool::Definition]
          # @yield [input] the call's own preview fields
          # @return [void]
          def declare(definition, &fields)
            return unless any?

            escalation = self
            definition.parameter :sandbox, type: :string, enum: names, required: false, description: describe
            definition.parameter :reason, type: :string, required: false,
                                          description: 'Why the wider sandbox is needed; shown to the user'
            definition.requires_approval { |input| escalation.escalating?(input) }
            definition.single_use_approval { |input| escalation.escalating?(input) }
            definition.preview { |input| escalation.preview(input, fields.call(input)) }
          end

          private

          def describe
            wider = @policies.values.drop(1).map(&:summary).join('. ')
            "Sandbox to run in (default #{default.name}: #{default.summary.split(': ', 2).last}). " \
              "A wider one asks the user first, every time; give a reason. #{wider}."
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
