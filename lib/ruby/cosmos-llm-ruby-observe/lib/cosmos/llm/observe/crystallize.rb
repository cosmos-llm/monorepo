# frozen_string_literal: true

require 'json'

module Cosmos
  module Llm
    # Run crystallization. See {Cosmos::Llm::Observe}.
    module Observe
      # The source packet format version.
      SOURCE_PACKET_V = 1

      # Who wrote a packet message: the Rust +PacketRole+.
      PACKET_ROLES = %i[user assistant tool].freeze

      # One kept message, masked and capped; the Rust +PacketMessage+.
      PacketMessage = Data.define(:role, :text, :truncated) do
        def initialize(role:, text:, truncated: false)
          super(role: Observe.enum(role, PACKET_ROLES,
                                   'packet role'), text: text.to_s, truncated: truncated ? true : false)
        end

        # @param hash [Hash]
        # @return [PacketMessage]
        def self.from_h(hash)
          new(role: Observe.fetch(hash, :role), text: Observe.fetch(hash, :text),
              truncated: Observe.fetch(hash, :truncated) || false)
        end

        # @return [Hash] the serde shape; +truncated+ only when true
        def to_h = { 'role' => role.to_s, 'text' => text, 'truncated' => (true if truncated) }.compact
      end

      # What compression did; the Rust +Compression+. Tokens are estimated at
      # four characters a token. +preserved_source_id+ is the run whose trace
      # and transcript still hold the originals.
      Compression = Data.define(:before_tokens, :after_tokens, :dropped_messages, :preserved_source_id) do
        # @param hash [Hash]
        # @return [Compression]
        def self.from_h(hash) = new(**members.to_h { |m| [m, Observe.fetch(hash, m)] })

        # @return [Hash] the serde shape
        def to_h
          { 'before_tokens' => before_tokens, 'after_tokens' => after_tokens, 'dropped_messages' => dropped_messages,
            'preserved_source_id' => preserved_source_id }
        end
      end

      # Caps for {SourcePacket.from_messages}: open-design's last 8 messages
      # at 2000 characters each by default. The Rust +CrystallizeCaps+.
      CrystallizeCaps = Data.define(:max_messages, :max_chars) do
        def initialize(max_messages: 8, max_chars: 2000)
          super(max_messages: Integer(max_messages), max_chars: Integer(max_chars))
        end

        # @return [Hash] the serde shape
        def to_h = { 'max_messages' => max_messages, 'max_chars' => max_chars }
      end

      # A run, compressed for a proposal pipeline; the Rust +SourcePacket+.
      #
      # A proposal pipeline reads a packet to suggest a memory entry, a skill
      # draft, or a demo set: the prompt, a summary, and the last few
      # messages, each capped ({CrystallizeCaps}). Truncation keeps the head
      # of each message. Every string is masked with {Redactor#mask}.
      # Compression is lossy, so the packet records it in {Compression}.
      #
      # @example
      #   messages = Array.new(40) { |i| [:user, "message #{i} #{'x' * 3000}"] }
      #   p = Cosmos::Llm::Observe::SourcePacket.from_messages('run-1', messages, prompt: 'Fix it')
      #   p.messages.length                    # => 8
      #   p.messages.first.text[0, 11]         # => "message 32 "
      #   p.compression.dropped_messages       # => 32
      SourcePacket = Data.define(:v, :id, :run_id, :prompt, :summary, :messages, :compression) do
        def initialize(id:, run_id:, messages:, compression:, v: SOURCE_PACKET_V, prompt: nil, summary: nil) # rubocop:disable Naming/MethodParameterName
          messages = messages.map { |m| m.is_a?(PacketMessage) ? m : PacketMessage.from_h(m) }.freeze
          compression = Compression.from_h(compression) if compression.is_a?(Hash)
          super(v: Integer(v), id: id.to_s, run_id: run_id.to_s, prompt: prompt, summary: summary, messages: messages,
                compression: compression)
        end

        # Builds a packet from a run's messages, oldest first.
        #
        # @param run_id [String]
        # @param messages [Array<Array(Symbol, String)>] role and text pairs
        # @param prompt [String, nil] the prompt that started the run
        # @param summary [String, nil]
        # @param caps [CrystallizeCaps]
        # @param redactor [Redactor]
        # @return [SourcePacket]
        def self.from_messages(run_id, messages, prompt: nil, summary: nil, caps: CrystallizeCaps.new,
                               redactor: Redactor.builtin)
          mask = ->(text) { redactor.mask(text.to_s).first }
          run_id = mask.call(run_id)
          prompt = prompt&.then(&mask)
          summary = summary&.then(&mask)
          masked = messages.map { |role, text| [role, mask.call(text)] }
          before = tokens(prompt) + tokens(summary) + masked.sum { |_, t| tokens(t) }

          start = [masked.length - caps.max_messages, 0].max
          kept = masked[start..].map do |role, text|
            head, cut = head(text, caps.max_chars)
            PacketMessage.new(role: role, text: head, truncated: cut)
          end
          prompt &&= head(prompt, caps.max_chars).first
          summary &&= head(summary, caps.max_chars).first
          after = tokens(prompt) + tokens(summary) + kept.sum { |m| tokens(m.text) }

          # Keys sorted, as the Rust crate's serde_json map writes them.
          content = JSON.generate({ 'messages' => kept.map(&:to_h), 'prompt' => prompt, 'summary' => summary })
          new(id: Observe.event_id('packet', 'source_packet', "#{run_id}/#{content}"), run_id: run_id, prompt: prompt,
              summary: summary, messages: kept,
              compression: Compression.new(before_tokens: before, after_tokens: after, dropped_messages: start,
                                           preserved_source_id: run_id))
        end

        # @param hash [Hash]
        # @return [SourcePacket]
        def self.from_h(hash)
          h = Observe.plain_json(hash)
          new(v: h.fetch('v', SOURCE_PACKET_V), id: h.fetch('id'), run_id: h.fetch('run_id'), prompt: h['prompt'],
              summary: h['summary'], messages: h.fetch('messages'), compression: h.fetch('compression'))
        end

        # @api private
        def self.tokens(text) = text.nil? ? 0 : (text.length + 3) / 4

        # @api private
        # @return [Array(String, Boolean)] the first +max+ characters, and whether anything was cut
        def self.head(text, max) = text.length > max ? [text[0, max], true] : [text, false]

        # @return [Hash] the serde shape
        def to_h
          { 'v' => v, 'id' => id, 'run_id' => run_id, 'prompt' => prompt, 'summary' => summary,
            'messages' => messages.map(&:to_h), 'compression' => compression.to_h }.compact
        end

        def to_json(*) = to_h.to_json(*)
      end

      # Crystallizes finished runs.
      module Crystallize
        # A packet from a run's events (the Rust +AgentEvent+ serde shape),
        # or nil unless the run ended with a successful +run_verdict+: only
        # a run that worked is worth learning from. The messages are the
        # run's {Transcript} lines (user, text, tool call and tool result;
        # reasoning is left out), so tool payloads follow +policy+; the
        # summary is the last text block. The Rust +crystallize::from_run+.
        #
        # @param run_id [String]
        # @param prompt [String, nil]
        # @param events [Array<Hash>]
        # @param redactor [Redactor]
        # @param policy [PayloadPolicy]
        # @param caps [CrystallizeCaps]
        # @return [SourcePacket, nil]
        def self.from_run(run_id, prompt, events, redactor: Redactor.builtin, policy: PayloadPolicy.builtin,
                          caps: CrystallizeCaps.new)
          events = events.map { |e| Observe.plain_json(e) }
          verdict = events.reverse.find { |e| e['type'] == 'run_verdict' }
          return nil unless verdict && Observe.outcome_of(verdict['verdict']) == :success

          transcript = Transcript.new(redactor: AgentEventRedactor.new(redactor: redactor, policy: policy))
          events.each { |e| transcript.push(e) }
          messages = transcript.lines.filter_map { |line| message_of(line) }
          summary = messages.reverse.find { |role, _| role == :assistant }&.last
          SourcePacket.from_messages(run_id, messages, prompt: prompt, summary: summary, caps: caps,
                                                       redactor: redactor)
        end

        # @api private
        def self.message_of(line)
          case line['type']
          when 'user' then [:user, line['text']]
          when 'text' then [:assistant, line['text']]
          when 'tool_call' then [:tool, "call #{line['name']} #{JSON.generate(line['input'])}"]
          when 'tool_result' then [:tool, result_text(line['result'])]
          end
        end

        # @api private
        def self.result_text(result)
          return result.to_s unless result.is_a?(Hash)

          Array(result['content']).filter_map { |b| b['text'] if b.is_a?(Hash) && b['type'] == 'text' }.join
        end
      end
    end
  end
end
