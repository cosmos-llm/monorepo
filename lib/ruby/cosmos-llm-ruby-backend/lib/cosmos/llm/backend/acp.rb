# frozen_string_literal: true

require 'json'

module Cosmos
  module Llm
    module Backend
      # An Agent Client Protocol client: drive any ACP agent over stdio.
      # The Ruby half of the Rust crate's +acp+ module (lib/TODO/-1128).
      #
      # ACP is JSON-RPC 2.0, one message per line, over the agent's stdin
      # and stdout. One client covers every ACP agent; a spec only says how
      # to start it:
      #
      #   {"id": "my-acp-agent", "bins": ["my-agent"],
      #    "args": [{"args": ["--acp"]}],
      #    "prompt_delivery": {"methods": ["protocol"]},
      #    "stream_format": "acp_json_rpc", "approvals": "routed"}
      #
      # {Runner.run} then does, for that spec ({Session}):
      #
      # 1. +initialize+, declaring no file-system or terminal capabilities,
      #    so the agent uses its own tools.
      # 2. +session/load+ when the turn resumes a session and the agent can
      #    load one (the history it replays is not re-sent as events),
      #    otherwise, or when the load returns an error, +session/new+.
      #    {RunOutcome#resumed} says which.
      # 3. With a model: +session/set_config_option+, falling back to
      #    +session/set_model+. If neither works the run fails rather than
      #    using another model.
      # 4. +session/prompt+ with a text block and a +resource_link+ per
      #    image. Its +session/update+ notifications become events
      #    ({AcpStream}).
      # 5. On cancellation, +session/cancel+, then the process is killed if
      #    the prompt has not returned within {AcpSettings#cancel_grace_ms}.
      #
      # == Permissions
      #
      # A +session/request_permission+ goes to the run's approver as a
      # +Cosmos::Llm::ApprovalRequest+ whose +origin+ is the backend, with
      # +approval_requested+ / +approval_resolved+ events around it, exactly
      # as our own loop asks. The {Cosmos::Llm::Decision} goes back as one
      # of the agent's options ({Acp.choose_option}); an +allow_always+ is
      # also remembered, so later calls it covers are answered without
      # asking. With no approver, +:unattended+ uses {UNATTENDED_APPROVER}
      # and +:supervised+ denies. If no offered option fits the decision,
      # the turn is cancelled and the run fails instead of hanging. Every
      # answer is a {PermissionRecord} in {RunOutcome#approvals}.
      #
      # The approver may take as long as it likes: the silence watchdog does
      # not count time spent waiting on it.
      #
      # == Tool rows
      #
      # Every call that was shown gets a +tool_finished+. One the agent never
      # closes is closed when the turn ends (or is interrupted) with an error
      # outcome whose +display+ is +{"host_synthesized" => true, "reason"}+.
      #
      # == Watchdog and timeouts
      #
      # {AcpSettings#silence_limit_ms} (10 minutes by default) fails the run
      # when the agent prints nothing for that long; every line resets it,
      # and 0 disables it. Requests other than +session/prompt+ also time out
      # after {AcpSettings#request_timeout_ms}. Both failures are retryable,
      # and an error the agent reports is marked retryable when the
      # provider-error pattern table ({Cosmos::Llm::Failure.classify_text})
      # says it is transient (+overloaded+, +stream idle timeout+, ...).
      module Acp
        # The ACP protocol version this client speaks.
        PROTOCOL_VERSION = 1

        # The option id some agents give "allow for this session". Preferred
        # for +allow_always+ over a plain +allow_always+ option.
        SESSION_OPTION_ID = 'approve_for_session'

        # The kinds of {PermissionOption}. +:other+ is a kind this client
        # does not know, and is never chosen.
        OPTION_KINDS = %i[allow_once allow_always reject_once reject_always other].freeze

        # The failure categories whose agent errors are worth retrying.
        TRANSIENT = %i[rate_limit server timeout network streaming].freeze

        # Limits for an ACP run. Mirrors the Rust +AcpSettings+; {#to_h} is
        # its serde shape (+tests/golden/acp_settings.json+).
        #
        # @example
        #   Cosmos::Llm::Backend::Acp::AcpSettings.new(silence_limit_ms: 30_000).silence # => 30.0
        AcpSettings = Data.define(:silence_limit_ms, :request_timeout_ms, :cancel_grace_ms) do
          def initialize(silence_limit_ms: 600_000, request_timeout_ms: 120_000, cancel_grace_ms: 5_000)
            super(silence_limit_ms: Integer(silence_limit_ms), request_timeout_ms: Integer(request_timeout_ms),
                  cancel_grace_ms: Integer(cancel_grace_ms))
          end

          # @return [AcpSettings]
          def self.from_h(hash)
            hash = Wire.hash(hash, 'acp settings')
            new(**hash.slice('silence_limit_ms', 'request_timeout_ms', 'cancel_grace_ms').transform_keys(&:to_sym))
          end

          # @return [Float, nil] the silence limit in seconds; nil when disabled
          def silence = silence_limit_ms.positive? ? silence_limit_ms / 1000.0 : nil

          # @return [Float, nil] the request timeout in seconds; nil when disabled
          def request = request_timeout_ms.positive? ? request_timeout_ms / 1000.0 : nil

          # @return [Float] the grace period in seconds
          def grace = cancel_grace_ms / 1000.0

          # @return [Hash]
          def to_h
            { 'silence_limit_ms' => silence_limit_ms, 'request_timeout_ms' => request_timeout_ms,
              'cancel_grace_ms' => cancel_grace_ms }
          end
        end

        # One answer an agent offers in +session/request_permission+.
        PermissionOption = Data.define(:option_id, :name, :kind) do
          def initialize(option_id:, kind:, name: '')
            kind = kind.to_s.to_sym
            super(option_id: option_id.to_s, name: name.to_s, kind: OPTION_KINDS.include?(kind) ? kind : :other)
          end

          # Reads ACP's +{optionId, name, kind}+.
          #
          # @return [PermissionOption, nil]
          def self.from_wire(v)
            id = Normalize.str(v, 'optionId')
            id && new(option_id: id, name: Normalize.str(v, 'name') || '', kind: Normalize.str(v, 'kind') || :other)
          end

          # @return [PermissionOption]
          def self.from_h(hash)
            hash = Wire.hash(hash, 'permission option')
            new(option_id: hash.fetch('option_id'), name: hash['name'] || '', kind: hash.fetch('kind'))
          end

          # @return [Hash]
          def to_h
            hash = { 'option_id' => option_id }
            hash['name'] = name unless name.empty?
            hash['kind'] = kind.to_s
            hash
          end
        end

        # The answer sent back to the agent: +:selected+ with an option id,
        # or +:cancelled+ (the prompt turn is being cancelled).
        PermissionOutcome = Data.define(:type, :option_id) do
          def initialize(type:, option_id: nil)
            type = Wire.enum(type, %i[selected cancelled], 'permission outcome')
            raise ArgumentError, 'a selected outcome needs an option_id' if type == :selected && option_id.nil?

            super(type: type, option_id: option_id&.to_s)
          end

          # @return [PermissionOutcome]
          def self.selected(id) = new(type: :selected, option_id: id)

          # @return [PermissionOutcome]
          def self.cancelled = new(type: :cancelled)

          # @return [PermissionOutcome]
          def self.from_h(hash)
            hash = Wire.hash(hash, 'permission outcome')
            new(type: hash.fetch('type'), option_id: hash['option_id'])
          end

          def cancelled? = type == :cancelled

          # ACP's +RequestPermissionResponse+.
          #
          # @return [Hash]
          def to_wire
            return { 'outcome' => { 'outcome' => 'cancelled' } } if cancelled?

            { 'outcome' => { 'outcome' => 'selected', 'optionId' => option_id } }
          end

          # @return [Hash]
          def to_h = cancelled? ? { 'type' => 'cancelled' } : { 'type' => 'selected', 'option_id' => option_id }
        end

        # One permission request and how it was answered: the approval log
        # of an ACP run, in {RunOutcome#approvals}. +asked+ is false when a
        # grant from an earlier +allow_always+ answered, or the turn was
        # already ending. +failure+ is set when no offered option fit the
        # decision, which fails the run. Mirrors the Rust +PermissionRecord+
        # (+tests/golden/permission_record.json+).
        PermissionRecord = Data.define(:call_id, :tool, :options, :decision, :asked, :outcome, :failure) do
          def initialize(call_id:, tool:, options:, decision:, asked:, outcome:, failure: nil)
            super(call_id: call_id.to_s, tool: tool.to_s,
                  options: options.map { |o| o.is_a?(PermissionOption) ? o : PermissionOption.from_h(o) }.freeze,
                  decision: decision.is_a?(Cosmos::Llm::Decision) ? decision : Cosmos::Llm::Decision.from_h(decision),
                  asked: asked ? true : false,
                  outcome: outcome.is_a?(PermissionOutcome) ? outcome : PermissionOutcome.from_h(outcome),
                  failure: failure&.to_s)
          end

          # @return [PermissionRecord]
          def self.from_h(hash)
            h = Wire.hash(hash, 'permission record')
            new(call_id: h.fetch('call_id'), tool: h.fetch('tool'), options: h.fetch('options'),
                decision: h.fetch('decision'), asked: h.fetch('asked'), outcome: h.fetch('outcome'),
                failure: h['failure'])
          end

          alias_method :asked?, :asked

          # @return [Hash]
          def to_h
            hash = { 'call_id' => call_id, 'tool' => tool, 'options' => options.map(&:to_h),
                     'decision' => decision.to_h, 'asked' => asked, 'outcome' => outcome.to_h }
            hash['failure'] = failure if failure
            hash
          end
        end

        # The policy +:unattended+ installs when no approver is given: allow
        # every tool for the session, which {Acp.choose_option} turns into
        # the agent's "for this session", then "always", then "once" option.
        UNATTENDED_APPROVER = lambda do |request|
          Cosmos::Llm::Decision.allow_always(Cosmos::Llm::ApprovalScope.tool(request.tool))
        end

        module_function

        # The option to send for a decision, or nil when the agent offered
        # none that fits (the run then fails rather than guessing).
        #
        #   allow         allow_once
        #   allow_always  id SESSION_OPTION_ID, allow_always, allow_once
        #   deny          reject_once, reject_always
        #   abort         cancelled
        #
        # +allow+ never picks +allow_always+: that would grant more than was
        # decided.
        #
        # @param decision [Cosmos::Llm::Decision]
        # @param options [Array<PermissionOption>]
        # @return [PermissionOutcome, nil]
        # @example
        #   A = Cosmos::Llm::Backend::Acp
        #   options = [A::PermissionOption.new(option_id: 'yes', kind: :allow_once),
        #              A::PermissionOption.new(option_id: 'no', kind: :reject_once)]
        #   A.choose_option(Cosmos::Llm::Decision.deny('not now'), options).option_id # => "no"
        def choose_option(decision, options)
          by_kind = ->(*kinds) { kinds.lazy.filter_map { |k| options.find { |o| o.kind == k } }.first }
          pick = case decision.type
                 when :allow then by_kind.call(:allow_once)
                 when :allow_always
                   options.find { |o| o.option_id == SESSION_OPTION_ID } || by_kind.call(:allow_always, :allow_once)
                 when :deny then by_kind.call(:reject_once, :reject_always)
                 when :abort then return PermissionOutcome.cancelled
                 end
          pick && PermissionOutcome.selected(pick.option_id)
        end

        # Whether the provider-error pattern table calls an agent's error
        # message transient.
        #
        # @param message [String]
        # @return [Boolean]
        def transient?(message)
          rule = Cosmos::Llm::Failure.classify_text(message)
          rule ? TRANSIENT.include?(rule.category) : false
        end

        # JSON-RPC 2.0 messages, one per line, as ACP sends them over stdio.
        # @api private
        module Rpc
          # The method does not exist (or the client does not offer it).
          METHOD_NOT_FOUND = -32_601

          # A JSON-RPC error object.
          Error = Data.define(:code, :message) do
            def to_s = "#{message} (code #{code})"
          end

          module_function

          # Classifies one message.
          #
          # @return [Array] +[:response, id, result, error]+,
          #   +[:request, id, method, params]+, +[:notification, method, params]+
          #   or +[:other, value]+
          def parse(v)
            return [:other, v] unless v.is_a?(Hash)

            method = v['method'].is_a?(String) ? v['method'] : nil
            id = v['id']
            if method && !id.nil? then [:request, id, method, v['params']]
            elsif method then [:notification, method, v['params']]
            elsif !id.nil? then [:response, id, v['result'], error(v)]
            else [:other, v]
            end
          end

          # @api private
          def error(v)
            e = v['error']
            return nil unless v.key?('error')

            message = Normalize.str(e, 'message') || JSON.generate(e)
            Error.new(code: Normalize.int(e, 'code') || 0, message: message)
          end

          def request(id, method, params) = { 'jsonrpc' => '2.0', 'id' => id, 'method' => method, 'params' => params }

          def notification(method, params) = { 'jsonrpc' => '2.0', 'method' => method, 'params' => params }

          def response(id, result) = { 'jsonrpc' => '2.0', 'id' => id, 'result' => result }

          def error_response(id, code, message)
            { 'jsonrpc' => '2.0', 'id' => id, 'error' => { 'code' => code, 'message' => message } }
          end
        end
      end
    end
  end
end
