# frozen_string_literal: true

require_relative 'errors'
require_relative 'events'
require_relative 'grammar'

module Cosmos
  module Llm
    module Predict
      # The streaming tagged-reply parser; see +predict/tagged.rb+.
      module Tagged
        # Parses a tagged reply as it streams, following a {Grammar}. The Ruby
        # half of the Rust +TaggedStreamParser+: the same events, warnings,
        # errors and byte offsets for the same input.
        #
        # Call {#feed} with each chunk, then {#finish}. Each returns the events
        # completed so far. After an error, every later call raises the same
        # error.
        #
        # The parser is a byte-level tokenizer over a rolling buffer. It
        # consumes as much of the buffer as it can decide on and holds back
        # only an unfinished token: a tag still missing its +>+, a +<+ that may
        # yet start a close tag or CDATA, or up to two +]+ that may start a
        # CDATA terminator. Every decision depends only on bytes already seen,
        # which is what makes the output independent of how the input is
        # chunked.
        #
        # ## Guarantees
        #
        # - **Chunking does not matter.** Feeding a reply in any split, down to
        #   one byte at a time, and splitting UTF-8 characters anywhere, yields
        #   the same events and the same error, at the same byte offsets.
        # - **Caps are UTF-8 bytes**, counted from a block's +<+ to its closing
        #   +>+, whether the block is complete or still arriving. CJK text and
        #   emoji cannot slip past a cap that a character count would allow.
        # - **Memory is bounded** by the caps: text outside every tag is
        #   dropped as it arrives, and only an unfinished tag token is held.
        # - **CDATA is opaque.** +<![CDATA[…]]>+ content is never searched for
        #   tags, so a payload holding +</ARTIFACT>+ cannot close its own
        #   artifact.
        #
        # ## What counts as an error
        #
        # Problems a consumer can live with are {ParserWarning}s in the event
        # stream: an unknown tag (skipped), a value out of range (clamped), a
        # duplicate block (skipped), stray text, a missing outermost close tag.
        # A strict parser raises {StrictError} for each instead. Structural
        # problems raise a {ParseError} and stop the parse: a tag where the
        # grammar does not allow it, a mismatched close tag, a block over its
        # byte cap, a required child that never came.
        #
        # @example
        #   grammar = Grammar.new(top: ['answer'], tags: [TagSpec.text('answer')])
        #   events = StreamParser.parse(grammar, 'Sure: <answer>4 < 5</answer>')
        #   events[1].text  # => "4 < 5"
        class StreamParser
          CDATA_OPEN = '<![CDATA['.b.freeze
          CDATA_CLOSE = ']]>'.b.freeze
          LT = '<'.b.freeze
          private_constant :CDATA_OPEN, :CDATA_CLOSE, :LT

          # Bytes Rust's +is_ascii_whitespace+ accepts.
          WHITESPACE = [0x20, 0x09, 0x0A, 0x0C, 0x0D].freeze
          private_constant :WHITESPACE

          INT_PATTERN = /\A[+-]?\d+\z/.freeze
          FLOAT_PATTERN = /\A[+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?\z/.freeze
          INT_RANGE = (-(2**63)..((2**63) - 1)).freeze
          private_constant :INT_PATTERN, :FLOAT_PATTERN, :INT_RANGE

          # One open tag. +spec+ is nil for a skipped block; +kind+ is
          # +:children+, +:text+, +:raw+ or +:skip+.
          Frame = Struct.new(:name, :spec, :kind, :start, :content_start, :cap, :attrs, :text, :cdata_span,
                             :counts) do
            def leaf?
              kind != :children
            end

            # The body, with whitespace dropped before the first CDATA section
            # and after the last one, so pretty-printing around a CDATA payload
            # does not leak into it.
            def trimmed_text
              return text if cdata_span.nil?

              first, last = cdata_span
              blank = ->(bytes) { bytes.each_byte.all? { |b| WHITESPACE.include?(b) } }
              from = blank.call(text.byteslice(0, first)) ? first : 0
              to = blank.call(text.byteslice(last..)) ? last : text.bytesize
              text.byteslice(from, to - from)
            end
          end
          private_constant :Frame

          # What a +<+ turns out to start: +:need_more+, +:literal+, +:cdata+,
          # +:close+ (+name+, +len+), +:open+ (+name+, +attrs+,
          # +self_closing+, +len+), or +:invalid+ (+at+, +message+).
          Token = Struct.new(:type, :name, :attrs, :self_closing, :len, :at, :message)
          private_constant :Token

          NEED_MORE = Token.new(:need_more).freeze
          LITERAL = Token.new(:literal).freeze
          CDATA = Token.new(:cdata).freeze
          private_constant :NEED_MORE, :LITERAL, :CDATA

          # Parses a complete reply.
          #
          # @param grammar [Grammar]
          # @param input [String]
          # @param strict [Boolean]
          # @return [Array<Open, Body, Close, Warning>]
          # @raise [ParseError]
          def self.parse(grammar, input, strict: false)
            parser = new(grammar, strict: strict)
            parser.feed(input) + parser.finish
          end

          # @return [Grammar] the grammar this parser follows
          attr_reader :grammar

          # A parser for +grammar+, soft unless +strict+.
          #
          # @param grammar [Grammar, Hash]
          # @param strict [Boolean] whether every warning raises {StrictError}
          # @raise [GrammarError] when the grammar fails {Grammar#validate!}
          def initialize(grammar, strict: false)
            grammar = Grammar.from_h(grammar) if grammar.is_a?(Hash)
            grammar.validate!
            @grammar = grammar
            @index = grammar.tags.each_with_index.to_h { |t, i| [t.name, i] }
            @strict = strict
            @buf = String.new(encoding: Encoding::BINARY)
            @base = 0
            @stack = []
            @top_counts = Hash.new(0)
            @closed = {}
            @cdata = nil
            @text_warned = false
            @events = []
            @failed = nil
            @finished = false
          end

          # Turns every warning into a {StrictError}.
          #
          # @return [self]
          def strict!
            @strict = true
            self
          end

          # @return [Boolean]
          def strict?
            @strict
          end

          # Feeds the next chunk, which may split a tag or a UTF-8 character
          # anywhere, and returns the events it completed.
          #
          # @param chunk [String]
          # @return [Array<Open, Body, Close, Warning>]
          # @raise [ParseError] the first structural error, or in strict mode
          #   the first warning. Events completed earlier in the same chunk are
          #   dropped with it.
          def feed(chunk)
            guard!
            buf = @buf
            buf << chunk.to_s.b
            begin
              used = run(buf)
            rescue ParseError => e
              fail!(e)
            end
            @buf = buf.byteslice(used..)
            @base += used
            take_events
          end

          # Ends the reply and returns the last events.
          #
          # An outermost +children+ tag left open is closed with an
          # +unclosed_tag+ warning, since truncated replies often lose only that.
          #
          # @return [Array<Open, Body, Close, Warning>]
          # @raise [MalformedError] when the reply ends inside a tag token, a
          #   CDATA section, or a nested block
          # @raise [MissingError] when a required top-level tag never appeared
          def finish
            guard!
            @finished = true
            begin
              finish_inner
            rescue ParseError => e
              fail!(e)
            end
            take_events
          end

          private

          def take_events
            events = @events
            @events = []
            events
          end

          def guard!
            raise @failed if @failed
            raise MalformedError.new('the parser has already finished', offset: @base + @buf.bytesize) if @finished
          end

          def fail!(error)
            @events = []
            @buf = String.new(encoding: Encoding::BINARY)
            @failed = error
            raise error
          end

          def finish_inner
            end_at = @base + @buf.bytesize
            unless @stack.empty?
              raise malformed('the reply ended inside a CDATA section', @cdata) if @cdata
              raise malformed('the reply ended inside a tag', @base) unless @buf.empty?
            end
            until @stack.empty?
              frame = @stack.last
              if @stack.length > 1 || frame.kind != :children
                raise malformed("<#{frame.name}> was never closed", frame.start)
              end

              warn('unclosed_tag', frame.name, "the reply ended before </#{frame.name}>", end_at)
              close_top(end_at)
            end
            @grammar.required_top.each do |name|
              raise MissingError.new(tag: name, offset: end_at) unless @top_counts.key?(name)
            end
          end

          # Consumes what it can of +buf+ and returns how many bytes it used.
          def run(buf)
            pos = 0
            len = buf.bytesize
            while pos < len
              at = @base + pos
              rest = len - pos

              if @cdata
                i = buf.index(CDATA_CLOSE, pos)
                if i
                  check_caps(@base + i + CDATA_CLOSE.bytesize, nil)
                  cdata_text(buf.byteslice(pos, i - pos), at)
                  @cdata = nil
                  pos = i + CDATA_CLOSE.bytesize
                  next
                end
                # Hold back a `]` or `]]` that may start the terminator.
                keep = 0
                keep += 1 while keep < 2 && keep < rest && buf.getbyte(len - 1 - keep) == 0x5D
                check_caps(at + rest, nil)
                cdata_text(buf.byteslice(pos, rest - keep), at)
                pos += rest - keep
                break
              end

              lt = buf.index(LT, pos)
              if lt.nil?
                check_caps(at + rest, nil)
                text(buf.byteslice(pos, rest), at)
                pos = len
                break
              end
              if lt > pos
                check_caps(@base + lt, nil)
                text(buf.byteslice(pos, lt - pos), at)
                pos = lt
                next
              end

              leaf = @stack.last&.then { |f| f.leaf? ? f : nil }
              token = leaf ? leaf_lt(buf, pos, leaf.name) : container_lt(buf, pos)
              at_top = @stack.empty?
              max_tag = @grammar.max_tag_bytes
              too_long = ->(n) { at_top && n > max_tag }
              case token.type
              when :need_more
                if too_long.call(rest)
                  pos += 1
                  next
                end
                check_caps(at + rest, at)
                break
              when :literal
                check_caps(at + 1, nil)
                text(LT, at)
                pos += 1
              when :cdata
                check_caps(at + CDATA_OPEN.bytesize, at)
                start_cdata(at)
                pos += CDATA_OPEN.bytesize
              when :invalid
                if at_top
                  pos += 1
                  next
                end
                check_caps(at + token.at + 1, at)
                raise malformed(token.message, at)
              when :close, :open
                if too_long.call(token.len)
                  pos += 1
                  next
                end
                check_caps(at + token.len, at)
                if token.type == :close
                  close_token(token.name, at)
                else
                  open_tag_token(token.name, token.attrs, token.self_closing, at, at + token.len)
                end
                pos += token.len
              end
            end
            pos
          end

          # Fails if any open block, or the token starting at +token_start+,
          # would extend to +end_at+ past its cap. Of several violations it
          # names the one whose cap is reached first, so the answer does not
          # depend on how much input arrived at once.
          def check_caps(end_at, token_start)
            worst = nil
            if token_start && !@stack.empty?
              limit = @grammar.max_tag_bytes
              if token_start + limit < end_at
                worst = [token_start + limit, OversizeError.new(tag: nil, limit: limit, offset: token_start)]
              end
            end
            @stack.reverse_each do |frame|
              next if frame.cap.nil?

              threshold = frame.start + frame.cap
              next unless threshold < end_at && (worst.nil? || threshold < worst[0])

              worst = [threshold, OversizeError.new(tag: frame.name, limit: frame.cap, offset: frame.start)]
            end
            raise worst[1] if worst
          end

          def warn(kind, tag, detail, offset)
            warning = ParserWarning.new(kind: kind, tag: tag, detail: detail, offset: offset)
            raise StrictError, warning if @strict

            @events << Warning.new(warning: warning)
          end

          # Text outside CDATA and outside any tag token.
          def text(bytes, at)
            frame = @stack.last
            return if frame.nil?

            case frame.kind
            when :text, :raw then frame.text << bytes
            when :children then stray_text(bytes, at)
            end
          end

          def cdata_text(bytes, at)
            frame = @stack.last
            return if frame.nil?

            case frame.kind
            when :text, :raw
              frame.text << bytes
              frame.cdata_span[1] = frame.text.bytesize if frame.cdata_span
            when :children then stray_text(bytes, at)
            end
          end

          def stray_text(bytes, at)
            return if @text_warned

            i = bytes.each_byte.find_index { |b| !WHITESPACE.include?(b) }
            return if i.nil?

            @text_warned = true
            name = @stack.last&.name || ''
            warn('unexpected_text', name, "text inside <#{name}>, which holds only tags, was dropped", at + i)
          end

          def start_cdata(at)
            @cdata = at
            frame = @stack.last
            return unless frame&.leaf?

            size = frame.text.bytesize
            frame.cdata_span ||= [size, size]
            frame.cdata_span[1] = size
          end

          def open_tag_token(name, raw_attrs, self_closing, at, end_at)
            @text_warned = false
            parent = @stack.last
            idx = @index[name]
            if idx.nil?
              # Markup in a preamble is just prose.
              return if parent.nil?

              warn('unknown_tag', name, "<#{name}> is not part of the format and was skipped", at)
              return skip(name, self_closing, @grammar.max_block_bytes, at, end_at)
            end

            allowed = if parent.nil? then @grammar.top.include?(name)
                      elsif parent.spec then @grammar.tags[parent.spec].children.include?(name)
                      else false
                      end
            unless allowed
              message = if parent then "<#{name}> is not allowed inside <#{parent.name}>"
                        else "<#{name}> appeared outside #{top_list}"
                        end
              raise malformed(message, at)
            end

            spec = @grammar.tags[idx]
            cap = spec.max_bytes || @grammar.max_block_bytes
            seen = counts.fetch(name, 0)
            if spec.max_count && seen >= spec.max_count
              place = parent ? "<#{parent.name}>" : 'the reply'
              warn('duplicate_tag', name, "another <#{name}> was skipped; #{place} allows #{spec.max_count}", at)
              return skip(name, self_closing, cap, at, end_at)
            end
            missing = spec.requires.find { |r| !@closed.key?(r) }
            raise malformed("<#{name}> appeared before any </#{missing}>", at) if missing

            attrs = typed_attrs(idx, raw_attrs, at)
            counts[name] = seen + 1
            kind = spec.body.to_sym
            @events << Open.new(tag: name, attrs: attrs, offset: at)
            @stack << new_frame(name, idx, kind, at, end_at, cap, attrs)
            check_caps(end_at, nil)
            close_top(at) if self_closing
          end

          def new_frame(name, spec, kind, start, content_start, cap, attrs)
            Frame.new(name, spec, kind, start, content_start, cap, attrs, String.new(encoding: Encoding::BINARY), nil,
                      Hash.new(0))
          end

          def skip(name, self_closing, cap, at, end_at)
            return if self_closing

            @stack << new_frame(name, nil, :skip, at, end_at, cap, {})
            check_caps(end_at, nil)
          end

          def top_list
            @grammar.top.map { |t| "<#{t}>" }.join(' or ')
          end

          def counts
            @stack.last&.counts || @top_counts
          end

          def close_token(name, at)
            frame = @stack.last
            if frame && frame.name == name
              close_top(at)
            elsif frame
              raise malformed("</#{name}> does not close <#{frame.name}>", at)
            elsif @index.key?(name)
              raise malformed("</#{name}> has no matching <#{name}>", at)
            end
          end

          def close_top(at)
            @text_warned = false
            frame = @stack.pop
            return if frame.nil? || frame.spec.nil?

            spec = @grammar.tags[frame.spec]
            child = spec.required_children.find { |c| !frame.counts.key?(c) }
            raise MissingError.new(tag: child, parent: frame.name, offset: frame.start) if child

            body = nil
            if %i[text raw].include?(frame.kind)
              body = frame.trimmed_text.dup.force_encoding(Encoding::UTF_8)
              raise malformed("<#{frame.name}> holds invalid UTF-8", frame.start) unless body.valid_encoding?
              raise EmptyBodyError.new(tag: frame.name, offset: frame.start) if spec.non_empty && body.strip.empty?
            end
            if frame.kind == :raw
              @events << Body.new(tag: frame.name, body: body, offset: frame.content_start)
              body = nil
            end
            @closed[frame.name] = true
            @events << Close.new(tag: frame.name, attrs: frame.attrs, text: body, offset: at)
          end

          def typed_attrs(idx, raw, at)
            spec = @grammar.tags[idx]
            tag = spec.name
            out = {}
            warnings = []
            raw.each do |name, value|
              attr = spec.attrs.find { |a| a.name == name }
              if attr.nil?
                out[name] = value
                next
              end
              typed = typed_value(tag, name, value, attr.type, raw, warnings)
              if typed.nil?
                warnings << ['invalid_attr', "#{tag}.#{name} = #{Tagged.debug_string(value)} is not a valid " \
                                             "#{attr.type.type_name}"]
              else
                out[name] = typed
              end
            end
            given = raw.map(&:first)
            spec.attrs.select(&:required).each do |attr|
              warnings << ['missing_attr', "<#{tag}> has no #{attr.name} attribute"] unless given.include?(attr.name)
            end
            warnings.each { |kind, detail| warn(kind, tag, detail, at) }
            out
          end

          # The JSON value of one declared attribute, or nil when it does not
          # parse. Appends clamp and enum warnings to +warnings+.
          def typed_value(tag, name, value, type, raw, warnings)
            case type.kind
            when 'string' then value
            when 'boolean'
              case value.strip
              when 'true', '1' then true
              when 'false', '0' then false
              end
            when 'enum'
              unless type.values.include?(value)
                warnings << ['unknown_value', "#{tag}.#{name} = #{Tagged.debug_string(value)} is not one of " \
                                              "#{Tagged.debug_list(type.values)}"]
              end
              value
            when 'integer'
              n = parse_int(value)
              return nil if n.nil?

              clamped = n.clamp(type.min || INT_RANGE.min, type.max || INT_RANGE.max)
              warnings << ['value_clamped', "#{tag}.#{name} = #{n} was clamped to #{clamped}"] if clamped != n
              clamped
            when 'number'
              n = parse_float(value)
              return nil if n.nil?

              limit = (type.max_attr && lookup(tag, raw, type.max_attr.tag, type.max_attr.attr)) || type.max
              clamped = n
              clamped = [clamped, type.min].max if type.min
              clamped = [clamped, limit].min if limit
              if clamped != n
                warnings << ['value_clamped',
                             "#{tag}.#{name} = #{Tagged.format_number(n)} was clamped to " \
                             "#{Tagged.format_number(clamped)}"]
              end
              Tagged.number_value(clamped)
            end
          end

          def parse_int(value)
            text = value.strip
            return nil unless text.match?(INT_PATTERN)

            n = Integer(text, 10)
            INT_RANGE.cover?(n) ? n : nil
          end

          def parse_float(value)
            text = value.strip
            return nil unless text.match?(FLOAT_PATTERN)

            n = Float(text.sub(/\A\+/, '').sub(/\A(-?)\./, '\10.').sub(/\.(?=[eE]|\z)/, ''))
            n.finite? ? n : nil
          end

          # The numeric value of +attr+ on the tag being opened (if it is
          # +want+) or on the nearest open +want+.
          def lookup(current, raw, want, attr)
            if current == want
              pair = raw.reverse.find { |n, _| n == attr }
              return pair && parse_float(pair[1])
            end
            frame = @stack.reverse.find { |f| f.name == want && f.spec }
            value = frame&.attrs&.[](attr)
            value.is_a?(Numeric) ? value.to_f : nil
          end

          def malformed(message, offset)
            MalformedError.new(message, offset: offset)
          end

          def name_start?(byte)
            byte && (byte.between?(0x41, 0x5A) || byte.between?(0x61, 0x7A) || byte == 0x5F)
          end

          def name_byte?(byte)
            byte && (name_start?(byte) || byte.between?(0x30, 0x39) || [0x2D, 0x2E, 0x3A].include?(byte))
          end

          def whitespace?(byte)
            byte && WHITESPACE.include?(byte)
          end

          # How far the bytes at +pos+ match +want+: +:full+, +:partial+ (the
          # buffer ends first) or +:no+.
          def prefix(buf, pos, want)
            n = [buf.bytesize - pos, want.bytesize].min
            return :no unless buf.byteslice(pos, n) == want.byteslice(0, n)

            n == want.bytesize ? :full : :partial
          end

          # Reads a +<+ inside a text or raw body, where only CDATA and the
          # body's own close tag are markup.
          def leaf_lt(buf, pos, name)
            cdata = prefix(buf, pos, CDATA_OPEN)
            return CDATA if cdata == :full

            close = "</#{name}".b
            case prefix(buf, pos, close)
            when :full
              i = pos + close.bytesize
              i += 1 while whitespace?(buf.getbyte(i))
              case buf.getbyte(i)
              when nil then NEED_MORE
              when 0x3E then Token.new(:close, name, nil, nil, i + 1 - pos)
              else LITERAL
              end
            when :partial then NEED_MORE
            else cdata == :partial ? NEED_MORE : LITERAL
            end
          end

          # Reads a +<+ at the top level or inside a +children+ tag.
          def container_lt(buf, pos)
            nxt = buf.getbyte(pos + 1)
            return NEED_MORE if nxt.nil?

            if nxt == 0x21 # !
              { full: CDATA, partial: NEED_MORE, no: LITERAL }.fetch(prefix(buf, pos, CDATA_OPEN))
            elsif nxt == 0x2F # /
              close_tag(buf, pos)
            elsif name_start?(nxt)
              open_tag(buf, pos)
            else
              LITERAL
            end
          end

          def name_end(buf, from)
            i = from
            i += 1 while name_byte?(buf.getbyte(i))
            i
          end

          def skip_ws(buf, from)
            i = from
            i += 1 while whitespace?(buf.getbyte(i))
            i
          end

          def utf8(bytes)
            bytes.dup.force_encoding(Encoding::UTF_8).scrub('�')
          end

          def invalid(at, message)
            Token.new(:invalid, nil, nil, nil, nil, at, message)
          end

          def close_tag(buf, pos)
            b = buf.getbyte(pos + 2)
            return NEED_MORE if b.nil?
            return invalid(2, 'a close tag has no name') unless name_start?(b)

            stop = name_end(buf, pos + 2)
            i = skip_ws(buf, stop)
            case buf.getbyte(i)
            when nil then NEED_MORE
            when 0x3E then Token.new(:close, utf8(buf.byteslice(pos + 2, stop - pos - 2)), nil, nil, i + 1 - pos)
            else invalid(i - pos, "a close tag has junk before its '>'")
            end
          end

          def open_tag(buf, pos)
            name_to = name_end(buf, pos + 1)
            name = utf8(buf.byteslice(pos + 1, name_to - pos - 1))
            attrs = []
            i = name_to
            loop do
              i = skip_ws(buf, i)
              b = buf.getbyte(i)
              return NEED_MORE if b.nil?

              case b
              when 0x3E # >
                return Token.new(:open, name, attrs, false, i + 1 - pos)
              when 0x2F # /
                return case buf.getbyte(i + 1)
                       when nil then NEED_MORE
                       when 0x3E then Token.new(:open, name, attrs, true, i + 2 - pos)
                       else invalid(i + 1 - pos, "'/' in a tag must be followed by '>'")
                       end
              else
                unless name_start?(b) && i > name_to && whitespace?(buf.getbyte(i - 1))
                  return invalid(i - pos, "a tag has junk where an attribute or '>' belongs")
                end

                key_to = name_end(buf, i)
                key = utf8(buf.byteslice(i, key_to - i))
                eq = skip_ws(buf, key_to)
                case buf.getbyte(eq)
                when nil then return NEED_MORE
                when 0x3D then nil # =
                else return invalid(eq - pos, "an attribute has no '=' and value")
                end
                q = skip_ws(buf, eq + 1)
                quote = buf.getbyte(q)
                return NEED_MORE if quote.nil?
                return invalid(q - pos, 'an attribute value is not quoted') unless [0x22, 0x27].include?(quote)

                close = buf.index(quote.chr, q + 1)
                return NEED_MORE if close.nil?

                attrs << [key, utf8(buf.byteslice(q + 1, close - q - 1))]
                i = close + 1
              end
            end
          end
        end

        # Formats a number as Rust's +Display+ does for an +f64+: +14+ for
        # 14.0, +6.4+ for 6.4, and never an exponent.
        #
        # @param value [Numeric]
        # @return [String]
        def self.format_number(value)
          return value.to_s if value.is_a?(Integer)

          text = value.to_f.to_s
          return text.delete_suffix('.0') unless text.include?('e')

          mantissa, exponent = text.split('e')
          sign = mantissa.start_with?('-') ? '-' : ''
          whole, fraction = mantissa.delete_prefix('-').split('.')
          fraction = '' if fraction == '0'
          digits = whole + fraction
          point = whole.length + Integer(exponent, 10)
          expanded = if point <= 0 then "0.#{'0' * -point}#{digits}"
                     elsif point >= digits.length then digits + ('0' * (point - digits.length))
                     else "#{digits[0, point]}.#{digits[point..]}"
                     end
          sign + expanded
        end

        # A finite number as a JSON value, whole values as integers so that
        # +8.0+ and +8+ read the same from every format.
        #
        # @param value [Float]
        # @return [Integer, Float]
        def self.number_value(value)
          whole = value.to_i
          (value % 1).zero? && whole.abs < 2**63 ? whole : value
        end

        # Quotes a string as Rust's +Debug+ does.
        #
        # @param value [String]
        # @return [String]
        def self.debug_string(value)
          escaped = value.gsub(/["\\\n\r\t\0]/, '"' => '\\"', '\\' => '\\\\', "\n" => '\\n', "\r" => '\\r',
                                                "\t" => '\\t', "\0" => '\\0')
          "\"#{escaped}\""
        end

        # Lists strings as Rust's +Debug+ does for a +Vec<String>+.
        #
        # @param values [Array<String>]
        # @return [String]
        def self.debug_list(values)
          "[#{values.map { |v| debug_string(v) }.join(', ')}]"
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
