# frozen_string_literal: true

require 'json'

module Cosmos
  module Llm
    module Backend
      # One unit of backend output: a parsed JSON value (+:json+), or a line
      # that is not JSON (+:text+): log noise from a JSON backend, or the
      # output itself from a plain-text one.
      Frame = Data.define(:kind, :value) do
        # @return [Frame]
        def self.json(value) = new(kind: :json, value: value)

        # @return [Frame]
        def self.text(line) = new(kind: :text, value: line)

        def json? = kind == :json
      end

      # Whether a string is a JSON text, a proper prefix of one, or neither.
      # Stands in for serde's "EOF while parsing" distinction, which Ruby's
      # parser does not expose.
      # @api private
      module JsonPrefix
        WS = [' ', "\t", "\n", "\r"].freeze
        ESCAPES = ['"', '\\', '/', 'b', 'f', 'n', 'r', 't'].freeze
        LITERALS = { 't' => 'true', 'f' => 'false', 'n' => 'null' }.freeze

        module_function

        # @param text [String]
        # @return [Array(Symbol, Object)] +[:complete, value]+, +[:incomplete, nil]+ or +[:invalid, nil]+
        def parse(text)
          [:complete, JSON.parse(text)]
        rescue JSON::ParserError
          [incomplete?(text) ? :incomplete : :invalid, nil]
        end

        # Whether +s+ ends before a JSON value is complete, with no error on
        # the way.
        def incomplete?(s)
          stack = []
          state = :value
          i = 0
          while i < s.length
            c = s[i]
            if WS.include?(c)
              i += 1
              next
            end
            state, i = step(s, i, c, state, stack)
            return state == :eof if %i[eof invalid].include?(state)
          end
          state != :done
        end

        # One token. Returns the next state and position, or +:eof+ /
        # +:invalid+.
        def step(s, i, c, state, stack)
          case state
          when :value, :value_or_end
            return close(stack, i) if state == :value_or_end && c == ']'

            value(s, i, c, stack)
          when :key_or_end, :key
            return close(stack, i) if state == :key_or_end && c == '}'
            return [:invalid, i] unless c == '"'

            j = string(s, i)
            j.is_a?(Integer) ? [:colon, j] : [j, i]
          when :colon then c == ':' ? [:value, i + 1] : [:invalid, i]
          when :comma_or_end then comma_or_end(c, i, stack)
          else [:invalid, i]
          end
        end

        def value(s, i, c, stack)
          case c
          when '{'
            stack << :obj
            [:key_or_end, i + 1]
          when '['
            stack << :arr
            [:value_or_end, i + 1]
          else
            j = scalar(s, i, c)
            j.is_a?(Integer) ? [after(stack), j] : [j, i]
          end
        end

        def scalar(s, i, c)
          if c == '"' then string(s, i)
          elsif c == '-' || digit?(c) then number(s, i)
          elsif LITERALS.key?(c) then literal(s, i, LITERALS[c])
          else :invalid
          end
        end

        def comma_or_end(c, i, stack)
          top = stack.last
          return [top == :obj ? :key : :value, i + 1] if c == ','
          return close(stack, i) if (c == '}' && top == :obj) || (c == ']' && top == :arr)

          [:invalid, i]
        end

        def close(stack, i)
          stack.pop
          [after(stack), i + 1]
        end

        def after(stack) = stack.empty? ? :done : :comma_or_end

        # @return [Integer, Symbol] the index after the closing quote, or +:eof+ / +:invalid+
        def string(s, i)
          j = i + 1
          loop do
            return :eof if j >= s.length

            c = s[j]
            return j + 1 if c == '"'

            if c == '\\'
              j = escape(s, j)
              return j if j.is_a?(Symbol)
            elsif c.ord < 0x20
              return :invalid
            else
              j += 1
            end
          end
        end

        def escape(s, j)
          e = s[j + 1]
          return :eof if e.nil?
          return j + 2 if ESCAPES.include?(e)
          return :invalid unless e == 'u'

          4.times do |k|
            h = s[j + 2 + k]
            return :eof if h.nil?
            return :invalid unless h.match?(/\h/)
          end
          j + 6
        end

        # @return [Integer, Symbol]
        def number(s, i)
          j = i
          j += 1 if s[j] == '-'
          return :eof if j >= s.length

          if s[j] == '0' then j += 1
          elsif digit?(s[j]) then j = digits(s, j)
          else return :invalid
          end
          j = fraction_or_exponent(s, j, '.', [])
          return j if j.is_a?(Symbol)

          fraction_or_exponent(s, j, %w[e E], %w[+ -])
        end

        # Reads an optional +.123+ or +e-12+ part.
        def fraction_or_exponent(s, j, marks, signs)
          return j unless Array(marks).include?(s[j])

          j += 1
          j += 1 if signs.include?(s[j])
          return :eof if j >= s.length
          return :invalid unless digit?(s[j])

          digits(s, j)
        end

        def digits(s, j)
          j += 1 while digit?(s[j])
          j
        end

        def digit?(c) = !c.nil? && c.between?('0', '9')

        def literal(s, i, word)
          rest = s[i, word.length]
          return i + word.length if rest == word
          return :eof if word.start_with?(rest) && i + rest.length == s.length

          :invalid
        end
      end

      # Most lines held while reassembling one frame.
      MAX_PENDING_LINES = 256
      # Most bytes held while reassembling one frame.
      MAX_PENDING_BYTES = 128_000

      # A streaming JSON-lines framer. Mirrors the Rust +JsonLines+.
      #
      # Feed it raw bytes; it splits on newlines, so a multi-byte character
      # split across reads is decoded whole. Agents print one JSON value per
      # line, but some bridges pretty-print a frame across several lines;
      # those are reassembled, within {MAX_PENDING_LINES} and
      # {MAX_PENDING_BYTES}. If the reassembly fails (the lines turn out not
      # to be one value, or outgrow the bounds), every absorbed line is
      # replayed on its own, so a line that is a complete frame by itself is
      # never lost.
      #
      # @example
      #   f = Cosmos::Llm::Backend::JsonLines.new
      #   f.push('{"type":')                     # => []
      #   f.push(" \"a\"}\nnot json\n").map(&:value) # => [{"type"=>"a"}, "not json"]
      class JsonLines
        def initialize
          @partial = String.new(encoding: Encoding::BINARY)
          @pending = []
        end

        # Feeds bytes and returns the frames they completed.
        #
        # @param bytes [String]
        # @return [Array<Frame>]
        def push(bytes)
          out = []
          @partial << bytes.b
          while (pos = @partial.index("\n"))
            line = @partial.slice!(0, pos + 1)
            line(Probe.lossy(line.delete_suffix("\n")), out)
          end
          out
        end

        # Ends the stream: handles a last line without a newline, and settles
        # any frame still being reassembled.
        #
        # @return [Array<Frame>]
        def finish
          out = []
          unless @partial.empty?
            rest = @partial
            @partial = String.new(encoding: Encoding::BINARY)
            line(Probe.lossy(rest), out)
          end
          unless @pending.empty?
            state, value = JsonPrefix.parse(@pending.join("\n"))
            if state == :complete
              @pending.clear
              out << Frame.json(value)
            else
              replay(out)
            end
          end
          out
        end

        private

        def line(line, out)
          trimmed = line.strip
          return if trimmed.empty?
          return if !@pending.empty? && absorbed?(trimmed, out)

          state, value = JsonPrefix.parse(trimmed)
          if state == :complete
            out << Frame.json(value)
          elsif state == :incomplete && (trimmed.start_with?('{') || trimmed.start_with?('['))
            @pending << trimmed
          else
            out << Frame.text(trimmed)
          end
        end

        # True when the line was absorbed into the pending frame.
        def absorbed?(trimmed, out)
          candidate = "#{@pending.join("\n")}\n#{trimmed}"
          state, value = JsonPrefix.parse(candidate)
          if state == :complete
            @pending.clear
            out << Frame.json(value)
            return true
          end
          if state == :incomplete && candidate.bytesize <= MAX_PENDING_BYTES && @pending.size < MAX_PENDING_LINES
            @pending << trimmed
            return true
          end
          # The new line starts fresh.
          replay(out)
          false
        end

        # Settles every absorbed line on its own. Settled lines do not start
        # a new reassembly.
        def replay(out)
          absorbed = @pending
          @pending = []
          absorbed.each do |l|
            state, value = JsonPrefix.parse(l)
            out << (state == :complete ? Frame.json(value) : Frame.text(l))
          end
        end
      end
    end
  end
end
