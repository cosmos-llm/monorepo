# frozen_string_literal: true

require 'json'

require_relative 'errors'

module Cosmos
  module Llm
    module Evaluate
      # One rule a model checks its own output against: a stable id, what
      # must hold, and how to tell when the assertion alone does not say. The
      # Rust +rubric::RubricRule+.
      RubricRule = Data.define(:id, :assertion, :check) do
        def initialize(id:, assertion:, check: '')
          super(id: id.to_s, assertion: assertion.to_s, check: check.to_s)
        end

        # @param hash [Hash] the serde shape
        # @return [RubricRule]
        def self.from_h(hash)
          h = hash.transform_keys(&:to_s)
          new(id: h.fetch('id'), assertion: h.fetch('assertion'), check: h['check'] || '')
        end

        # @return [Hash] the serde shape; an empty check is left out
        def to_h
          hash = { 'id' => id, 'assertion' => assertion }
          hash['check'] = check unless check.empty?
          hash
        end
      end

      # A versioned list of {RubricRule}s for a model's self-check. The Ruby
      # half of the Rust +cosmos_llm_evaluate::rubric+ (+Rubric+).
      #
      # It lowers to prompt text ({#prompt_text}) asking the model to check
      # every rule, fix failures in place, and emit one +<scorecard>+ block,
      # and to a JSON schema for the same card ({#scorecard_schema}) when the
      # scorecard is requested as structured output instead.
      # {RubricCoverage} audits the card the model emits.
      #
      # @example
      #   rubric = Rubric.new(rules: [RubricRule.new(id: 'tone', assertion: 'Plain words')])
      #   rubric.prompt_text.include?('- `tone`: Plain words')  # => true
      Rubric = Data.define(:v, :rules) do
        def initialize(rules: [], v: Rubric::VERSION) # rubocop:disable Naming/MethodParameterName
          super(v: Integer(v), rules: rules.map { |r| r.is_a?(RubricRule) ? r : RubricRule.from_h(r) }.freeze)
        end

        # @param hash [Hash] the serde shape
        # @return [Rubric]
        # @raise [ConfigurationError] for a rubric from a newer version
        def self.from_h(hash)
          h = hash.transform_keys(&:to_s)
          version = Integer(h.fetch('v'))
          if version > Rubric::VERSION
            raise ConfigurationError, "rubric version #{version} is newer than this gem reads (#{Rubric::VERSION})"
          end

          new(v: version, rules: h.fetch('rules'))
        end

        # @param text [String] JSON
        # @return [Rubric]
        def self.from_json(text)
          from_h(JSON.parse(text))
        end

        # @return [Boolean] whether there are no rules, in which case a check skips
        def empty?
          rules.empty?
        end

        # @return [Hash] the serde shape
        def to_h
          { 'v' => v, 'rules' => rules.map(&:to_h) }
        end

        # @return [String]
        def to_json(*args)
          to_h.to_json(*args)
        end

        # The instructions that ask for a self-check and a scorecard, or an
        # empty string for an empty rubric. The same text as Rust's
        # +Rubric::prompt_text+. Put it at the end of the system prompt, where
        # it binds most.
        #
        # @return [String]
        def prompt_text
          return '' if rules.empty?

          lines = ['## Self-check against these rules', '',
                   'Before you finish, check your output against every rule below. Fix each failure in place, ' \
                   'then emit exactly one scorecard after the output.', '']
          rules.each do |rule|
            lines << "- `#{rule.id}`: #{rule.assertion.strip}"
            lines << "  Check: #{rule.check.strip}" unless rule.check.strip.empty?
          end
          lines.push('', "<#{Rubric::SCORECARD_TAG}>",
                     '{"status": "pass|partial|fail", "summary": "<one line>", "rows": [{"rule": "<rule id>", ' \
                     '"status": "pass|fail|fixed", "note": "<what was wrong, or what you fixed>"}]}',
                     "</#{Rubric::SCORECARD_TAG}>", '',
                     'Give every rule its own row and name it by id. Mark a row "fail" only when the fix needs a ' \
                     'decision you cannot make. Score only the rules listed here; do not add rules of your own.')
          lines.join("\n")
        end

        # A JSON schema for the scorecard, for requesting it as structured
        # output. Row +rule+ values are limited to the rubric's ids.
        #
        # @return [Hash]
        def scorecard_schema
          row = {
            'type' => 'object',
            'properties' => {
              'rule' => { 'type' => 'string', 'enum' => rules.map(&:id) },
              'status' => { 'type' => 'string', 'enum' => Scorecard::ROW_STATUSES },
              'note' => { 'type' => 'string' }
            },
            'required' => %w[rule status note],
            'additionalProperties' => false
          }
          {
            'type' => 'object',
            'properties' => {
              'status' => { 'type' => 'string', 'enum' => Scorecard::CARD_STATUSES },
              'summary' => { 'type' => 'string' },
              'rows' => { 'type' => 'array', 'items' => row }
            },
            'required' => %w[status summary rows],
            'additionalProperties' => false
          }
        end
      end

      # The rubric version this gem reads and writes.
      Rubric::VERSION = 1

      # The tag a scorecard is emitted in: +<scorecard>{…}</scorecard>+.
      Rubric::SCORECARD_TAG = 'scorecard'

      # One row of a scorecard: the rule it scores (an id, or the model's
      # paraphrase), +pass+, +fail+ or +fixed+, and a note.
      ScorecardRow = Data.define(:rule, :status, :note) do
        def initialize(rule:, status:, note: '')
          status = status.to_s
          unless Scorecard::ROW_STATUSES.include?(status)
            raise ArgumentError, "unknown scorecard row status #{status.inspect}"
          end

          super(rule: rule.to_s, status: status, note: note.to_s)
        end

        # @return [Hash] the serde shape; an empty note is left out
        def to_h
          hash = { 'rule' => rule, 'status' => status }
          hash['note'] = note unless note.empty?
          hash
        end
      end

      # The model's self-check, as emitted in a +<scorecard>+ block: its
      # overall claim (+pass+, +partial+, +fail+, or nil), a summary, and one
      # row per rule. The claim is reported, never trusted. The Rust
      # +rubric::Scorecard+.
      Scorecard = Data.define(:status, :summary, :rows) do
        def initialize(rows: [], status: nil, summary: '')
          status = status&.to_s
          if status && !Scorecard::CARD_STATUSES.include?(status)
            raise ArgumentError, "unknown scorecard status #{status.inspect}"
          end

          super(status: status, summary: summary.to_s,
                rows: rows.map { |r| r.is_a?(ScorecardRow) ? r : Scorecard.row(r) }.freeze)
        end

        # Reads the serde shape strictly, as serde does: wrong types or
        # unknown statuses raise.
        #
        # @param hash [Hash]
        # @return [Scorecard]
        # @raise [ArgumentError] for a value of the wrong shape
        def self.from_h(hash)
          raise ArgumentError, 'a scorecard is a JSON object' unless hash.is_a?(Hash)

          h = hash.transform_keys(&:to_s)
          summary = h.fetch('summary', '')
          raise ArgumentError, 'summary must be a string' unless summary.is_a?(String)

          rows = h.fetch('rows', [])
          raise ArgumentError, 'rows must be a list' unless rows.is_a?(Array)

          new(status: h['status'], summary: summary, rows: rows)
        end

        # @api private
        def self.row(hash)
          raise ArgumentError, 'a scorecard row is a JSON object' unless hash.is_a?(Hash)

          h = hash.transform_keys(&:to_s)
          rule = h.fetch('rule') { raise ArgumentError, 'a scorecard row needs a rule' }
          note = h.fetch('note', '')
          raise ArgumentError, 'row rule and note must be strings' unless rule.is_a?(String) && note.is_a?(String)

          ScorecardRow.new(rule: rule, status: h.fetch('status') { raise ArgumentError, 'row needs a status' },
                           note: note)
        end

        # Parses a card body: JSON, optionally inside a Markdown code fence.
        #
        # @param body [String]
        # @return [Scorecard, nil] nil for anything else
        def self.parse_body(body)
          text = body.to_s.strip
          if text.start_with?('```')
            rest = text.delete_prefix('```').sub(/\A[A-Za-z0-9]*/, '')
            return nil unless rest.end_with?('```')

            text = rest.delete_suffix('```').strip
          end
          value = JSON.parse(text)
          value.is_a?(Hash) ? from_h(value) : nil
        rescue JSON::ParserError, ArgumentError, KeyError
          nil
        end

        # @return [Hash] the serde shape
        def to_h
          hash = {}
          hash['status'] = status if status
          hash['summary'] = summary unless summary.empty?
          hash['rows'] = rows.map(&:to_h)
          hash
        end

        # @return [String]
        def to_json(*args)
          to_h.to_json(*args)
        end
      end

      # What the model may say about one rule.
      Scorecard::ROW_STATUSES = %w[pass fail fixed].freeze

      # The model's possible overall claims.
      Scorecard::CARD_STATUSES = %w[pass partial fail].freeze

      # A piece of a reply, as {RubricCoverage.split} cuts it: +text+ (prose,
      # including any card that did not parse) or +card+ (a parsed
      # {Scorecard} and the block as written, tags included).
      Segment = Data.define(:type, :text, :card) do
        def initialize(type:, text:, card: nil)
          super(type: type.to_s, text: text.to_s, card: card)
        end

        # @return [Boolean]
        def card?
          type == 'card'
        end

        # @return [Hash] the serde shape (+{type: text, text:}+ or +{type: card, card:, raw:}+)
        def to_h
          card? ? { 'type' => 'card', 'card' => card.to_h, 'raw' => text } : { 'type' => 'text', 'text' => text }
        end
      end

      # What {RubricCoverage.check} found. The Rust +rubric::Coverage+.
      #
      # +status+ is +pass+, +fail+ (a row failed or a rule went uncovered),
      # +missing+ (no scorecard), or +skipped+ (+skip_reason+ +no_rules+ or
      # +no_output+). +uncovered+, +failed+ and +fixed+ are rule ids in rubric
      # order; +claimed+ is the card's own overall claim.
      Coverage = Data.define(:status, :skip_reason, :rules, :covered, :uncovered, :failed, :fixed, :rows,
                             :failed_rows, :claimed) do
        def initialize(status:, rules:, skip_reason: nil, covered: 0, uncovered: [], failed: [], fixed: [], rows: 0,
                       failed_rows: 0, claimed: nil)
          super(status: status.to_s, skip_reason: skip_reason&.to_s, rules: Integer(rules), covered: Integer(covered),
                uncovered: uncovered.map(&:to_s).freeze, failed: failed.map(&:to_s).freeze,
                fixed: fixed.map(&:to_s).freeze, rows: Integer(rows), failed_rows: Integer(failed_rows),
                claimed: claimed&.to_s)
        end

        # @param hash [Hash] the serde shape
        # @return [Coverage]
        def self.from_h(hash)
          new(**hash.transform_keys(&:to_sym))
        end

        # The fraction of rules covered by a row that did not fail: 1.0 on a
        # skip (nothing to adhere to), 0.0 when the card is missing.
        #
        # @return [Float]
        def adherence
          case status
          when 'skipped' then 1.0
          when 'missing' then 0.0
          else rules.zero? ? 1.0 : (covered - failed.length).to_f / rules
          end
        end

        # @return [Hash] the serde shape; empty fields left out
        def to_h
          hash = { 'status' => status }
          hash['skip_reason'] = skip_reason if skip_reason
          hash.merge!('rules' => rules, 'covered' => covered)
          { 'uncovered' => uncovered, 'failed' => failed, 'fixed' => fixed }.each do |key, ids|
            hash[key] = ids.dup unless ids.empty?
          end
          hash.merge!('rows' => rows, 'failed_rows' => failed_rows)
          hash['claimed'] = claimed if claimed
          hash
        end

        # @return [String]
        def to_json(*args)
          to_h.to_json(*args)
        end
      end

      # The pure checker for a rule self-check: cuts a reply into prose and
      # scorecards, and audits a {Scorecard} against a {Rubric}. The Rust
      # +rubric::split+, +check+ and +check_output+.
      #
      # **What this measures.** Coverage says whether the model *reported*
      # compliance with every rule, not whether it complied. A model can mark
      # a rule +pass+ that it broke. Pair {Metrics.rubric_adherence} with a
      # judge ({Judge}, {Panel}) or a {Lint} pack for the second question.
      #
      # @example
      #   coverage = RubricCoverage.check_output(rubric, reply)
      #   coverage.status     # => "fail"
      #   coverage.uncovered  # => ["cite-numbers"]
      module RubricCoverage
        # Words that carry no signal when matching a row to a rule; the
        # open-design list (+memory-verify.ts+), kept as is so the two agree.
        STOPWORDS = %w[the and for with that this must should have from into when then than your over every check
                       verify rule future artifacts satisfy ensure].freeze

        module_function

        # Cuts +text+ into prose and scorecards, in order.
        #
        # A card is +<scorecard …>+ up to the next +</scorecard>+, matched
        # without regard to case, holding a JSON object. A block whose body
        # does not parse stays in the prose whole, and an open tag that never
        # closes leaves the rest of the reply as prose. Adjacent prose is
        # merged. Joining every segment's text gives back +text+.
        #
        # @param text [String]
        # @return [Array<Segment>]
        def split(text)
          text = text.to_s
          lower = text.downcase(:ascii)
          open = "<#{Rubric::SCORECARD_TAG}"
          close = "</#{Rubric::SCORECARD_TAG}>"
          out = []
          cursor = 0
          while cursor < text.length
            start = find_open(lower, open, cursor) or break
            gt = lower.index('>', start) or break
            finish = lower.index(close, gt + 1) or break
            block_end = finish + close.length
            push_text(out, text[cursor...start])
            raw = text[start...block_end]
            card = Scorecard.parse_body(text[(gt + 1)...finish])
            card ? out << Segment.new(type: 'card', text: raw, card: card) : push_text(out, raw)
            cursor = block_end
          end
          push_text(out, text[cursor..] || '')
          out
        end

        # @param text [String]
        # @return [Scorecard, nil] the first well-formed scorecard in +text+
        def find_scorecard(text)
          split(text).find(&:card?)&.card
        end

        # Audits +scorecard+ against +rubric+.
        #
        # - An empty rubric is +skipped+ (+no_rules+).
        # - No scorecard is +missing+, with every rule uncovered.
        # - Otherwise it is +fail+ when any row says +fail+ or any rule is
        #   uncovered, and +pass+ when neither. The card's own +status+ is
        #   reported in +claimed+ and has no effect.
        #
        # See {.covers?} for when a row covers a rule.
        #
        # @param rubric [Rubric]
        # @param scorecard [Scorecard, nil]
        # @return [Coverage]
        def check(rubric, scorecard)
          return Coverage.new(status: 'skipped', skip_reason: 'no_rules', rules: 0) if rubric.empty?

          total = rubric.rules.length
          return Coverage.new(status: 'missing', rules: total, uncovered: rubric.rules.map(&:id)) if scorecard.nil?

          uncovered = []
          failed = []
          fixed = []
          rubric.rules.each do |rule|
            rows = scorecard.rows.select { |row| covers?(row.rule, rule) }
            if rows.empty? then uncovered << rule.id
            elsif rows.any? { |r| r.status == 'fail' } then failed << rule.id
            elsif rows.any? { |r| r.status == 'fixed' } then fixed << rule.id
            end
          end
          failed_rows = scorecard.rows.count { |r| r.status == 'fail' }
          Coverage.new(status: failed_rows.positive? || !uncovered.empty? ? 'fail' : 'pass', rules: total,
                       covered: total - uncovered.length, uncovered: uncovered, failed: failed, fixed: fixed,
                       rows: scorecard.rows.length, failed_rows: failed_rows, claimed: scorecard.status)
        end

        # {.check} on the first scorecard in +output+; a nil output is
        # +skipped+ (+no_output+) unless the rubric is empty.
        #
        # @param rubric [Rubric]
        # @param output [String, nil]
        # @return [Coverage]
        def check_output(rubric, output)
          return check(rubric, nil) if rubric.empty?
          return Coverage.new(status: 'skipped', skip_reason: 'no_output', rules: rubric.rules.length) if output.nil?

          check(rubric, find_scorecard(output))
        end

        # Whether a row's text covers +rule+. Compared without regard to case,
        # a row covers a rule when:
        #
        # - its text is the rule's id;
        # - the rule's assertion (at least 5 characters) or check (at least 8)
        #   contains the row's text, or the row's text contains it; or
        # - they share at least two {.significant_words}.
        #
        # This is open-design's rule, lenient on purpose: models paraphrase
        # the rule they are scoring.
        #
        # @param row [String]
        # @param rule [RubricRule]
        # @return [Boolean]
        def covers?(row, rule)
          row_l = row.to_s.strip.downcase
          return false if row_l.empty?
          return true if row_l == rule.id.strip.downcase

          either = lambda do |text, min|
            t = text.strip.downcase
            t.length >= min && (row_l.include?(t) || t.include?(row_l))
          end
          return true if either.call(rule.assertion, 5) || either.call(rule.check, 8)

          rule_words = significant_words("#{rule.assertion} #{rule.check}")
          (significant_words(row) & rule_words).length >= 2
        end

        # The distinct significant words of +text+, in first-seen order: runs
        # of +a-z+, +0-9+ and CJK ideographs at least 4 characters long, not
        # in {STOPWORDS}.
        #
        # @param text [String]
        # @return [Array<String>]
        def significant_words(text)
          cleaned = text.to_s.downcase.gsub(/[^a-z0-9一-鿿[[:space:]]]/, ' ')
          cleaned.split(/[[:space:]]+/).select { |w| w.length >= 4 && !STOPWORDS.include?(w) }.uniq
        end

        # Finds +<scorecard+ followed by +>+ or whitespace, so +<scorecards>+
        # is not a card.
        #
        # @api private
        def find_open(lower, open, from)
          at = from
          while (start = lower.index(open, at))
            following = lower[start + open.length]
            return start if following && (following == '>' || following.match?(/[[:space:]]/))

            at = start + open.length
          end
          nil
        end

        # @api private
        def push_text(out, piece)
          return if piece.empty?

          if out.last && !out.last.card?
            out[-1] = Segment.new(type: 'text', text: out.last.text + piece)
          else
            out << Segment.new(type: 'text', text: piece)
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
