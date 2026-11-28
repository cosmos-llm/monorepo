# frozen_string_literal: true

require 'json'

module Cosmos
  module Llm
    module Backend
      # Being driven: let an editor or an agent host drive a Ruby agent as
      # one of *its* backends (lib/TODO/-1133). The reverse of the rest of
      # this gem, and the Ruby counterpart of agent-core's +host+ module and
      # +exec --protocol acp|dsh-profile+.
      #
      # - {AcpHost} serves the Agent Client Protocol, which editors speak:
      #   +session/prompt+ runs a prompt, our events go out as
      #   +session/update+s ({Acp::Server::UpdateEncoder}), +session/cancel+
      #   cancels it, and approvals and questions (confirmations and choices)
      #   become +session/request_permission+s answered by the editor.
      # - {ProfileHost} serves open-design's versioned JSONL agent-host
      #   profile: +execute+ and +cancel+ in; +ready+, +session+, +text+,
      #   +thinking+, +tool_call+, +tool_result+, +usage+ and +result+ out.
      #
      # Ruby has no agent-core, so both drive an *agent*: anything that
      # answers +call(request)+ with a session for a {HostRequest}. The
      # gem's own is {LoopAgent} (+cosmos/llm/backend/host/loop_agent+),
      # over +Cosmos::Llm::Tool::Loop+. A session answers:
      #
      # - +id+ and +model+ (Strings);
      # - +history+: the +Cosmos::Llm::Message+s so far, replayed on
      #   +session/load+;
      # - +prompt(blocks, events:, approver:, ask:, cancel:)+, which runs one
      #   prompt (+Cosmos::Llm::Block+s) to its end and returns a {Finish}.
      #   It writes AgentEvents (Rust serde-shaped Hashes) to +events+
      #   (+#<<+), asks +approver+ (+#call(ApprovalRequest) -> Decision+)
      #   and +ask+ (+#call(HumanInputRequest) -> UserAnswer+), which block
      #   until the host has an answer, and stops when +cancel+ (a
      #   +Cosmos::Llm::CancelToken+) fires;
      # - optionally +model=+ (+session/set_model+) and +close+.
      #
      # A factory raises {NoSuchSession} for a +resume+ it does not know.
      #
      # {.serve} wires either server to stdio; +exe/cosmos-llm-host+ does
      # that from the command line.
      module Host
        # The profile's version (+v+ on every line).
        PROFILE_VERSION = 1
        # The runtime name the profile's identity frames carry.
        OPEN_DESIGN_RUNTIME = 'open-design'
        # The protocols this module serves.
        PROTOCOLS = %i[acp dsh_profile].freeze
        # What an approval answers when the host cannot be asked.
        NON_INTERACTIVE_DENIAL = 'This run is non-interactive, so a call that needs approval was denied.'

        # The agent does not know the session to resume.
        class NoSuchSession < StandardError; end

        # What a host asked a session to be started with: the working
        # directory, a session to resume, the model (and its provider), the
        # reasoning effort, and the host's MCP servers in its own wire form.
        # Mirrors agent-core's +HostRequest+ (+tests/golden/host_requests.json+).
        HostRequest = Data.define(:cwd, :resume, :model, :provider, :reasoning_effort, :mcp_servers) do
          def initialize(cwd:, resume: nil, model: nil, provider: nil, reasoning_effort: nil, mcp_servers: [])
            super(cwd: cwd.to_s, resume: resume&.to_s, model: model&.to_s, provider: provider&.to_s,
                  reasoning_effort: reasoning_effort&.to_s, mcp_servers: JSON.parse(JSON.generate(mcp_servers)).freeze)
          end

          # @return [HostRequest]
          def self.from_h(hash)
            h = Wire.hash(hash, 'host request')
            new(cwd: h.fetch('cwd'), resume: h['resume'], model: h['model'], provider: h['provider'],
                reasoning_effort: h['reasoning_effort'], mcp_servers: h['mcp_servers'] || [])
          end

          # @return [Hash]
          def to_h
            hash = { 'cwd' => cwd }
            %w[resume model provider reasoning_effort].each { |k| hash[k] = public_send(k) if public_send(k) }
            hash['mcp_servers'] = mcp_servers unless mcp_servers.empty?
            hash
          end
        end

        # How one prompt ended: the loop's stop +reason+ (+:finished+,
        # +:steps+, +:interrupted+, ...; nil when the run failed, with
        # +error+), the run's +usage+ as +TokenUsage+ counters when the
        # runner did not send +usage+ events, and the final +text+.
        Finish = Data.define(:reason, :usage, :error, :text) do
          def initialize(reason:, usage: nil, error: nil, text: nil)
            super(reason: reason&.to_sym, usage: usage, error: error&.to_s, text: text&.to_s)
          end

          def failed? = reason.nil?
        end

        # A line from the host to the agent in the JSONL profile. Mirrors
        # agent-core's +ProfileCommand+ (+tests/golden/profile_commands.json+):
        #
        # - +execute+: +request_id+, +cwd+, +prompt+, +resume_session_id+,
        #   +model+ (+{"provider", "id"}+), +reasoning_effort+, +mcp_servers+;
        # - +cancel+: +request_id+;
        # - +probe+ (an addition of agent-core's).
        ProfileCommand = Data.define(:type, :request_id, :cwd, :prompt, :resume_session_id, :model,
                                     :reasoning_effort, :mcp_servers) do
          def initialize(type:, request_id: nil, cwd: nil, prompt: nil, resume_session_id: nil, model: nil,
                         reasoning_effort: nil, mcp_servers: [])
            type = Wire.enum(type, %i[execute cancel probe], 'profile command')
            need = { execute: %w[request_id cwd prompt], cancel: %w[request_id], probe: [] }.fetch(type)
            given = { 'request_id' => request_id, 'cwd' => cwd, 'prompt' => prompt }
            missing = need.find { |k| !given[k].is_a?(String) }
            raise ArgumentError, "#{type} needs #{missing}" if missing
            if model && !(model.is_a?(Hash) && model['provider'].is_a?(String) && model['id'].is_a?(String))
              raise ArgumentError, 'model needs provider and id'
            end

            super(type: type, request_id: request_id, cwd: cwd, prompt: prompt, resume_session_id: resume_session_id,
                  model: model&.slice('provider', 'id')&.freeze, reasoning_effort: reasoning_effort,
                  mcp_servers: Array(mcp_servers).freeze)
          end

          # Reads one line's object; +v+ must be {PROFILE_VERSION}.
          #
          # @return [ProfileCommand]
          # @raise [ArgumentError] for anything that is not a valid command
          def self.from_h(hash)
            h = Wire.hash(hash, 'profile command')
            raise ArgumentError, "profile version #{h['v'].inspect}" unless h['v'] == PROFILE_VERSION

            new(type: h['type'].to_s, request_id: h['request_id'], cwd: h['cwd'], prompt: h['prompt'],
                resume_session_id: h['resume_session_id'], model: h['model'],
                reasoning_effort: h['reasoning_effort'], mcp_servers: h['mcp_servers'] || [])
          end

          # @return [Hash]
          def to_h
            hash = { 'v' => PROFILE_VERSION, 'type' => type.to_s }
            case type
            when :execute
              hash.update('request_id' => request_id, 'cwd' => cwd, 'prompt' => prompt)
              hash['resume_session_id'] = resume_session_id if resume_session_id
              hash['model'] = model if model
              hash['reasoning_effort'] = reasoning_effort if reasoning_effort
              hash['mcp_servers'] = mcp_servers
            when :cancel then hash['request_id'] = request_id
            end
            hash
          end
        end

        # A line from the agent to the host in the JSONL profile: a +type+
        # and its fields. Mirrors agent-core's +ProfileFrame+
        # (+tests/golden/profile_frames.json+); {FRAME_FIELDS} lists each
        # type's required fields, and the optional ones are left out when nil.
        ProfileFrame = Data.define(:type, :fields) do
          def initialize(type:, fields: {})
            type = Wire.enum(type, ProfileFrame::FRAME_FIELDS.keys, 'profile frame')
            fields = fields.transform_keys(&:to_s).compact
            missing = ProfileFrame::FRAME_FIELDS.fetch(type) - fields.keys
            raise ArgumentError, "#{type} frame needs #{missing.join(', ')}" unless missing.empty?

            super(type: type, fields: JSON.parse(JSON.generate(fields)).freeze)
          end

          # @return [ProfileFrame]
          def self.from_h(hash)
            h = Wire.hash(hash, 'profile frame')
            raise ArgumentError, "profile version #{h['v'].inspect}" unless h['v'] == PROFILE_VERSION

            new(type: h['type'].to_s, fields: h.except('v', 'type'))
          end

          # The identity frame (+probe+ or +ready+).
          #
          # @return [ProfileFrame]
          def self.identity(type, plugin_version:, runtime: OPEN_DESIGN_RUNTIME, capabilities: nil)
            caps = capabilities || { 'session_resume' => true, 'session_cancel' => true, 'structured_events' => true }
            new(type: type, fields: { 'runtime' => runtime, 'protocol_version' => PROFILE_VERSION,
                                      'plugin_version' => plugin_version, 'capabilities' => caps })
          end

          def [](key) = fields[key.to_s]

          # @return [Hash]
          def to_h = { 'v' => PROFILE_VERSION, 'type' => type.to_s }.merge(fields)

          # @return [String] the line, without the newline
          def to_line = JSON.generate(to_h)
        end

        identity = %w[runtime protocol_version plugin_version capabilities]
        ProfileFrame::FRAME_FIELDS = {
          probe: identity, ready: identity, session: %w[request_id session_id resumed],
          text: %w[request_id content], thinking: %w[request_id content],
          tool_call: %w[request_id call_id name arguments],
          tool_result: %w[request_id call_id name output is_error],
          usage: %w[request_id provider model input_tokens output_tokens],
          result: %w[request_id status session_id resume_rejected], protocol_error: %w[code message]
        }.freeze

        module_function

        # Serves +protocol+ on +input+ and +output+ (stdio by default) until
        # the input closes.
        #
        # @param protocol [Symbol, String] +:acp+ or +:dsh_profile+ (+"dsh-profile"+)
        # @param agent [#call] the factory
        # @param options [Hash] the server's options
        # @return [nil]
        def serve(protocol, agent, input: $stdin, output: $stdout, **)
          case protocol.to_s.tr('-', '_').to_sym
          when :acp then AcpHost.new(agent, input: input, output: output, **).run
          when :dsh_profile then ProfileHost.new(agent, input: input, output: output, **).run
          else raise ArgumentError, "unknown protocol #{protocol.inspect} (acp, dsh-profile)"
          end
        end

        # The text of a message's text blocks.
        #
        # @api private
        def text_of(message) = message.content.grep(Cosmos::Llm::Block::Text).map(&:text).join

        # Writes JSON lines to an IO, one at a time, from any thread.
        # @api private
        class Writer
          def initialize(output)
            @output = output
            @lock = Mutex.new
          end

          def write(message)
            line = message.is_a?(String) ? message : JSON.generate(message)
            @lock.synchronize do
              @output.write("#{line}\n")
              @output.flush
            end
          rescue IOError, SystemCallError
            nil
          end
        end
      end
    end
  end
end
