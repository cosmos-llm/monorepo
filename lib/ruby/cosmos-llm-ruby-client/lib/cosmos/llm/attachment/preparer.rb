# frozen_string_literal: true

module Cosmos
  module Llm
    class Attachment
      # The pass that fits a request's attachments to the provider and
      # model it goes to, before the protocol renders it: messages in,
      # messages out.
      #
      # For each image, document or audio block, in messages and in tool
      # results:
      #
      # 1. It is kept when the protocol can carry it as it is
      #    ({Protocol.media_support} is +:native+) and the model registry
      #    does not say the model lacks that input ({ModelInfo#input_modalities};
      #    skipped for an unknown model and with +assume_model_exists+).
      #    A URL the provider fetches itself stays a URL.
      # 2. A URL the protocol cannot pass on (+:fetch+) is fetched by the
      #    client, under its egress policy, and sent inline.
      # 3. Otherwise the converters for its type run ({Converters}); text
      #    replaces it.
      # 4. Otherwise {UnsupportedAttachmentError} is raised. Nothing is
      #    dropped.
      #
      # @example
      #   Cosmos::Llm::Attachment::Preparer.new(protocol: Cosmos::Llm::Protocols::AnthropicMessages,
      #                                         provider: 'anthropic').call(messages)
      class Preparer
        # @param protocol [Class<Protocol>, Protocol]
        # @param provider [String, nil] slug, for errors
        # @param model [String, nil]
        # @param model_info [ModelInfo, nil] what the registry says about the model
        # @param fetcher [#call, nil] see {Fetcher}; nil means URLs are not fetched
        # @param converters [Hash{String => Array<#call>}, nil] defaults to
        #   the current configuration's +attachment_converters+
        def initialize(protocol:, provider: nil, model: nil, model_info: nil, fetcher: nil, converters: nil) # rubocop:disable Metrics/ParameterLists
          @protocol = protocol.is_a?(Class) ? protocol : protocol.class
          @provider = provider&.to_s
          @model = model
          @info = model_info
          @fetcher = fetcher
          @converters = converters || Cosmos::Llm.current_configuration.attachment_converters
        end

        # @param messages [Array<Message>]
        # @return [Array<Message>] the same objects where nothing changed
        def call(messages)
          messages.map do |msg|
            next msg unless msg.is_a?(Message)

            content = msg.content.map { |blk| block(blk) }
            content.each_with_index.all? { |b, i| b.equal?(msg.content[i]) } ? msg : msg.with(content: content)
          end
        end

        # Whether +block+ is an image, document or audio block.
        #
        # @return [Boolean]
        def self.media?(block)
          block.is_a?(Block::Image) || block.is_a?(Block::Document) || block.is_a?(Block::Audio)
        end

        # The registry modality a block needs, or nil when the registry
        # does not describe it.
        #
        # @return [String, nil]
        def self.modality(block)
          case block
          when Block::Image then 'image'
          when Block::Audio then 'audio'
          else MimeType.modality(block.media_type)
          end
        end

        # @return [String, nil] the block's MIME type
        def self.mime_type(block)
          block.respond_to?(:media_type) ? block.media_type : block.source.media_type
        end

        private

        def block(blk)
          return tool_result(blk) if blk.is_a?(Block::ToolResult)
          return blk unless Preparer.media?(blk)

          model_ok = model_takes?(blk)
          support = @protocol.media_support(blk)
          return blk if model_ok && support == :native

          if model_ok && support == :fetch && @fetcher && blk.source.kind == :url
            blk = inline(blk)
            return blk if @protocol.media_support(blk) == :native
          end
          convert(blk) || refuse(blk, model_ok, support)
        end

        def tool_result(blk)
          content = blk.content.map { |b| block(b) }
          content.each_with_index.all? { |b, i| b.equal?(blk.content[i]) } ? blk : blk.with(content: content)
        end

        def model_takes?(blk)
          inputs = @info&.input_modalities
          return true if inputs.nil? || inputs.empty?

          needed = Preparer.modality(blk)
          needed.nil? || inputs.include?(needed)
        end

        # The block with the URL's bytes in place of the URL.
        def inline(blk)
          fetched = @fetcher.call(blk.source.url)
          mime = Preparer.mime_type(blk) || fetched.mime_type
          name = (blk.filename if blk.respond_to?(:filename)) || fetched.filename
          out = Attachment.new(data: fetched.data, mime_type: mime, filename: name).to_block
          blk.respond_to?(:cache) && blk.cache && out.respond_to?(:cache) ? out.with(cache: blk.cache) : out
        end

        def convert(blk)
          attachment = Attachment.from_block(blk)
          return nil if attachment.file_id
          return nil if attachment.url && !(@fetcher && worth_fetching?(attachment))

          attachment = fetched(attachment) if attachment.url
          Converters.convert(@converters, attachment)
        end

        # A URL is fetched for conversion only when a converter may take
        # it: its type is unknown or text, or a converter other than the
        # shipped text one is registered for it.
        def worth_fetching?(attachment)
          type = attachment.mime_type
          return true if type.nil? || MimeType.text?(type)

          (Converters.for(@converters, type) - [Converters::TEXT]).any?
        end

        def fetched(attachment)
          got = @fetcher.call(attachment.url)
          got.with(mime_type: attachment.mime_type || got.mime_type, filename: attachment.filename || got.filename)
        end

        def refuse(blk, model_ok, support)
          reason =
            if !model_ok
              "the model registry lists its inputs as #{@info.input_modalities.join(', ')}"
            elsif support == :fetch
              'the provider cannot fetch this URL and the client has no fetcher; attach the bytes instead'
            else
              "#{@protocol.label} has no way to send it"
            end
          reason += ', and no attachment converter turned it into text'
          raise UnsupportedAttachmentError.new(Preparer.mime_type(blk), provider: @provider,
                                                                        model: model_ok ? nil : @model, reason: reason)
        end
      end
    end
  end
end
