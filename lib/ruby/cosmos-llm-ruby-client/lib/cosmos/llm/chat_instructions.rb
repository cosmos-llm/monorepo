# frozen_string_literal: true

module Cosmos
  module Llm
    # The system prompt a {Chat} sends: its instructions, then any extra
    # instructions added for this process only (a skill index, say).
    # Included into {Chat}; it reads +settings+, +messages+ and
    # +@extra_instructions+.
    module ChatInstructions
      # Adds text to the system prompt of every request, after the
      # instructions, under +key+. Unlike {#with_instructions} it is not
      # data: it stays on the chat object, out of {#state}, {#to_h} and
      # {#messages}, so what it lists (a skill index, say) is worked out
      # again by whoever restores the chat instead of being saved stale.
      # A callable is called on each request.
      #
      # @param key [Symbol, String] replaces an earlier addition under it
      # @param text [String, #call, nil] nil removes it
      # @return [self]
      # @example
      #   chat.with_extra_instructions(:skills, skills.lower.map(&:rendered).join("\n\n"))
      def with_extra_instructions(key, text = nil, &block)
        text = block if block
        text.nil? ? @extra_instructions.delete(key.to_sym) : @extra_instructions[key.to_sym] = text
        self
      end

      # The system prompt the next request sends: the instructions, then
      # each {#with_extra_instructions} addition, separated by blank lines.
      #
      # @return [String, nil] nil when there is none
      def system_prompt(chat_settings = settings)
        extras = @extra_instructions.values.map { |t| t.respond_to?(:call) ? t.call : t }
        parts = [chat_settings.instructions, *extras].compact.map(&:to_s).reject(&:empty?)
        parts.empty? ? nil : parts.join("\n\n")
      end

      private

      # The history after the {#system_prompt}, as a leading system message.
      #
      # @param chat_settings [ChatSettings] the settings to build for; a
      #   fallback passes its own copy
      # @param history [Array<Message>] the messages to send (the context
      #   budget's fitted copy, else {#messages})
      def request_history(chat_settings = settings, history = messages)
        prompt = system_prompt(chat_settings)
        prompt ? [Message.system(prompt), *history] : history
      end
    end
  end
end
