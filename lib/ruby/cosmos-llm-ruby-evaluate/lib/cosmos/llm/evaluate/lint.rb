# frozen_string_literal: true

require 'json'

require_relative 'errors'

module Cosmos
  module Llm
    module Evaluate
      # Cheap, deterministic lint over model output, and the repair prompt
      # built from its findings. The Ruby half of the Rust
      # +cosmos_llm_evaluate::lint+ module: the same IRs and serde shapes, the
      # same default pack, and the same repair prompt text.
      #
      # A {Rule} is data: an id, a severity (+p0+, +p1+, +p2+), one or more
      # regular expressions, a message, and a suggested fix. Rules load from
      # JSON as a versioned {Pack}; checks a regex cannot express are added in
      # code with {Linter#with_check}. Running a {Linter} over text gives
      # {Finding}s, which are data again.
      #
      # Findings have two uses:
      #
      # - as a metric: {Metrics.lint} scores +1 - Σ weight(severity)+, or
      #   gates on "no P0 findings";
      # - as a repair prompt: {.repair_message} renders them, worst first, as
      #   an instruction to re-emit the output without the problems.
      #   +Predict::Refine+ feeds that back to the model until no P0 finding is
      #   left. No judge model is involved, so a repair round costs one call.
      #
      # ## Patterns
      #
      # Patterns are written in the syntax the Rust +regex+ crate and Ruby
      # share, so a pack file works in both. Ruby compiles each one with
      # +(?u)+ in front, which makes +\b+, +\d+, +\w+ and +\s+ Unicode-aware
      # as they are in Rust. Use +(?i)+ for a case-insensitive pattern.
      #
      # Offsets in a {Finding} are UTF-8 byte offsets, as in Rust.
      #
      # @example
      #   findings = Lint::Linter.default.run('Deploys are 10× faster. Lorem ipsum dolor sit amet. TODO: pricing')
      #   findings.map(&:id)  # => ["invented-metric", "filler-copy", "unresolved-placeholder"]
      #   puts Lint.repair_message(findings, 'the landing page')
      module Lint
        # The pack version this gem reads and writes.
        PACK_VERSION = 1

        # How many characters of a snippet {.repair_message} keeps, ellipsis
        # included.
        SNIPPET_CHARS = 200

        # Every severity, worst first.
        SEVERITIES = %w[p0 p1 p2].freeze

        # What one finding of each severity costs in the lint score. One P0
        # alone scores zero.
        WEIGHTS = { 'p0' => 1.0, 'p1' => 0.25, 'p2' => 0.05 }.freeze

        # How the repair prompt glosses each severity.
        GLOSSES = { 'p0' => 'must fix', 'p1' => 'should fix', 'p2' => 'nice to have' }.freeze

        # Reads a severity: +p0+, +P0+ or +:p0+.
        #
        # @param value [String, Symbol]
        # @return [String] +p0+, +p1+ or +p2+
        # @raise [ConfigurationError] for anything else
        def self.severity(value)
          name = value.to_s.downcase
          return name if SEVERITIES.include?(name)

          raise ConfigurationError, "unknown lint severity #{value.inspect} (expected one of #{SEVERITIES.join(', ')})"
        end

        # One data-defined rule. It fires when any of its patterns matches,
        # and reports the earliest match and how many matches there were.
        Rule = Data.define(:id, :severity, :patterns, :message, :fix) do
          def initialize(id:, severity:, message:, patterns: [], fix: '')
            super(id: id.to_s, severity: Lint.severity(severity), patterns: Array(patterns).map(&:to_s).freeze,
                  message: message.to_s, fix: fix.to_s)
          end

          # @param hash [Hash] the serde shape; string or symbol keys
          # @return [Rule]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_s)
            new(id: h.fetch('id'), severity: h.fetch('severity'), patterns: h.fetch('patterns'),
                message: h.fetch('message'), fix: h['fix'] || '')
          end

          # @return [Integer] the severity's rank, 0 for the worst
          def rank
            SEVERITIES.index(severity)
          end

          # @return [Hash] the serde shape; an empty fix is left out
          def to_h
            hash = { 'id' => id, 'severity' => severity, 'patterns' => patterns.dup, 'message' => message }
            hash['fix'] = fix unless fix.empty?
            hash
          end

          # @return [String]
          def to_json(*args)
            to_h.to_json(*args)
          end
        end

        # A versioned list of rules, as stored in a +.json+ file.
        Pack = Data.define(:v, :rules) do
          def initialize(rules:, v: PACK_VERSION) # rubocop:disable Naming/MethodParameterName
            super(v: Integer(v), rules: rules.map { |r| r.is_a?(Rule) ? r : Rule.from_h(r) }.freeze)
          end

          # @param hash [Hash] the serde shape
          # @return [Pack]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_s)
            new(v: h.fetch('v'), rules: h.fetch('rules'))
          end

          # @param text [String] JSON
          # @return [Pack]
          def self.from_json(text)
            from_h(JSON.parse(text))
          end

          # The pack {Linter.default} runs: invented metrics, filler copy, and
          # unresolved placeholders, all P0. The same rules as Rust's
          # +LintPack::default_rules+.
          #
          # @return [Pack]
          def self.default
            new(rules: [
                  Rule.new(id: 'invented-metric', severity: 'p0',
                           patterns: ['(?i)\b\d+(?:\.\d+)?\s*[×x]\s+(?:faster|better|easier|cheaper|more\s+' \
                                      '(?:productive|efficient))\b',
                                      '(?i)\b99\.\d+\s*%\s+(?:uptime|availability)\b',
                                      '(?i)\bzero[- ]downtime\b'],
                           message: 'Suspected invented metric: a number with no source behind it.',
                           fix: 'Remove the claim, or mark it as a stub until a real figure is supplied.'),
                  Rule.new(id: 'filler-copy', severity: 'p0',
                           patterns: ['(?i)\blorem\s+ipsum\b', '(?i)\bdolor\s+sit\s+amet\b',
                                      '(?i)\bfeature\s+(?:one|two|three|[123])\b', '(?i)\bplaceholder\s+text\b',
                                      '(?i)\bsample\s+content\b'],
                           message: 'Filler copy where real text belongs.',
                           fix: 'Write text specific to the request, or drop the section.'),
                  Rule.new(id: 'unresolved-placeholder', severity: 'p0',
                           patterns: ['\bTODO\b', '(?i)\[\s*insert\b', '\{\{'],
                           message: 'An unresolved placeholder was left in the output.',
                           fix: 'Fill the placeholder in, or remove it.')
                ])
          end

          # @return [Hash] the serde shape
          def to_h
            { 'v' => v, 'rules' => rules.map(&:to_h) }
          end

          # @return [String]
          def to_json(*args)
            to_h.to_json(*args)
          end
        end

        # One problem found in the text. +start+ and +end+ are UTF-8 byte
        # offsets of the earliest match; +snippet+ is that match, unclipped.
        Finding = Data.define(:id, :severity, :message, :fix, :snippet, :start, :end, :occurrences) do
          def initialize(id:, severity:, message:, snippet:, start:, occurrences:, fix: '', **rest)
            super(id: id.to_s, severity: Lint.severity(severity), message: message.to_s, fix: fix.to_s,
                  snippet: snippet.to_s, start: Integer(start), end: Integer(rest.fetch(:end)),
                  occurrences: Integer(occurrences))
          end

          # @param hash [Hash] the serde shape
          # @return [Finding]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_sym)
            new(**h.slice(:id, :severity, :message, :snippet, :start, :end, :occurrences), fix: h[:fix] || '')
          end

          # @return [Float] what this finding costs in the lint score
          def weight
            WEIGHTS.fetch(severity)
          end

          # @return [Boolean] whether it is a P0 (must fix)
          def p0?
            severity == 'p0'
          end

          # @return [Integer] the severity's rank, 0 for the worst
          def rank
            SEVERITIES.index(severity)
          end

          # @return [Hash] the serde shape; an empty fix is left out
          def to_h
            hash = { 'id' => id, 'severity' => severity, 'message' => message }
            hash['fix'] = fix unless fix.empty?
            hash.merge('snippet' => snippet, 'start' => start, 'end' => self.end, 'occurrences' => occurrences)
          end

          # @return [String]
          def to_json(*args)
            to_h.to_json(*args)
          end
        end

        # Rules compiled and ready to run. Frozen once built, so one linter is
        # safe to share between threads.
        #
        # @example A check written in code
        #   rule = Lint::Rule.new(id: 'too-long', severity: :p1, message: 'Over 20 characters.')
        #   linter = Lint::Linter.new([]).with_check(rule) { |text| text.bytesize > 20 ? [20...text.bytesize] : [] }
        class Linter
          # Compiles +rules+.
          #
          # @param rules [Array<Rule, Hash>]
          # @raise [ConfigurationError] naming a rule with no patterns or one
          #   whose pattern does not compile
          def initialize(rules)
            @compiled = rules.map do |rule|
              rule = Rule.from_h(rule) unless rule.is_a?(Rule)
              raise ConfigurationError, "lint rule '#{rule.id}' has no patterns" if rule.patterns.empty?

              [rule, rule.patterns.map { |p| compile(rule, p) }.freeze].freeze
            end.freeze
            freeze
          end

          # Compiles a pack.
          #
          # @param pack [Pack, Hash]
          # @return [Linter]
          # @raise [ConfigurationError] for a pack from a newer version, or as {#initialize}
          def self.from_pack(pack)
            pack = Pack.from_h(pack) unless pack.is_a?(Pack)
            if pack.v > PACK_VERSION
              raise ConfigurationError, "lint pack version #{pack.v} is newer than this gem reads (#{PACK_VERSION})"
            end

            new(pack.rules)
          end

          # @return [Linter] the built-in pack, {Pack.default}
          def self.default
            @default ||= from_pack(Pack.default)
          end

          # A new linter with a check written in code added. The block takes
          # the text and returns the byte ranges it objects to; ranges that are
          # out of bounds or split a character are ignored. +rule.patterns+ is
          # ignored.
          #
          # @param rule [Rule]
          # @param check [#call, nil] the check, if not given as a block
          # @yieldparam text [String]
          # @yieldreturn [Array<Range>] byte ranges
          # @return [Linter]
          def with_check(rule, check = nil, &block)
            check ||= block
            raise ConfigurationError, "lint check '#{rule.id}' needs a block" unless check

            copy = self.class.allocate
            copy.instance_variable_set(:@compiled, (@compiled + [[rule, check].freeze]).freeze)
            copy.freeze
          end

          # @return [Array<Rule>] the rules, data and code alike, in order
          def rules
            @compiled.map(&:first)
          end

          # Lints +text+: at most one finding per rule, worst severity first
          # and rule order within a severity.
          #
          # @param text [String]
          # @return [Array<Finding>]
          def run(text)
            text = text.to_s.encode(Encoding::UTF_8)
            findings = @compiled.filter_map do |rule, matcher|
              ranges = matcher.is_a?(Array) ? pattern_ranges(matcher, text) : check_ranges(matcher, text)
              next if ranges.empty?

              first = ranges.min_by { |r| [r.begin, r.end] }
              Finding.new(id: rule.id, severity: rule.severity, message: rule.message, fix: rule.fix,
                          snippet: text.byteslice(first.begin, first.end - first.begin), start: first.begin,
                          end: first.end, occurrences: ranges.length)
            end
            findings.each_with_index.sort_by { |f, i| [f.rank, i] }.map(&:first)
          end

          # @return [String]
          def to_s
            "#<Evaluate::Lint::Linter #{rules.map(&:id).join(',')}>"
          end
          alias inspect to_s

          private

          def compile(rule, pattern)
            Regexp.new("(?u)#{pattern}")
          rescue RegexpError => e
            raise ConfigurationError, "lint rule '#{rule.id}' has an invalid pattern: #{e.message}"
          end

          def pattern_ranges(patterns, text)
            patterns.flat_map do |re|
              text.to_enum(:scan, re).map do
                first, last = Regexp.last_match.byteoffset(0)
                first...last
              end
            end
          end

          def check_ranges(check, text)
            Array(check.call(text)).filter_map do |range|
              first = range.begin
              last = range.exclude_end? ? range.end : range.end + 1
              next unless first.is_a?(Integer) && last.is_a?(Integer)
              next unless first.between?(0, last) && last <= text.bytesize
              next unless boundary?(text, first) && boundary?(text, last)

              first...last
            end
          end

          def boundary?(text, offset)
            text.byteslice(0, offset).valid_encoding?
          end
        end

        module_function

        # @param findings [Array<Finding>]
        # @param severity [String, Symbol]
        # @return [Integer] how many findings have +severity+
        def count(findings, severity)
          wanted = Lint.severity(severity)
          findings.count { |f| f.severity == wanted }
        end

        # The lint score: +1 - Σ weight(severity)+, floored at zero.
        #
        # @param findings [Array<Finding>]
        # @return [Float]
        def score(findings)
          [1.0 - findings.sum(0.0, &:weight), 0.0].max
        end

        # +snippet+ cut to {SNIPPET_CHARS} characters, the last one an
        # ellipsis when anything was cut. Newlines become spaces so a snippet
        # stays on its line.
        #
        # @param snippet [String]
        # @return [String]
        def clip(snippet)
          flat = snippet.to_s.tr("\r\n", '  ')
          return flat if flat.length <= SNIPPET_CHARS

          "#{flat[0, SNIPPET_CHARS - 1]}…"
        end

        # Renders findings as a correction prompt for the model that wrote
        # the text, in the same words as Rust's +repair_message+.
        #
        # Findings are sorted worst first, counted per severity, and their
        # snippets clipped to {SNIPPET_CHARS}. The prompt ends by asking for
        # the corrected +target+ alone, with no commentary, since the caller
        # already has the previous version. No findings render as an empty
        # string.
        #
        # @param findings [Array<Finding>]
        # @param target [String] what to re-emit, e.g. "the landing page"
        # @return [String]
        def repair_message(findings, target)
          return '' if findings.empty?

          counts = SEVERITIES.map { |s| "#{count(findings, s)} #{s.upcase} (#{GLOSSES.fetch(s)})" }
          attr = target.to_s.gsub('&', '&amp;').gsub('"', '&quot;')
          lines = ["<lint target=\"#{attr}\">", "The #{target} you just produced has these problems.",
                   "#{counts.join(', ')}.",
                   "Re-emit the corrected #{target} in your next reply. Do not write a separate explanation; " \
                   'the previous version is already on hand.', '']
          findings.each_with_index.sort_by { |f, i| [f.rank, i] }.each do |f, _|
            times = f.occurrences > 1 ? " (#{f.occurrences} occurrences)" : ''
            lines << "[#{f.severity.upcase}] #{f.id}#{times}: #{f.message}"
            lines << "  Fix: #{f.fix}" unless f.fix.empty?
            lines << "  Snippet: `#{clip(f.snippet)}`" unless f.snippet.empty?
            lines << ''
          end
          lines << '</lint>'
          lines.join("\n")
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
