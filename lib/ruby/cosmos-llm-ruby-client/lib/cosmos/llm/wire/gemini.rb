# frozen_string_literal: true

module Cosmos
  module Llm
    module Wire
      # Google Gemini +generateContent+: {Message} <-> wire JSON.
      #
      # - System messages become +systemInstruction+.
      # - +assistant+ is +model+; tool results go in a +user+ turn as
      #   +functionResponse+ parts, named after the function that was called
      #   (looked up from the matching tool call).
      # - Images, documents and audio become +inlineData+ (base64) or
      #   +fileData+ (URL or uploaded file).
      # - Thinking is dropped. Replaying Gemini thought signatures is not
      #   handled yet.
      module Gemini
        PROVIDER = 'google'

        # Renders the request fields for a conversation.
        #
        # @param messages [Array<Message, Hash>]
        # @param model [String, nil]
        # @return [Hash] +'contents'+, and +'systemInstruction'+ when there is one
        def self.render(messages, model: nil)
          msgs = Wire.prepare(messages, provider: PROVIDER, model: model)
          system_msgs, rest = msgs.partition { |m| m.role == :system }
          names = rest.flat_map(&:tool_calls).to_h { |c| [c.id, c.name] }
          out = { 'contents' => contents(rest, names) }
          unless system_msgs.empty?
            out['systemInstruction'] = { 'parts' => [{ 'text' => system_msgs.map(&:text).join("\n") }] }
          end
          out
        end

        # @api private
        def self.contents(messages, names)
          messages.each_with_object([]) do |msg, wire|
            parts = msg.content.filter_map { |b| part(b, names, msg.name) }
            next if parts.empty?

            role = msg.role == :assistant ? 'model' : 'user'
            prev = wire.last
            # Parallel function responses belong in one turn.
            if msg.tool_result? && prev && prev['role'] == 'user' &&
               prev['parts'].all? { |p| p.key?('functionResponse') }
              prev['parts'].concat(parts)
            else
              wire << { 'role' => role, 'parts' => parts }
            end
          end
        end

        # @api private
        def self.part(blk, names, fallback_name)
          case blk
          when Block::Text then blk.text.empty? ? nil : { 'text' => blk.text }
          when Block::Image then media(blk.source, blk.source.media_type)
          when Block::Document, Block::Audio then media(blk.source, blk.media_type)
          when Block::ToolUse then { 'functionCall' => { 'name' => blk.name, 'args' => blk.input } }
          when Block::ToolResult
            name = names[blk.tool_use_id] || fallback_name || blk.tool_use_id
            { 'functionResponse' => { 'name' => name, 'response' => { 'result' => blk.text } } }
          end
        end

        # @api private
        def self.media(src, media_type)
          case src.kind
          when :base64 then { 'inlineData' => { 'mimeType' => media_type, 'data' => src.data } }
          else
            data = { 'fileUri' => src.kind == :url ? src.url : src.file_id }
            data['mimeType'] = media_type if media_type
            { 'fileData' => data }
          end
        end

        # Parses a +generateContent+ response body into an assistant {Message}.
        #
        # Thought parts become thinking blocks (with +thoughtSignature+ as the
        # signature). Function calls get our own ids; Gemini's id, when it
        # sends one, is kept as +provider_id+.
        #
        # @param body [Hash] the parsed response
        # @return [Message]
        def self.parse(body)
          candidate = body.dig('candidates', 0) || {}
          origin = { provider: PROVIDER, model: body['modelVersion'] }
          content = (candidate.dig('content', 'parts') || []).filter_map do |p|
            next unless p.is_a?(Hash)

            if (fc = p['functionCall'])
              Block::ToolUse.new(name: fc['name'], input: fc['args'] || {}, provider_id: fc['id'])
            elsif p['thought'] && p['text']
              Block::Thinking.new(text: p['text'], signature: p['thoughtSignature'], origin: origin)
            elsif p['text']
              Block::Text.new(text: p['text'])
            end
          end
          Message.new(role: :assistant, content: content,
                      meta: { finish_reason: candidate['finishReason'], usage: body['usageMetadata'],
                              model: body['modelVersion'], provider: PROVIDER, raw: body }.compact)
        end
      end
    end
  end
end
