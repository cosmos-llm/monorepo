# frozen_string_literal: true

module Cosmos
  module Llm
    class ContextBudget
      # Keeps untrusted-content blocks whole across a {ContextBudget.truncate}
      # cut: the Ruby port of the Rust +untrusted::repair_cut+.
      #
      # A tool result that holds +UntrustedContent+ envelopes reaches the
      # model as keyed blocks (+cosmos-llm-tool+'s +Tool::Untrusted+):
      #
      #   <untrusted-content key="K" ref="1" source="...">
      #   ...
      #   </untrusted-content key="K">
      #
      # A cut through such a block would leave the truncation marker, and
      # whatever follows it, inside the block. So a block the head leaves
      # open is closed before the marker, and a block the tail starts inside
      # of is reopened after it, with +continued="true"+.
      #
      # The budget does not know the key, so it reads it from the text: the
      # key of the first opener that starts a line, provided its closer is in
      # the text too. Body lines cannot forge it, since the renderer puts
      # every real opener before the body it delimits and replaces the key
      # wherever a body repeats it.
      #
      # @api private
      module Envelopes
        # The block's tag name, as +Tool::Untrusted::TAG+.
        TAG = 'untrusted-content'

        # The first opener that starts a line, and its key.
        OPENER = /^<#{TAG} key="([^"\n]+)"/

        class << self
          # The key of the blocks in +text+, or nil when it has none.
          #
          # @param text [String]
          # @return [String, nil]
          def key_in(text)
            return nil unless text.include?("<#{TAG} key=")

            key = text[OPENER, 1]
            key if key && text.include?(closer(key))
          end

          # Characters a repair can add: a closer and a reopening opener
          # (none without a key).
          #
          # @param key [String, nil]
          # @return [Integer]
          def room(key) = key ? closer(key).length + reopener(key).length + 2 : 0

          # +head+ with a block it leaves open closed, and +tail+ with a
          # block it starts inside of reopened, as the Rust +repair_cut+.
          # Without a key both are returned as they are.
          #
          # @param key [String, nil]
          # @param head [String]
          # @param tail [String]
          # @return [Array(String, String)]
          def repair_cut(key, head, tail)
            key ? [close_head(key, head), reopen_tail(key, tail)] : [head, tail]
          end

          private

          def close_head(key, head)
            opened = head.rindex(opener(key))
            return head unless opened

            closed = head.rindex(closer(key))
            return head if closed && closed > opened

            head = "#{head}\n" unless head.empty? || head.end_with?("\n")
            "#{head}#{closer(key)}\n"
          end

          def reopen_tail(key, tail)
            closed = tail.index(closer(key))
            return tail unless closed

            opened = tail.index(opener(key))
            return tail if opened && opened < closed

            "#{reopener(key)}#{tail}"
          end

          def opener(key) = "<#{TAG} key=\"#{key}\""

          def closer(key) = "</#{TAG} key=\"#{key}\">"

          def reopener(key) = "#{opener(key)} continued=\"true\">\n"
        end
      end
    end
  end
end
