# frozen_string_literal: true

require_relative 'test_helper'
require 'json'

# The tagged stream parser against a critique-format grammar: the Rust
# crate's golden IRs, chunking independence, byte caps, CDATA, and soft
# versus fatal problems (cosmos-llm-rust-adapter/tests/tagged.rs).
class TestTagged < Minitest::Test
  T = Cosmos::Llm::Predict::Tagged
  RUST = File.expand_path('../../../rust/cosmos-llm-rust-adapter/tests', __dir__)
  HAPPY = File.read(File.join(RUST, 'fixtures/critique/happy.txt'), encoding: Encoding::UTF_8)

  def golden(name)
    JSON.parse(File.read(File.join(RUST, 'golden', "#{name}.json"), encoding: Encoding::UTF_8))
  end

  def scaled
    T::AttrType.scaled(0.0, T::AttrRef.new(tag: 'CRITIQUE_RUN', attr: 'scale'))
  end

  def at(name, type, required: false)
    T::AttrSpec.new(name: name, type: type, required: required)
  end

  # The open-design critique v1 format, as one grammar instance.
  def critique
    ordinal = T::AttrType.integer(1)
    count = T::AttrType.integer(0)
    roles = T::AttrType.one_of(%w[designer critic brand a11y copy])
    statuses = T::AttrType.one_of(%w[shipped below_threshold timed_out interrupted])
    run = T::TagSpec.children('CRITIQUE_RUN', %w[ROUND SHIP], max_count: 1, attrs: [
                                at('version', ordinal), at('maxRounds', ordinal), at('threshold', scaled),
                                at('scale', T::AttrType.number(1.0), required: true)
                              ])
    panelist = T::TagSpec.children('PANELIST', %w[NOTES ARTIFACT DIM MUST_FIX], max_bytes: 4096, attrs: [
                                     at('role', roles, required: true), at('score', scaled), at('must_fix', count)
                                   ])
    round_end = T::TagSpec.children('ROUND_END', ['REASON'], max_bytes: 4096, attrs: [
                                      at('n', ordinal, required: true), at('composite', scaled), at('must_fix', count),
                                      at('decision', T::AttrType.one_of(%w[continue ship]), required: true)
                                    ])
    ship = T::TagSpec.children('SHIP', %w[ARTIFACT SUMMARY], required_children: ['ARTIFACT'], requires: ['ROUND_END'],
                                                             max_count: 1, max_bytes: 4096,
                                                             attrs: [at('round', ordinal), at('composite', scaled),
                                                                     at('status', statuses)])
    T::Grammar.new(
      top: ['CRITIQUE_RUN'], required_top: ['CRITIQUE_RUN'], max_tag_bytes: 512,
      tags: [
        run,
        T::TagSpec.children('ROUND', %w[PANELIST ROUND_END], attrs: [at('n', ordinal, required: true)]),
        panelist,
        T::TagSpec.text('NOTES'),
        T::TagSpec.text('DIM', attrs: [at('name', T::AttrType.string, required: true),
                                       at('score', scaled, required: true)]),
        T::TagSpec.text('MUST_FIX'),
        T::TagSpec.raw('ARTIFACT', non_empty: true, attrs: [at('mime', T::AttrType.string, required: true)]),
        round_end,
        T::TagSpec.text('REASON'),
        ship,
        T::TagSpec.text('SUMMARY')
      ]
    )
  end

  # Feeds +input+ split at +cuts+ (sorted byte offsets), then finishes.
  # Returns the events, or the error raised.
  def parse_split(grammar, input, cuts)
    input = input.b
    parser = T::StreamParser.new(grammar)
    events = []
    from = 0
    (cuts + [input.bytesize]).each do |cut|
      events.concat(parser.feed(input.byteslice(from, cut - from)))
      from = cut
    end
    events.concat(parser.finish)
  rescue T::ParseError => e
    e
  end

  def parse(grammar, input)
    result = parse_split(grammar, input, [])
    raise result if result.is_a?(Exception)

    result
  end

  def parse_error(grammar, input)
    result = parse_split(grammar, input, [])
    assert_kind_of T::ParseError, result, input
    result
  end

  # Every single split point, one byte at a time, and many random multi-way
  # splits all give the same result as the whole input.
  def assert_split_independent(grammar, input)
    size = input.bytesize
    whole = parse_split(grammar, input, [])
    (0..size).each { |cut| assert_equal whole, parse_split(grammar, input, [cut]), "split at #{cut}" }
    assert_equal whole, parse_split(grammar, input, (1...size).to_a), 'byte at a time'
    rng = Random.new(size)
    200.times do |round|
      cuts = Array.new(rng.rand(1..40)) { rng.rand(0..size) }.sort
      assert_equal whole, parse_split(grammar, input, cuts), "round #{round}: #{cuts}"
    end
  end

  def warnings(events)
    events.grep(T::Warning).map { |w| [w.kind, w.warning.tag] }
  end

  def bodies(events)
    events.grep(T::Body).map(&:body)
  end

  def text_of(events, tag)
    events.grep(T::Close).select { |e| e.tag == tag && e.text }.map(&:text)
  end

  def test_the_critique_grammar_matches_the_rust_golden
    json = golden('critique_grammar')

    critique.validate!
    assert_equal json, critique.to_h
    assert_equal critique, T::Grammar.from_h(json)
    assert_equal critique, T::Grammar.from_json(JSON.generate(critique))
  end

  def test_the_fixture_events_match_the_rust_golden
    json = golden('critique_events')
    events = parse(critique, HAPPY)

    assert_equal json, events.map(&:to_h)
    assert_equal(events, json.map { |h| T.event_from_h(h) })
    assert_equal json, JSON.parse(JSON.generate(events.map(&:to_h)))
  end

  def test_the_fixture_parses_the_same_under_every_split
    assert_split_independent(critique, HAPPY)
  end

  def test_soft_problems_become_warnings
    assert_equal [%w[value_clamped DIM], %w[unknown_value PANELIST], %w[unknown_tag VIBES], %w[duplicate_tag SHIP]],
                 warnings(parse(critique, HAPPY))
  end

  def test_a_score_of_14_on_a_10_point_scale_is_clamped
    events = parse(critique, HAPPY)
    i = events.index { |e| e.is_a?(T::Warning) && e.kind == 'value_clamped' }

    assert_equal 'DIM.score = 14 was clamped to 10', events[i].warning.detail
    assert_equal 'DIM', events[i + 1].tag
    assert_equal 10, events[i + 1].attrs['score']

    # The scale comes from the run, not a constant.
    run = HAPPY.sub('scale="10"', 'scale="100"')

    refute_includes warnings(parse(critique, run)), %w[value_clamped DIM]
  end

  def test_closing_tag_look_alikes_inside_cdata_do_not_close_the_artifact
    events = parse(critique, HAPPY)

    assert_equal '<script>const s = "</ARTIFACT></SHIP><SUMMARY>hijack</SUMMARY>";</script>', bodies(events)[1]
    assert_equal ['Moved the wordmark, fixed contrast.'], text_of(events, 'SUMMARY')
    # Whitespace around a CDATA payload is layout, not content.
    assert bodies(events)[0].start_with?("\n<!doctype html>\n<h1>The Future")
    assert bodies(events)[0].end_with?("Request Access</a>\n      ")
  end

  def test_text_bodies_keep_markup_and_unwrap_cdata
    grammar = T::Grammar.new(top: ['a'], tags: [T::TagSpec.text('a')])

    assert_equal ['x < y <b>z</b> </ab> </a>!'],
                 text_of(parse(grammar, '<a>x < y <b>z</b> </ab> <![CDATA[</a>]]>!</a>'), 'a')
    assert_equal [" one \n  two"], text_of(parse(grammar, "<a>\n  <![CDATA[ one ]]>\n  <![CDATA[two]]>\n</a>"), 'a')
  end

  def test_caps_count_utf8_bytes_not_characters
    grammar = T::Grammar.new(top: ['a'], tags: [T::TagSpec.raw('a', max_bytes: 40)])
    # `<a>` + `</a>` is 7 bytes; 8 rockets are 8 characters but 32 bytes.
    fits = "<a>#{'🚀' * 8}</a>"

    assert_equal 39, fits.bytesize
    assert_equal ['🚀' * 8], bodies(parse(grammar, fits))

    # Nine rockets are only 16 characters of block, well under a 40
    # character cap, but 43 bytes.
    over = "<a>#{'🚀' * 9}</a>"

    assert_operator over.length, :<, 40
    assert_equal T::OversizeError.new(tag: 'a', limit: 40, offset: 0), parse_error(grammar, over)
    assert_split_independent(grammar, over)
    assert_split_independent(grammar, fits)
  end

  def test_an_unclosed_block_fails_while_it_is_still_buffering
    parser = T::StreamParser.new(critique)
    parser.feed('<CRITIQUE_RUN scale="10"><ROUND n="1"><PANELIST role="critic"><NOTES>')
    error = assert_raises(T::OversizeError) { 1000.times { parser.feed('日本語') } }

    assert_equal T::OversizeError.new(tag: 'PANELIST', limit: 4096, offset: 38), error
    # The parser stays failed.
    assert_equal error, assert_raises(T::OversizeError) { parser.feed('</NOTES>') }
    assert_equal error, assert_raises(T::OversizeError) { parser.finish }
  end

  def test_a_runaway_tag_token_is_capped
    long = "<CRITIQUE_RUN scale=\"10\"><ROUND n=\"1\" note=\"#{'x' * 600}\">"

    assert_equal T::OversizeError.new(tag: nil, limit: 512, offset: 25), parse_error(critique, long)
    # Outside every tag, an overlong `<…` is prose, not an error.
    prose = "<#{'y' * 600} #{HAPPY}"

    assert parse(critique, prose)
    assert_split_independent(critique, prose)
    assert_split_independent(critique, long)
  end

  def run_of(inner)
    "<CRITIQUE_RUN scale=\"10\">#{inner}</CRITIQUE_RUN>"
  end

  ROUND = '<ROUND n="1"><ROUND_END n="1" decision="ship"></ROUND_END></ROUND>'

  def test_envelope_and_structure_errors_are_fatal
    cases = {
      'Plan: <ROUND n="1"></ROUND>' => 'malformed reply at byte 6: <ROUND> appeared outside <CRITIQUE_RUN>',
      run_of('<SHIP><ARTIFACT mime="x">y</ARTIFACT></SHIP>') =>
        'malformed reply at byte 25: <SHIP> appeared before any </ROUND_END>',
      run_of('<ROUND n="1"><PANELIST role="critic"></ROUND>') =>
        'malformed reply at byte 62: </ROUND> does not close <PANELIST>',
      run_of('<ROUND n="1"><NOTES>x</NOTES></ROUND>') =>
        'malformed reply at byte 38: <NOTES> is not allowed inside <ROUND>',
      run_of("#{ROUND}<SHIP><SUMMARY>s</SUMMARY></SHIP>") => '<SHIP> has no <ARTIFACT>',
      run_of("#{ROUND}<SHIP><ARTIFACT mime=\"x\"> <![CDATA[ ]]> </ARTIFACT></SHIP>") =>
        '<ARTIFACT> at byte 97 is empty',
      run_of('<ROUND n="1" <PANELIST>') =>
        "malformed reply at byte 25: a tag has junk where an attribute or '>' belongs",
      run_of('<ROUND n="1"><PANELIST role="copy"><NOTES>x') =>
        'malformed reply at byte 60: <NOTES> was never closed',
      '<CRITIQUE_RUN scale="10"><ROUND n="1"><PANELIST role="copy"><NOTES><![CDATA[x' =>
        'malformed reply at byte 67: the reply ended inside a CDATA section',
      '<CRITIQUE_RUN scale="10"></CRITIQUE_R' => 'malformed reply at byte 25: the reply ended inside a tag',
      'No run at all.' => 'the reply has no <CRITIQUE_RUN>'
    }
    cases.each do |input, message|
      assert_equal message, parse_error(critique, input).message, input
      assert_split_independent(critique, input)
    end
  end

  def test_invalid_utf8_in_a_body_is_malformed
    grammar = T::Grammar.new(top: ['a'], tags: [T::TagSpec.text('a')])

    assert_equal 'malformed reply at byte 0: <a> holds invalid UTF-8', parse_error(grammar, "<a>\xFF</a>".b).message
  end

  def test_a_missing_outer_close_is_soft_unless_strict
    input = HAPPY.sub('</CRITIQUE_RUN>', '')
    events = parse(critique, input)

    assert_equal %w[unclosed_tag CRITIQUE_RUN], warnings(events).last
    assert_kind_of T::Close, events.last
    assert_equal 'CRITIQUE_RUN', events.last.tag
    assert_split_independent(critique, input)
  end

  def test_strict_mode_turns_the_first_warning_into_an_error
    parser = T::StreamParser.new(critique).strict!
    error = assert_raises(T::StrictError) { parser.feed(HAPPY) }
    warning = error.warning

    assert_equal 'value_clamped', warning.kind
    assert_equal 'DIM', warning.tag
    assert_equal 'DIM.score = 14 was clamped to 10', warning.detail
    assert_equal HAPPY.b.index('<DIM name="contrast" score="14">'), warning.offset
    assert error.message.start_with?('strict mode: DIM.score = 14')
    assert_raises(T::StrictError) { T::StreamParser.parse(critique, HAPPY, strict: true) }
  end

  def test_stray_text_warns_once_per_run_of_text
    grammar = T::Grammar.new(top: ['a'], tags: [T::TagSpec.children('a', ['b']), T::TagSpec.text('b')])
    input = '<a> one <![CDATA[two]]> three <b/> four <b></b></a>'

    assert_equal [4, 35], parse(grammar, input).grep(T::Warning).map(&:offset)
    assert_split_independent(grammar, input)
  end

  def test_attributes_are_typed_and_checked
    grammar = T::Grammar.new(top: ['t'], tags: [
                               T::TagSpec.text('t', attrs: [at('n', T::AttrType.integer(1, 3)),
                                                            at('f', T::AttrType.boolean),
                                                            at('x', T::AttrType.number),
                                                            at('need', T::AttrType.string, required: true)])
                             ])
    events = parse(grammar, %(<t n="9" f='true' x="NaN" extra="kept">body</t>))

    assert_equal %w[value_clamped invalid_attr missing_attr], warnings(events).map(&:first)
    assert_equal({ 'n' => 3, 'f' => true, 'extra' => 'kept' }, events[3].attrs)
  end

  def test_numbers_read_as_rust_reads_them
    grammar = T::Grammar.new(top: ['t'],
                             tags: [T::TagSpec.text('t',
                                                    attrs: [at('x', T::AttrType.number(0, 1e-6))])])
    read = lambda do |x|
      events = parse(grammar, %(<t x="#{x}"></t>))
      [events.grep(T::Warning).map { |w| w.warning.detail }, events.grep(T::Open).first.attrs['x']]
    end

    assert_equal [['t.x = 5 was clamped to 0.000001'], 1e-6], read.call('5.')
    assert_equal [['t.x = 0.5 was clamped to 0.000001'], 1e-6], read.call('.5')
    assert_equal [['t.x = 2 was clamped to 0.000001'], 1e-6], read.call('+2')
    assert_equal [['t.x = 1000 was clamped to 0.000001'], 1e-6], read.call('1e3')
    assert_equal [[], 1e-7], read.call('0.0000001')
    assert_equal [['t.x = "1_0" is not a valid number'], nil], read.call('1_0')
    assert_equal [['t.x = "0x1" is not a valid number'], nil], read.call('0x1')
  end

  def test_an_invalid_grammar_is_rejected_up_front
    error = assert_raises(T::GrammarError) { T::StreamParser.new(T::Grammar.new(top: ['nope'])) }

    assert_equal "invalid grammar: top-level tag 'nope' is not declared", error.message
  end

  def test_validate_names_the_first_problem
    message = lambda do |*tags|
      assert_raises(T::GrammarError) { T::Grammar.new(top: ['a'], tags: tags).validate! }.detail
    end
    bad_ref = T::AttrType.scaled(nil, T::AttrRef.new(tag: 'z', attr: 'n'))

    assert_equal "tag 'a' is declared twice", message.call(T::TagSpec.text('a'), T::TagSpec.text('a'))
    assert_equal "tag 'a' names undeclared 'b'", message.call(T::TagSpec.children('a', ['b']))
    assert_equal "tag 'a' requires child 'c' it does not allow",
                 message.call(T::TagSpec.children('a', ['b'], required_children: ['c']), T::TagSpec.text('b'),
                              T::TagSpec.text('c'))
    assert_equal "Text tag 'a' cannot have children",
                 message.call(T::TagSpec.new(name: 'a', body: 'text', children: ['a']))
    assert_equal "attribute 'a.s' refers to undeclared 'z'",
                 message.call(T::TagSpec.text('a', attrs: [at('s', bad_ref)]))
    assert_equal "top-level tag 'a' is not declared", message.call
    %w[a ROUND_END _x ns:tag a-b.c1].each { |name| assert T.tag_name?(name), name }
    ['', '1a', '-a', 'a b', 'é', 'a>'].each { |name| refute T.tag_name?(name), name }
  end

  def test_errors_round_trip_their_serde_shape
    [T::MalformedError.new('x', offset: 3), T::OversizeError.new(tag: nil, limit: 5, offset: 1),
     T::MissingError.new(tag: 'a', offset: 0), T::EmptyBodyError.new(tag: 'a', offset: 2),
     T::StrictError.new(T::ParserWarning.new(kind: 'unknown_tag', tag: 'x', detail: 'd', offset: 4)),
     T::GrammarError.new('g')].each do |error|
      assert_equal error, T::ParseError.from_h(JSON.parse(JSON.generate(error.to_h)))
    end
  end
end
