# frozen_string_literal: true

module Cosmos
  module Llm
    module Backend
      # Reads fields out of a tool call's arguments while they still stream.
      # Mirrors the Rust +PartialArgsFieldExtractor+
      # (+cosmos-llm-rust-tool/src/partial_args.rs+).
      #
      # Models stream a call's JSON arguments in fragments split at arbitrary
      # points. A write's +file_path+ is usually the first key, so it is
      # complete after a few dozen bytes even when +content+ runs to tens of
      # kilobytes. The scanner reports such a field the moment its closing
      # quote arrives, so a UI can say "editing src/lib.rs..." long before
      # the call is ready.
      #
      # It scans each fragment once, keeps only the field values it watches,
      # and reports a value only when it is provably complete. It stays
      # silent when the closing quote never comes, when the key is nested or
      # holds a non-string, or when the arguments pass the scan budget
      # first. Silence is the designed outcome, never a guess.
      #
      # @example
      #   x = Cosmos::Llm::Backend::PartialArgsFieldExtractor.for_write_tool('Write')
      #   x.push('{"file_path": "src/li')                 # => []
      #   x.push('b.rs", "content": "fn main').first.value # => "src/lib.rs"
      class PartialArgsFieldExtractor
        # Tool names whose arguments name a file the call will write,
        # compared case-insensitively: ours, Claude Code's and Gemini CLI's.
        WRITE_TOOL_NAMES = %w[write edit multi_edit multiedit notebookedit write_file replace].freeze
        # Argument keys that hold a write's target path, most specific first.
        PATH_KEYS = %w[file_path notebook_path filePath path].freeze
        # Longest value kept; a longer one is abandoned.
        MAX_VALUE_CHARS = 4096
        # Longest key considered.
        MAX_KEY_CHARS = 64
        # Bytes scanned before giving up.
        SCAN_BUDGET_BYTES = 1 << 18
        # What a lone or broken surrogate decodes to.
        REPLACEMENT = "\u{FFFD}"
        # The single-character escapes and what they decode to.
        SIMPLE_ESCAPES = { 'n' => "\n", 't' => "\t", 'r' => "\r", 'b' => "\b", 'f' => "\f" }.freeze

        # A watched field whose value is complete.
        FieldHit = Data.define(:key, :value)

        # The target-path scanner for a write tool, or nil for a tool that
        # writes no file.
        #
        # @param name [String]
        # @return [PartialArgsFieldExtractor, nil]
        def self.for_write_tool(name)
          return nil unless WRITE_TOOL_NAMES.include?(name.to_s.downcase(:ascii))

          new(PATH_KEYS, first_only: true)
        end

        # @param keys [Array<String>] the fields to watch, each reported at most once
        # @param first_only [Boolean] stop after the first hit
        def initialize(keys, first_only: false)
          @keys = keys.map(&:to_s)
          @first_only = first_only
          @emitted = []
          @done = false
          @started = false
          @scanned = 0
          @depth = 0
          @in_string = false
          @escape = nil
          @high_surrogate = nil
          @role = :other
          @expect_key = false
          @current_key = nil
          @capturing = false
          @overflow = false
          @buf = +''
        end

        # Whether the scanner has stopped: the object closed, the budget ran
        # out, the input is not an object, or (with +first_only+) it hit.
        def done? = @done

        # Feeds the next fragment.
        #
        # @param fragment [String]
        # @return [Array<FieldHit>] the fields it completed
        def push(fragment)
          hits = []
          return hits if @done

          fragment.each_char do |c|
            @scanned += c.bytesize
            if @scanned > SCAN_BUDGET_BYTES
              @done = true
              break
            end
            @in_string ? string_char(c, hits) : structural(c)
            break if @done
          end
          hits
        end

        private

        def structural(c)
          unless @started
            return if c.match?(/\s/)

            @started = true
            return @done = true unless c == '{'
          end
          case c
          when '{', '['
            @depth += 1
            @expect_key = true if @depth == 1
          when '}', ']'
            @depth -= 1 if @depth.positive?
            @done = true if @depth.zero?
          when ':' then @expect_key = false if @depth == 1
          when ',' then @expect_key = true if @depth == 1
          when '"' then open_string
          end
        end

        def open_string
          @in_string = true
          @buf = +''
          @overflow = false
          @high_surrogate = nil
          @role = if @depth == 1 then @expect_key ? :key : :value
                  else :other
                  end
          @capturing = case @role
                       when :key then true
                       when :value then !@current_key.nil? && @keys.include?(@current_key) &&
                                        !@emitted.include?(@current_key)
                       else false
                       end
        end

        def string_char(c, hits)
          case @escape
          when :backslash then backslash(c)
          when Array then unicode_digit(c)
          else
            case c
            when '\\' then @escape = :backslash
            when '"' then end_string(hits)
            else put(c)
            end
          end
        end

        def backslash(c)
          @escape = nil
          return @escape = [0, 0] if c == 'u'

          put(SIMPLE_ESCAPES.fetch(c, c))
        end

        def unicode_digit(c)
          acc, digits = @escape
          unless c.match?(/\h/)
            # Malformed escape: give up on this value.
            @escape = nil
            @overflow = true
            return
          end
          acc = (acc * 16) + c.to_i(16)
          if digits < 3
            @escape = [acc, digits + 1]
            return
          end
          @escape = nil
          put_code_unit(acc)
        end

        def put_code_unit(unit)
          if (0xD800...0xDC00).cover?(unit)
            push_char(REPLACEMENT) if @high_surrogate
            @high_surrogate = unit
          elsif (0xDC00...0xE000).cover?(unit)
            high = @high_surrogate
            @high_surrogate = nil
            push_char(high ? [0x10000 + ((high - 0xD800) << 10) + (unit - 0xDC00)].pack('U') : REPLACEMENT)
          else
            put([unit].pack('U'))
          end
        end

        def put(c)
          if @high_surrogate
            @high_surrogate = nil
            push_char(REPLACEMENT)
          end
          push_char(c)
        end

        def push_char(c)
          return if !@capturing || @overflow

          limit = @role == :key ? MAX_KEY_CHARS : MAX_VALUE_CHARS
          if @buf.length >= limit
            @overflow = true
            @buf = +''
            return
          end
          @buf << c
        end

        def end_string(hits)
          @in_string = false
          if @high_surrogate
            @high_surrogate = nil
            push_char(REPLACEMENT)
          end
          case @role
          when :key then @current_key = @overflow ? nil : @buf
          when :value then emit(hits) if @capturing && !@overflow
          end
          @buf = +''
          @capturing = false
        end

        def emit(hits)
          key = @current_key.to_s
          @emitted << key
          hits << FieldHit.new(key: key, value: @buf)
          @done = true if @first_only
        end
      end
    end
  end
end
