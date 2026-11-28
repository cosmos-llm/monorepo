# frozen_string_literal: true

require_relative 'test_helper'
require 'json'

# Lint rules, findings, the repair prompt and the lint metric, against the
# Rust crate's golden files.
class TestLint < Minitest::Test
  Lint = Cosmos::Llm::Evaluate::Lint
  Metrics = Cosmos::Llm::Evaluate::Metrics
  Prediction = Cosmos::Llm::Predict::Prediction
  GOLDEN = File.expand_path('../../../rust/cosmos-llm-rust-evaluate/tests/golden', __dir__)

  # The text the Rust test lints (tests/lint.rs, SLOP).
  SLOP = "Our platform is 10x faster with 99.99% uptime.\n" \
         "Feature one: lorem ipsum dolor sit amet.\n" \
         'Pricing: [insert pricing]. Contact {{email}}. TODO'

  def golden(name)
    JSON.parse(File.read(File.join(GOLDEN, "#{name}.json"), encoding: Encoding::UTF_8))
  end

  # The Rust long-line check: byte ranges past column 40.
  def sample_findings
    rule = Lint::Rule.new(id: 'long-line', severity: :p2, message: 'A line runs past 40 characters.',
                          fix: 'Break it up.')
    linter = Lint::Linter.default.with_check(rule) do |text|
      at = 0
      text.split("\n", -1).filter_map do |line|
        range = ((at + 40)...(at + line.bytesize)) if line.bytesize > 40
        at += line.bytesize + 1
        range
      end
    end
    linter.run(SLOP)
  end

  def test_the_default_pack_matches_the_rust_golden
    json = golden('lint_pack')

    assert_equal json, Lint::Pack.default.to_h
    assert_equal Lint::Pack.default, Lint::Pack.from_h(json)
    assert_equal json, JSON.parse(JSON.generate(Lint::Pack.from_h(json)))
  end

  def test_findings_match_the_rust_golden
    json = golden('lint_findings')

    assert_equal json, sample_findings.map(&:to_h)
    assert_equal(sample_findings, json.map { |h| Lint::Finding.from_h(h) })
    assert_equal 'long-line', sample_findings.last.id
  end

  def test_the_default_pack_catches_metrics_filler_and_placeholders
    findings = sample_findings

    assert_equal %w[invented-metric filler-copy unresolved-placeholder long-line], findings.map(&:id)
    assert_equal [2, 3, 3], findings.first(3).map(&:occurrences)
    assert_equal '10x faster', SLOP.byteslice(findings[0].start, findings[0].end - findings[0].start)
    assert_empty Lint::Linter.default.run('Builds take four minutes on a laptop. Todo lists sync across devices.')
  end

  def test_offsets_are_utf8_bytes_and_patterns_are_unicode_aware
    findings = Lint::Linter.default.run('Déploiement 10× faster. 正在 TODO')

    assert_equal '10× faster', findings[0].snippet
    assert_equal 'Déploiement '.bytesize, findings[0].start
    assert_equal findings[0].start + '10× faster'.bytesize, findings[0].end
    # (?u) makes \b Unicode-aware, as in Rust: "éTODO" has no word boundary.
    assert_empty Lint::Linter.new([Lint::Rule.new(id: 't', severity: :p0, patterns: ['\bTODO\b'], message: 'm')])
                             .run('éTODO')
  end

  def test_findings_render_p0_before_p1_with_counts
    linter = Lint::Linter.new([
                                Lint::Rule.new(id: 'hedge', severity: :p2, patterns: ['(?i)\barguably\b'],
                                               message: 'Hedging.'),
                                Lint::Rule.new(id: 'hype', severity: :p1, patterns: ['(?i)\brevolutionary\b'],
                                               message: 'Hype.'),
                                Lint::Rule.new(id: 'stub', severity: :p0, patterns: ['\bTBD\b'], message: 'A stub.',
                                               fix: 'Fill it in.')
                              ])
    findings = linter.run('Arguably a revolutionary tool. Price: TBD. Also revolutionary.').reverse
    prompt = Lint.repair_message(findings, 'page')

    p0 = prompt.index('[P0] stub')
    p1 = prompt.index('[P1] hype (2 occurrences)')
    p2 = prompt.index('[P2] hedge')
    assert p0 < p1 && p1 < p2, prompt
    assert_includes prompt, '1 P0 (must fix), 1 P1 (should fix), 1 P2 (nice to have).'
    assert_includes prompt, '  Fix: Fill it in.'
    assert_includes prompt, 'Re-emit the corrected page in your next reply.'
    assert prompt.start_with?("<lint target=\"page\">\n")
    assert prompt.end_with?("\n</lint>")
    assert_equal '', Lint.repair_message([], 'page')
  end

  def test_a_1kb_snippet_is_clipped_to_200_chars
    long = "{{#{'é' * 1024}}}"
    linter = Lint::Linter.new([Lint::Rule.new(id: 'template', severity: :p0, patterns: ['\{\{[^}]*\}\}'],
                                              message: 'Unrendered template.')])
    findings = linter.run(long)
    assert_equal 1028, findings[0].snippet.length

    line = Lint.repair_message(findings, 'reply').lines.find { |l| l.start_with?('  Snippet: `') }
    snippet = line.chomp.delete_prefix('  Snippet: `').delete_suffix('`')
    assert_equal Lint::SNIPPET_CHARS, snippet.length
    assert snippet.end_with?('…')
    assert_equal 'short line', Lint.clip("short\nline")
  end

  def test_bad_rules_fail_loudly
    error = assert_raises(Cosmos::Llm::Evaluate::ConfigurationError) do
      Lint::Linter.new([Lint::Rule.new(id: 'broken', severity: :p0, patterns: ['('], message: 'x')])
    end
    assert_includes error.message, "lint rule 'broken'"

    newer = Lint::Pack.default.with(v: 99)
    assert_raises(Cosmos::Llm::Evaluate::ConfigurationError) { Lint::Linter.from_pack(newer) }

    rule = Lint::Rule.from_h('id' => 'x', 'severity' => 'P1', 'patterns' => [], 'message' => 'm')
    assert_equal 'p1', rule.severity
    assert_raises(Cosmos::Llm::Evaluate::ConfigurationError) { Lint::Linter.new([rule]) }
    assert_raises(Cosmos::Llm::Evaluate::ConfigurationError) { Lint::Rule.new(id: 'x', severity: 'p9', message: 'm') }
  end

  def test_checks_written_in_code_skip_ranges_that_split_a_character
    rule = Lint::Rule.new(id: 'split', severity: :p1, message: 'm')
    linter = Lint::Linter.new([]).with_check(rule) { [0...1, 2..3, 0...99] }

    assert_empty linter.run('é')
    assert_equal 'éa', Lint::Linter.new([]).with_check(rule) { [0...3] }.run('éab').first.snippet
  end

  def test_lint_scores_as_a_metric_or_a_gate
    example = Cosmos::Llm::Predict::Example.new
    score = Metrics.lint(:copy)

    assert_in_delta 1.0, score.call(example, Prediction.new(copy: 'Plain words.'))
    assert_in_delta 0.0, score.call(example, Prediction.new(copy: 'TODO'))
    assert_in_delta 0.0, score.call(example, Prediction.new)

    rules = [{ 'id' => 'hype', 'severity' => 'p1', 'patterns' => ['(?i)amazing'], 'message' => 'Hype.' }]
    assert_in_delta 0.75, Metrics.lint(:copy, rules: rules).call(example, Prediction.new(copy: 'amazing'))
    assert_in_delta 1.0, Metrics.lint(:copy, rules: rules, gate: true).call(example, Prediction.new(copy: 'amazing'))
    assert_in_delta 0.0, Metrics.lint(:copy, gate: true).call(example, Prediction.new(copy: { 'a' => 'TODO' }))
  end
end
