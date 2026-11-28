# frozen_string_literal: true

require_relative 'test_helper'

# TaggedAdapter: one tag per field, read back with the streaming parser
# (cosmos-llm-rust-adapter/src/tagged_adapter.rs).
class TestTaggedAdapter < Minitest::Test
  P = Cosmos::Llm::Predict
  Adapter = P::Adapters::TaggedAdapter

  def setup
    @adapter = Adapter.new
    @signature = Cosmos::Llm::Signature.parse('question, context -> answer, score: number')
  end

  def test_format_instructions_show_every_output_tag
    text = @adapter.format_instructions(@signature)

    assert_includes text, "<answer>\n{answer, a string}\n</answer>"
    assert_includes text, "<score>\n{score, a number}\n</score>"
  end

  def test_inputs_render_in_field_order_and_skip_absent_fields
    text = @adapter.render_inputs(@signature, { context: %w[a b], question: 'Why?' })

    assert_equal "<question>\nWhy?\n</question>\n\n<context>\n[\"a\",\"b\"]\n</context>", text
    assert_equal "<question>\nWhy?\n</question>", @adapter.render_inputs(@signature, { question: 'Why?' })
  end

  def test_parse_reads_tags_ignores_prose_and_keeps_the_last_copy
    reply = "Sure! <b>bold</b>\n<answer>first</answer>\n<answer>\nFour,\nas in 4.\n</answer>\n" \
            "<score> 0.9 </score>\n<extra>x</extra>"

    assert_equal({ answer: "Four,\nas in 4.", score: 0.9 }, @adapter.parse(@signature, reply))
  end

  def test_cdata_keeps_a_value_holding_its_own_close_tag
    signature = Cosmos::Llm::Signature.parse('question -> code, lines: int')
    unwrapped = "Here you go.\n<code>\nif a < b { \"</code>\" }\n</code>\n<lines>1</lines>"

    # An unwrapped "</code>" ends the field early, leaving a stray close tag...
    assert_raises(P::ParseError) { @adapter.parse(signature, unwrapped) }
    # ...and CDATA keeps it whole.
    out = @adapter.parse(signature, "<code><![CDATA[if a < b { \"</code>\" }]]></code>\n<lines>1</lines>")

    assert_equal({ code: 'if a < b { "</code>" }', lines: 1 }, out)
  end

  def test_render_field_uses_cdata_only_when_needed
    assert_equal "<a>\nx < y\n</a>", Adapter.render_field('a', 'x < y')
    assert_equal '<a><![CDATA[</a> ]]]]><![CDATA[>]]></a>', Adapter.render_field('a', '</a> ]]>')
  end

  def test_a_reply_without_tags_is_a_parse_error_carrying_the_reply
    error = assert_raises(P::ParseError) { @adapter.parse(@signature, 'The answer is 4.') }

    assert_equal 'Expected field tags like <answer>...</answer> but found none in the response.', error.message
    assert_equal 'The answer is 4.', error.completion
  end

  def test_an_unclosed_field_and_an_oversize_field_are_parse_errors
    error = assert_raises(P::ParseError) { @adapter.parse(@signature, '<answer>cut off') }

    assert_equal 'malformed reply at byte 0: <answer> was never closed', error.message
    # Seven characters of body, but fourteen bytes: 31 bytes in all.
    error = assert_raises(P::ParseError) do
      Adapter.new(max_field_bytes: 20).parse(@signature, '<answer>ééééééé</answer>')
    end

    assert_equal '<answer> block at byte 0 exceeds 20 bytes', error.message
  end

  def test_demo_outputs_round_trip_through_parse_even_with_markup
    ["line one\nline two", 'use </answer> ]]> <![CDATA[ here'].each do |answer|
      demo = { answer: answer, score: 0.5 }
      text = @adapter.render_demo_outputs(@signature, demo)

      assert_equal demo, @adapter.parse(@signature, text), text
    end
  end

  def test_a_predict_call_runs_through_the_tagged_adapter
    client = FakeClient.new("<answer>\n4\n</answer>\n<score>1</score>")
    prediction = P::Predict.new(@signature, client: client, adapter: @adapter).call(question: '2+2?', context: [])

    assert_equal '4', prediction.answer
    assert_includes client.requests.first[:messages].first[:content], '<answer>'
  end
end
