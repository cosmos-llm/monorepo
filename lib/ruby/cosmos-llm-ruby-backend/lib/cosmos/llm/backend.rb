# frozen_string_literal: true

require 'json'
require 'cosmos/llm'

require_relative 'backend/version'
require_relative 'backend/data_files'
require_relative 'backend/spec'
require_relative 'backend/policy'
require_relative 'backend/registry'
require_relative 'backend/probe'
require_relative 'backend/detect'
require_relative 'backend/mcp'
require_relative 'backend/launch'
require_relative 'backend/process'
require_relative 'backend/approvals'
require_relative 'backend/framer'
require_relative 'backend/jsonrpc'
require_relative 'backend/tool_names'
require_relative 'backend/partial_args'
require_relative 'backend/normalize'
require_relative 'backend/normalize/claude'
require_relative 'backend/normalize/codex'
require_relative 'backend/normalize/opencode'
require_relative 'backend/normalize/gemini'
require_relative 'backend/normalize/plain'
require_relative 'backend/normalize/acp'
require_relative 'backend/normalize/codex_app'
require_relative 'backend/normalize/pi'
require_relative 'backend/acp'
require_relative 'backend/acp/session'
require_relative 'backend/acp/server'
require_relative 'backend/driver'
require_relative 'backend/codex_app'
require_relative 'backend/pi_rpc'
require_relative 'backend/steer'
require_relative 'backend/run'
require_relative 'backend/verify'
require_relative 'backend/harness'
require_relative 'backend/resume'
require_relative 'backend/resume_run'
require_relative 'backend/host'
require_relative 'backend/host/acp_host'
require_relative 'backend/host/profile_host'

module Cosmos
  module Llm
    # Drive the coding-agent CLI a user already has (Claude Code, Codex,
    # OpenCode, Gemini CLI, any ACP agent) instead of running our own loop.
    # The Ruby half of the Rust crate +cosmos-llm-backend+ (lib/TODO/-1126,
    # -1127, -1128, -1129, -1130, -1131, -1132, -1133).
    #
    # Each CLI is a {BackendSpec}: plain data with no +run+ method. One
    # engine reads every spec the same way:
    #
    # - {Registry} holds specs by id, refuses duplicates, and loads user
    #   specs from JSON next to the built-ins (the Rust crate's
    #   +data/backends.json+, read through {DataFiles}).
    # - {Detector} finds each executable and probes its version, login
    #   state, optional flags and models, in parallel, with a timeout per
    #   probe. One hanging CLI never holds up the others.
    # - {Planner.plan} turns a spec, a {Detected} and a {Turn} into an
    #   {Invocation}: the exact command line, with the prompt on stdin when
    #   it is too big for the arguments.
    # - {BackendProcess.spawn} starts it.
    # - {Runner.run} plans, spawns and reads one turn. {JsonLines} splits
    #   stdout into frames, and one {Normalizer} per stream format turns
    #   them into AgentEvents (Hashes in the Rust serde shape), with tool
    #   names mapped by a {ToolNameMap} (the crate's +data/tool_names.json+).
    #   An +acp_json_rpc+ spec is driven by the ACP client ({Acp}), which
    #   routes the agent's permission requests to our approver.
    #   +codex_app_server+ and +pi_rpc+ specs are driven by their own
    #   protocol drivers ({CodexApp}, {PiRpc}), which share {Driver}'s
    #   watchdog and process-lifetime rules.
    # - {Resume.run} continues a backend's stored session only while
    #   {ResumeGuard} says it still matches the conversation, and reseeds a
    #   new one with the transcript when it does not, or when the backend
    #   rejects the resume ({ResumeFailure}).
    # - A {Mcp::ToolBundle} on the {Turn} (+tools:+) hands the backend MCP
    #   servers, lowered per backend by {Mcp.lower}; {Mcp::ToolServer}
    #   (+cosmos/llm/backend/tool_server+) serves our own tools to it, with
    #   every call going through our approver.
    # - A {SteerHandle} passed as +steer:+ pushes more user messages into a
    #   running turn, for a backend that keeps an input channel open
    #   ({BackendSpec#steering}).
    #
    # - {Host} is the reverse: it serves a Ruby agent to an editor (ACP) or
    #   to open-design (its JSONL profile).
    #
    # == Posture
    #
    # There is no TTY, so an interactive approval prompt would hang. Most
    # CLIs have a "don't ask" flag for that, and specs list them under an
    # +unattended+ condition. They are off by default: a {Turn} is
    # +:supervised+ unless the caller says otherwise, and a supervised turn
    # that uses tools is refused for a backend that cannot route approvals
    # back to our approval layer ({Approvals}).
    #
    # @example
    #   reg = Cosmos::Llm::Backend::Registry.builtin
    #   codex = reg['codex']
    #   found = Cosmos::Llm::Backend::Detected.assume('codex', '/usr/local/bin/codex')
    #   turn = Cosmos::Llm::Backend::Turn.new(prompt: 'make the tests pass', cwd: '/src/app')
    #   Cosmos::Llm::Backend.plan(codex, found, turn) # raises PostureRefused
    #   Cosmos::Llm::Backend.plan(codex, found, turn.with(posture: :unattended)).args
    #   # => ["exec", "--json", "--skip-git-repo-check", "--dangerously-bypass-approvals-and-sandbox"]
    module Backend
      # The Rust crate that owns the canonical data files and the shared
      # fixtures.
      RUST_CRATE_DIR = DataFiles::RUST_CRATE_DIR

      # See {Planner.plan}.
      #
      # @return [Invocation]
      def self.plan(spec, detected, turn, **) = Planner.plan(spec, detected, turn, **)

      # See {BackendProcess.spawn}.
      #
      # @return [BackendProcess]
      def self.spawn(invocation) = BackendProcess.spawn(invocation)

      # See {Runner.run}.
      #
      # @return [RunOutcome]
      def self.run(spec, detected, turn, **, &) = Runner.run(spec, detected, turn, **, &)

      # See {Resume.run}.
      #
      # @return [ResumeRun]
      def self.run_resumable(spec, detected, turn, conversation, record, **, &)
        Resume.run(spec, detected, turn, conversation, record, **, &)
      end
    end
  end
end
