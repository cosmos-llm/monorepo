# frozen_string_literal: true

module Cosmos
  module Llm
    # The compiled redactor. See {Cosmos::Llm::Observe}.
    module Observe
      # Every placeholder starts with this. A match containing it is skipped,
      # which is what makes redaction idempotent.
      PLACEHOLDER_PREFIX = '[REDACTED:'

      # The placeholder for +kind+.
      #
      # @param kind [String, Symbol]
      # @return [String] +[REDACTED:<kind>]+
      # @example
      #   Cosmos::Llm::Observe.placeholder('email') # => "[REDACTED:email]"
      def self.placeholder(kind)
        "#{PLACEHOLDER_PREFIX}#{kind}]"
      end

      # Adds +more+ into +counts+, in place.
      #
      # @param counts [Hash{String => Integer}]
      # @param more [Hash{String => Integer}]
      # @return [Hash{String => Integer}] +counts+
      def self.merge_counts(counts, more)
        more.each { |kind, n| counts[kind] = counts.fetch(kind, 0) + n }
        counts
      end

      # Sorts counts by kind, matching the order of the Rust +BTreeMap+.
      #
      # @api private
      def self.sorted_counts(counts)
        counts.sort.to_h
      end

      # Returns +text+ as valid UTF-8. Invalid bytes become U+FFFD, the same
      # as Rust's +String::from_utf8_lossy+.
      #
      # @api private
      def self.utf8(text)
        s = text.to_s
        case s.encoding
        when Encoding::UTF_8 then s.valid_encoding? ? s : s.scrub
        when Encoding::BINARY then s.dup.force_encoding(Encoding::UTF_8).scrub
        else s.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
        end
      end

      # A rule whose pattern does not compile.
      class RuleError < ArgumentError
        # @return [Integer] position of the rule (path rules follow the lexical ones)
        attr_reader :index
        # @return [String] the rule's kind
        attr_reader :kind

        # @param index [Integer]
        # @param kind [String]
        # @param message [String] the regex error
        def initialize(index, kind, message)
          @index = index
          @kind = kind
          super("redaction rule #{index} (#{kind}) does not compile: #{message}")
        end
      end

      # One compiled rule.
      #
      # Patterns are written for Rust's +regex+ crate and compiled here with
      # Onigmo. The subset the rules file uses reads the same in both, with
      # one adjustment made here: the pattern is compiled under +(?u)+, so
      # +\s+, +\d+ and +\w+ are Unicode-aware as in Rust (Ruby's default is
      # ASCII). +\b+ and +(?i)+ case folding are Unicode-aware in both
      # already. Avoid +^+/+$+ (line anchors in Ruby, text anchors in Rust)
      # and +(?s)+/+(?m)+, which mean different things in the two engines.
      class Rule
        # @return [RuleSpec] the rule as written
        attr_reader :spec
        # @return [Regexp] the compiled pattern
        attr_reader :regex

        # @param spec [RuleSpec]
        # @return [Rule]
        # @raise [RegexpError] when the pattern does not compile
        def self.compile(spec)
          new(spec, Regexp.new("(?u)#{spec.pattern}"))
        end

        # @param spec [RuleSpec]
        # @param regex [Regexp]
        def initialize(spec, regex)
          @spec = spec
          @regex = regex
          @label = Observe.placeholder(spec.kind).freeze
          @secret = regex.names.include?('secret')
        end

        # Replaces this rule's matches in +text+.
        #
        # This mirrors the Rust implementation step for step (in character
        # rather than byte offsets): a match that holds a placeholder or
        # breaks its boundary is retried one character on, as a look-around
        # would; a match that fails its validator is skipped whole.
        #
        # @param text [String] valid UTF-8
        # @return [Array(String, Integer)] the new text and how many matches were replaced
        def apply(text)
          out = +''
          copied = 0
          pos = 0
          count = 0

          while pos <= text.length
            m = @regex.match(text, pos)
            break unless m

            start = m.begin(0)
            finish = m.end(0)
            t_start, t_end = target(m)
            next_char = start + 1
            target_text = text[t_start...t_end]

            if target_text.include?(PLACEHOLDER_PREFIX) || !boundary_ok?(text, start, finish)
              pos = next_char
              next
            end
            unless valid?(target_text)
              pos = [finish, next_char].max
              next
            end

            out << text[copied...t_start] << @label
            copied = t_end
            count += 1
            pos = [finish, next_char].max
          end
          out << text[copied..]
          [out, count]
        end

        private

        # The span to replace: the +secret+ group when it took part, else
        # the whole match.
        def target(match)
          if @secret && match.begin(:secret)
            [match.begin(:secret), match.end(:secret)]
          else
            [match.begin(0), match.end(0)]
          end
        end

        def boundary_ok?(text, start, finish)
          case spec.boundary
          when nil then true
          when :digit
            before = start.positive? ? text[start - 1] : nil
            after = text[finish]
            !digit?(before) && !digit?(after)
          end
        end

        def digit?(char)
          !char.nil? && char.match?(/\A[0-9]\z/)
        end

        def valid?(matched)
          case spec.validator
          when nil then true
          when :luhn then Observe.luhn_valid?(matched)
          end
        end
      end

      # Replaces secrets and PII in text with +[REDACTED:<kind>]+ placeholders.
      #
      # Rules run in order over the whole text, each on the previous one's
      # output, so a specific rule claims its matches before a generic one
      # sees them. Redacting already redacted text changes nothing.
      #
      # This is lexical: it finds well-shaped tokens (API keys, JWTs, emails,
      # Luhn-valid card numbers). It cannot find names, addresses or secrets
      # with no fixed shape.
      #
      # @example
      #   r = Cosmos::Llm::Observe::Redactor.builtin
      #   text, counts = r.redact('key sk-lf-0123456789abcdef0123, mail bob@example.com')
      #   text   # => "key [REDACTED:langfuse], mail [REDACTED:email]"
      #   counts # => { "email" => 1, "langfuse" => 1 }
      class Redactor
        # @return [Array<Rule>] lexical rules, in order
        attr_reader :rules
        # @return [Array<Rule>] local-path rules, used by {#mask}
        attr_reader :path_rules
        # @return [String] the rule set's version
        attr_reader :version

        # The built-in rules, compiled once per process.
        #
        # @return [Redactor]
        def self.builtin
          @builtin ||= new(RuleSet.builtin)
        end

        # Compiles a rule set.
        #
        # @param set [RuleSet, Hash]
        # @raise [RuleError] for the first rule whose pattern does not compile
        def initialize(set)
          set = RuleSet.from_h(set) if set.is_a?(Hash)
          @rules = compile(set.rules, 0)
          @path_rules = compile(set.path_rules, set.rules.length)
          @version = set.version
          freeze
        end

        # A copy that also redacts one known secret, before every other
        # rule: a value that has no shape a pattern could find, such as the
        # per-run bearer token of the backend gem's MCP tool server. An
        # empty secret adds nothing. As the Rust +Redactor::with_secret+.
        #
        # @param kind [String] the placeholder label
        # @param secret [String]
        # @return [Redactor]
        # @example
        #   r = Cosmos::Llm::Observe::Redactor.builtin.with_secret('mcp_token', 'tok.3f9a+')
        #   r.redact('auth tok.3f9a+ ok').first # => "auth [REDACTED:mcp_token] ok"
        def with_secret(kind, secret)
          return self if secret.to_s.empty?

          spec = RuleSpec.new(kind: kind, pattern: Regexp.escape(secret.to_s))
          self.class.new(RuleSet.new(version: version, rules: [spec] + rules.map(&:spec),
                                     path_rules: path_rules.map(&:spec)))
        end

        # Redacts +text+ with the lexical rules.
        #
        # @param text [String]
        # @return [Array(String, Hash{String => Integer})] the redacted text and
        #   per-kind counts, sorted by kind; kinds with no matches are absent
        def redact(text)
          run(@rules, Observe.utf8(text), {})
        end

        # Replaces home-directory paths (+/home/<user>/...+,
        # +/Users/<user>/...+, +/root/...+, +C:\Users\<user>\...+) with
        # +[REDACTED:local_path]+.
        #
        # @param text [String]
        # @return [Array(String, Hash{String => Integer})]
        def redact_paths(text)
          run(@path_rules, Observe.utf8(text), {})
        end

        # {#redact} then {#redact_paths}: what a +mask+ tool payload gets.
        #
        # @param text [String]
        # @return [Array(String, Hash{String => Integer})]
        def mask(text)
          text, counts = run(@rules, Observe.utf8(text), {})
          run(@path_rules, text, counts)
        end

        private

        def compile(specs, offset)
          specs.each_with_index.map do |spec, i|
            Rule.compile(spec)
          rescue RegexpError => e
            raise RuleError.new(offset + i, spec.kind, e.message)
          end.freeze
        end

        def run(rules, text, counts)
          current = text
          rules.each do |rule|
            nxt, n = rule.apply(current)
            next unless n.positive?

            counts[rule.spec.kind] = counts.fetch(rule.spec.kind, 0) + n
            current = nxt
          end
          # Never hand back the caller's own string.
          current = current.dup if current.equal?(text)
          [current, Observe.sorted_counts(counts)]
        end
      end
    end
  end
end
