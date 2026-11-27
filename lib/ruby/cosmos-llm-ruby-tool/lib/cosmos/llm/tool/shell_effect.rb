# frozen_string_literal: true

module Cosmos
  module Llm
    module Tool
      # Whether a shell command only reads, for the {LoopGuard}.
      #
      # +cat+ after a failure is not progress; an edit is. This answers that
      # for a command string, conservatively: anything it cannot read for
      # certain is +:unknown+, which the guard treats as a change. It is not
      # a safety check and grants no permission.
      #
      # The rules are the Rust +cosmos_llm_coding_tools::shell::is_read_only+
      # ones, applied to a small tokenizer instead of a full shell parser:
      #
      # - Each simple command's program (after leading assignments and an
      #   +env+ prefix) must be a known reader: +cat+, +ls+, +grep+, +rg+
      #   without +--pre+, +find+ without +-exec+/+-delete+/+-fprint*+,
      #   +git status|diff|log|show+, and the like.
      # - Pipelines (+|+), chains (+&&+, +||+), sequences (+;+), backgrounding
      #   (+&+), subshells and groups qualify only if every part does.
      # - A redirect that writes anywhere but +/dev/null+ (or duplicates a
      #   descriptor, like +2>&1+) disqualifies.
      # - Command and process substitution, here-documents, comments and
      #   unbalanced quotes make the whole command +:unknown+.
      #
      # Both implementations run the Rust crate's
      # +tests/fixtures/shell_effect.json+.
      #
      # @example
      #   ShellEffect.command_effect('cat src/lib.rs | grep fn') # => :read_only
      #   ShellEffect.command_effect('cargo test')              # => :unknown
      module ShellEffect
        # Programs that only read and cannot run other code, with any argument.
        READERS = %w[
          basename cat cmp cut date df diff dirname du echo egrep false fgrep file grep head ls nl printenv
          printf pwd readlink realpath stat tail tr tree true type uname wc which whoami
        ].freeze

        # +find+ primaries that run commands, delete or write files.
        FIND_UNSAFE = %w[-exec -execdir -ok -okdir -delete -fprint -fprint0 -fprintf -fls].freeze

        # Tokens that separate simple commands.
        SEPARATORS = %w[| || & && ; ( ) { }].freeze

        # Redirect operators that write a file.
        WRITING = %w[> >> >| &> &>> <>].freeze

        # A word: its text with quotes removed, and whether it is literal (no
        # unquoted glob, variable or tilde to expand).
        # @api private
        Word = Struct.new(:text, :literal, :assignment)

        # A redirect: operator and target word.
        # @api private
        Redirect = Struct.new(:op, :target)

        # Raised inside the tokenizer for anything it does not read.
        # @api private
        class Unreadable < StandardError; end

        # The {EFFECTS} value of running +command+.
        #
        # @param command [String, nil]
        # @return [Symbol] +:read_only+ or +:unknown+
        def self.command_effect(command)
          read_only?(command) ? :read_only : :unknown
        end

        # @param command [String, nil]
        # @return [Boolean] true if every command in +command+ only reads
        def self.read_only?(command)
          return false unless command.is_a?(String)

          commands(Lexer.new(command).tokens).all? { |words, redirects| simple_read_only?(words, redirects) }
        rescue Unreadable
          false
        end

        # Splits tokens into simple commands: +[words, redirects]+ pairs.
        # @api private
        def self.commands(tokens)
          out = [[[], []]]
          tokens.each do |tok|
            case tok
            when String then out << [[], []]
            when Redirect then out.last[1] << tok
            else out.last[0] << tok
            end
          end
          out
        end

        # @api private
        def self.simple_read_only?(words, redirects)
          return false unless redirects.all? { |r| redirect_ok?(r) }

          argv = words.drop_while(&:assignment)
          argv = skip_env(argv) if argv.first&.literal && argv.first.text == 'env'
          return false if argv.nil?
          return true if argv.empty?

          program = argv.first
          program.literal && reader?(program.text.split('/').last.to_s, argv.drop(1))
        end

        # +env [-i] [-u NAME] [NAME=value]... cmd+ → +cmd ...+; nil when an
        # option cannot be read.
        # @api private
        def self.skip_env(argv)
          i = 1
          while (w = argv[i])
            return nil unless w.literal

            if %w[-u --unset].include?(w.text) then i += 2
            elsif w.text.start_with?('-') || w.text.include?('=') then i += 1
            else break
            end
          end
          argv.drop(i)
        end

        # @api private
        def self.redirect_ok?(redirect)
          target = redirect.target.literal ? redirect.target.text : nil
          if redirect.op == '>&'
            # `2>&1`, `>&-`: moves descriptors, writes no file.
            !target.nil? && (target == '-' || target.match?(/\A[0-9]+\z/))
          elsif WRITING.include?(redirect.op)
            target == '/dev/null' # rubocop:disable Style/FileNull -- shell text, not this host
          else
            true
          end
        end

        # @api private
        def self.reader?(program, args)
          # An argument that expands (a glob, `$VAR`) is fine for these.
          return true if READERS.include?(program)
          # The rest are safe only for some flags, so every argument must be known.
          return false unless args.all?(&:literal)

          args = args.map(&:text)
          case program
          when 'rg' then args.none? { |a| a == '--pre' || a.start_with?('--pre=', '--hostname-bin') }
          when 'find' then args.none? { |a| FIND_UNSAFE.include?(a) }
          when 'sort' then args.none? { |a| a.start_with?('--output') || (a.match?(/\A-[^-]/) && a.include?('o')) }
          when 'git' then git_read_only?(args)
          else false
          end
        end

        # @api private
        def self.git_read_only?(args)
          sub, *rest = args
          return false unless %w[status diff log show].include?(sub)

          rest.none? do |a|
            a.start_with?('--output', '--exec-path', '--open-files-in-pager') ||
              %w[--ext-diff --textconv -c].include?(a)
          end
        end

        # Turns a command string into words, {Redirect}s and separator
        # strings. Raises {Unreadable} for what it does not handle.
        # @api private
        class Lexer
          def initialize(source)
            @src = source
            @pos = 0
            @tokens = []
          end

          # @return [Array<Word, Redirect, String>]
          def tokens
            while @pos < @src.length
              ch = @src[@pos]
              case ch
              when "\n" then sep(';', 1)
              when /\s/ then @pos += 1
              when '#' then raise Unreadable, 'comment'
              else token
              end
            end
            @tokens
          end

          private

          def token
            op = operator_at(@pos)
            return sep(op, op.length) if op
            return redirect if redirect_at?(@pos)

            word = read_word
            # A descriptor number (`2>`) is dropped: which one is written to
            # does not matter here.
            word_is_fd?(word) ? redirect : @tokens << word
          end

          def operator_at(pos)
            two = @src[pos, 2]
            raise Unreadable, 'case terminator' if two == ';;'
            return two if %w[|| &&].include?(two)
            return nil if two == '&>'

            one = @src[pos]
            return one if %w[| & ; ( )].include?(one)

            word_start = pos.zero? || @src[pos - 1].match?(/[\s;&|()]/)
            word_end = pos + 1 >= @src.length || @src[pos + 1].match?(/[\s;&|()]/)
            one if %w[{ }].include?(one) && word_start && word_end
          end

          def sep(separator, len)
            @pos += len
            @tokens << separator
          end

          def redirect_at?(pos)
            %w[< >].include?(@src[pos]) || @src[pos, 2] == '&>'
          end

          # A word made only of digits right before `<` or `>` is a descriptor.
          def word_is_fd?(word)
            word.literal && word.text.match?(/\A[0-9]+\z/) && redirect_at?(@pos) && @src[@pos, 2] != '&>'
          end

          def redirect
            op = @src[@pos, 3][/\A(?:&>>|&>|>>|>\||>&|>|<<<|<<|<&|<>|<)/]
            raise Unreadable, 'process substitution' if @src[@pos + 1] == '(' && op.length == 1
            raise Unreadable, 'here-document' if op == '<<'

            @pos += op.length
            @pos += 1 while @src[@pos]&.match?(/[ \t]/)
            target_missing = @pos >= @src.length || operator_at(@pos) || redirect_at?(@pos)
            raise Unreadable, 'redirect without a target' if target_missing

            @tokens << Redirect.new(op, read_word)
          end

          def read_word
            text = +''
            literal = true
            quoted_at = nil
            while @pos < @src.length
              ch = @src[@pos]
              break if ch.match?(/\s/) || operator_at(@pos) || redirect_at?(@pos)

              case ch
              when "'"
                quoted_at ||= text.length
                text << single_quoted
              when '"'
                quoted_at ||= text.length
                part, lit = double_quoted
                text << part
                literal &&= lit
              when '\\'
                quoted_at ||= text.length
                text << escaped
              else
                literal &&= literal_char?(ch, text.empty?)
                text << ch
                @pos += 1
              end
            end
            Word.new(text, literal, assignment?(text, quoted_at))
          end

          def assignment?(text, quoted_at)
            eq = text.index('=')
            return false unless eq && text.match?(/\A[A-Za-z_][A-Za-z0-9_]*=/)

            quoted_at.nil? || quoted_at > eq
          end

          # Whether an unquoted character leaves the word literal.
          def literal_char?(char, at_start)
            raise Unreadable, 'command substitution' if char == '`' || (char == '$' && @src[@pos + 1] == '(')

            !('*?[{}$'.include?(char) || (char == '~' && at_start))
          end

          def single_quoted
            close = @src.index("'", @pos + 1) or raise Unreadable, 'unterminated quote'
            part = @src[(@pos + 1)...close]
            @pos = close + 1
            part
          end

          def double_quoted
            @pos += 1
            text = +''
            literal = true
            loop do
              raise Unreadable, 'unterminated quote' if @pos >= @src.length

              ch = @src[@pos]
              @pos += 1
              break if ch == '"'

              if ch == '\\' && @pos < @src.length && '$`"\\'.include?(@src[@pos])
                text << @src[@pos]
                @pos += 1
              elsif ch == '`' || (ch == '$' && @src[@pos] == '(')
                raise Unreadable, 'command substitution'
              else
                literal = false if ch == '$'
                text << ch
              end
            end
            [text, literal]
          end

          def escaped
            raise Unreadable, 'trailing backslash' if @pos + 1 >= @src.length

            ch = @src[@pos + 1]
            @pos += 2
            ch == "\n" ? '' : ch
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
