# frozen_string_literal: true

require 'cosmos/llm/usage'

module Cosmos
  module Llm
    # Usage spent on a chat's behalf by something its tools ran: a
    # subagent's requests. A tool reports it with {.report}; the chat (or
    # +Tool::Loop+) running the tool collects it with {.charging} and adds
    # it to its own usage, tagged with the source ({Chat#inherited_usage}).
    #
    # Mirrors the Rust core keeping subagent usage in the parent's ledger
    # marked inherited (+cosmos-llm-agent-core+, +RunFinished.inherited_usage+):
    # {Chat#usage} includes it, as Rust's +usage+ does, and
    # {Chat#inherited_usage} says how much of it was the children's.
    #
    # The sink is fiber-local, so it reaches the tool (and whatever it
    # calls) without being passed along. Outside a chat, {.report} does
    # nothing.
    #
    # @example In a tool
    #   Cosmos::Llm::InheritedUsage.report(child.usage, source: 'research_agent')
    module InheritedUsage
      # Fiber-local key for the current sink.
      KEY = :cosmos_llm_inherited_usage
      private_constant :KEY

      class << self
        # Runs the block, then charges +chat+ with what was reported inside
        # it, even when the block raises or pauses.
        #
        # @param chat [#add_inherited_usage]
        # @return [Object] the block's value
        def charging(chat)
          previous = Thread.current[KEY]
          sink = Thread.current[KEY] = []
          yield
        ensure
          Thread.current[KEY] = previous
          sink&.each { |source, usage| chat.add_inherited_usage(usage, source: source) }
        end

        # Reports usage spent for the chat running the current tool.
        #
        # @param usage [Usage, Hash, nil] nil or empty is ignored
        # @param source [String, Symbol] who spent it (the subagent's name)
        # @return [nil]
        def report(usage, source:)
          usage = Usage.coerce(usage)
          sink = Thread.current[KEY]
          sink << [source.to_s, usage] if sink && usage && !usage.empty?
          nil
        end
      end
    end
  end
end
