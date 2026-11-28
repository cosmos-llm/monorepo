# frozen_string_literal: true

require 'cosmos/llm'

module Cosmos
  module Llm
    module Tool
      # The run's output filters; see {Loop}.
      module Loop
        # What the run does when the model writes a line that would read as
        # another turn (+## user+, +## assistant+, +## system+); see
        # +Cosmos::Llm::Integrity::RoleSpoofGuard+. The Rust +RoleGuard+
        # names:
        #
        #   +:abort+  (the default) drop the line and the rest of the reply,
        #             do not run the reply's tool calls, and end the run with
        #             +:output_rejected+
        #   +:warn+   drop the line and the rest of the reply's text, and
        #             carry on: the reply's tool calls still run
        #   +:off+    no guard
        ROLE_GUARDS = %i[off warn abort].freeze

        # @api private
        # @param value [Symbol, String, nil] nil is +:abort+
        # @return [Symbol]
        def self.role_guard(value)
          guard = (value || :abort).to_sym
          return guard if ROLE_GUARDS.include?(guard)

          raise ArgumentError, "unknown role_guard #{value.inspect} (#{ROLE_GUARDS.join(', ')})"
        end

        # One reply's output filters: the role guard and, with a done
        # marker, the marker extractor. It filters the reply's chunks as
        # they stream (or its whole text when the turn did not stream),
        # keeps the visible text, the markers and the warning, and rebuilds
        # the reply from them.
        #
        # @api private
        class OutputFilter
          # @return [String] the visible text released so far
          attr_reader :text

          # @return [Array<Cosmos::Llm::Integrity::Marker>]
          attr_reader :markers

          # @return [Cosmos::Llm::Integrity::StreamWarning, nil]
          attr_reader :warning

          # @param guard [Symbol] one of {ROLE_GUARDS}
          # @param protocol [Cosmos::Llm::Integrity::MarkerProtocol, nil]
          # @return [OutputFilter, nil] nil when no filter is on
          def self.for(guard, protocol)
            filter = Cosmos::Llm::Integrity::StreamFilter.new
            filter.with_role_guard unless guard == :off
            filter.with_markers(protocol) if protocol
            filter.active? ? new(filter) : nil
          end

          def initialize(filter)
            @filter = filter
            @text = +''
            @markers = []
            @warning = nil
          end

          # @param chunk [Cosmos::Llm::StreamChunk]
          # @return [Cosmos::Llm::StreamChunk] the chunk, filtered
          def push(chunk) = keep(@filter.push(chunk))

          # @return [Cosmos::Llm::StreamChunk, nil] the held tail, once the
          #   stream has ended
          def finish
            chunk = @filter.finish
            chunk && keep(chunk)
          end

          # Filters a reply that did not stream.
          #
          # @param text [String]
          # @return [Array<Cosmos::Llm::StreamChunk>] what came out
          def whole(text)
            [push(Cosmos::Llm::StreamChunk.new(delta: text.to_s, finish_reason: 'stop')), finish].compact
          end

          # @return [Boolean] whether the role guard tripped
          def tripped? = !@warning.nil?

          # The reply as the filters let it through: its text blocks
          # replaced by the visible text, at the first text block's place;
          # with +text_only+ (an aborted reply), that text alone. Nil when
          # nothing would be left of a text-only reply.
          #
          # @param reply [Cosmos::Llm::Message]
          # @param text_only [Boolean]
          # @return [Cosmos::Llm::Message, nil]
          def rebuild(reply, text_only: false)
            block = @text.empty? ? [] : [Cosmos::Llm::Block::Text.new(text: @text)]
            return (@text.strip.empty? ? nil : reply.with(content: block)) if text_only

            reply.with(content: merged(reply.content, block))
          end

          # Whether +reply+ needs {#rebuild}: its text is not what the
          # filters let through.
          #
          # @param reply [Cosmos::Llm::Message]
          # @return [Boolean]
          def changed?(reply) = tripped? || reply.text.to_s != @text

          private

          def keep(chunk)
            @text << chunk.delta
            @markers.concat(chunk.markers)
            @warning ||= chunk.warning
            chunk
          end

          def merged(content, block)
            # Every block before the first text block stays where it was.
            first = content.index { |b| b.is_a?(Cosmos::Llm::Block::Text) }
            rest = content.grep_v(Cosmos::Llm::Block::Text)
            first ? rest.insert(first, *block) : rest
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
