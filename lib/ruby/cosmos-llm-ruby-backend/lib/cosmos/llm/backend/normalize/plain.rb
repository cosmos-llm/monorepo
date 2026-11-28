# frozen_string_literal: true

module Cosmos
  module Llm
    module Backend
      # Plain-text CLIs: everything on stdout is the reply. Mirrors the Rust
      # +normalize/plain.rs+. The runner hands them their output line by
      # line, newline included and nothing trimmed. The turn ends with the
      # stream; a clean exit is the only end marker.
      # @api private
      class PlainParser
        def frame(out, frame)
          out.text(frame.json? ? "#{Normalize.json(frame.value)}\n" : frame.value)
        end
      end
    end
  end
end
