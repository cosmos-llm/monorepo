# frozen_string_literal: true

require_relative 'test_helper'
require 'tmpdir'

# Dataset files: JSONL, JSON and YAML, in the Pydantic Evals case shape.
class TestDataset < Minitest::Test
  Dataset = Cosmos::Llm::Evaluate::Dataset

  JSONL = <<~JSONL
    {"name": "add", "inputs": {"question": "2+2?"}, "expected_output": {"answer": "4"}, "metadata": {"level": "easy"}}

    {"name": "chat", "inputs": ["Hi", "What is 3+3?"], "expected_output": "6"}
  JSONL

  YAML_TEXT = <<~YAML
    name: arithmetic
    cases:
      - name: add
        inputs:
          question: "2+2?"
        expected_output:
          answer: "4"
        metadata:
          level: easy
      - name: chat
        inputs:
          - Hi
          - What is 3+3?
        expected_output: "6"
  YAML

  def write(dir, name, text)
    File.join(dir, name).tap { |path| File.write(path, text) }
  end

  def test_the_same_cases_in_jsonl_yaml_and_json_load_identically
    Dir.mktmpdir do |dir|
      jsonl = Dataset.load(write(dir, 'arithmetic.jsonl', JSONL))
      yaml = Dataset.load(write(dir, 'arithmetic.yml', YAML_TEXT))
      json = Dataset.load(write(dir, 'arithmetic.json', JSON.generate(jsonl.cases.map(&:to_h))))

      assert_equal jsonl.cases, yaml.cases
      assert_equal jsonl.cases, json.cases
      assert_equal jsonl.examples.map(&:to_h), yaml.examples.map(&:to_h)
      assert_equal 'arithmetic', yaml.name
    end
  end

  def test_cases_map_to_examples
    dataset = Dataset.parse(JSONL, format: :jsonl)
    add, chat = dataset.examples

    assert_equal({ question: '2+2?' }, add.inputs)
    assert_equal({ answer: '4' }, add.labels)
    assert_equal({ input: ['Hi', 'What is 3+3?'] }, chat.inputs)
    assert_equal({ expected_output: '6' }, chat.labels)
    assert_predicate dataset.cases.last, :multi_turn?
    assert_equal({ 'level' => 'easy' }, dataset.cases.first.metadata)
    assert_equal 2, dataset.count
  end

  def test_flat_rows_use_the_given_input_keys
    dataset = Dataset.parse(%({"question": "2+2?", "answer": "4"}\n), format: :jsonl, inputs: [:question])

    assert_equal({ question: '2+2?' }, dataset.examples.first.inputs)
    assert_equal({ answer: '4' }, dataset.examples.first.labels)
  end

  def test_errors_name_the_line
    error = assert_raises(Cosmos::Llm::Evaluate::DatasetError) do
      Dataset.parse(%({"inputs": {}}\n{nope}\n), format: :jsonl, source: 'evals/x.jsonl')
    end
    assert_match(%r{evals/x\.jsonl:2: invalid JSON}, error.message)

    error = assert_raises(Cosmos::Llm::Evaluate::DatasetError) { Dataset.parse('[1]', format: :json) }
    assert_match(/case 1: expected an object/, error.message)
  end

  def test_yaml_is_loaded_safely
    assert_raises(Cosmos::Llm::Evaluate::DatasetError) do
      Dataset.parse("- !ruby/object:OpenStruct\n  a: 1\n", format: :yaml)
    end
    assert_raises(Cosmos::Llm::Evaluate::DatasetError) do
      Dataset.parse("- &a {inputs: {q: 1}}\n- *a\n", format: :yaml)
    end
  end

  def test_unknown_extension_and_missing_file
    assert_raises(Cosmos::Llm::Evaluate::DatasetError) { Dataset.load('cases.csv') }
    assert_raises(Cosmos::Llm::Evaluate::DatasetError) { Dataset.load('/nonexistent/cases.jsonl') }
  end

  def test_an_input_and_a_label_with_one_name_is_an_error
    assert_raises(Cosmos::Llm::Evaluate::DatasetError) do
      Dataset.parse('{"name": "x", "inputs": {"a": 1}, "expected_output": {"a": 2}}', format: :jsonl)
    end
  end

  def test_a_dataset_is_a_devset
    dataset = Dataset.parse(%({"inputs": {"question": "2+2?"}, "expected_output": {"answer": "4"}}\n), format: :jsonl)
    result = Cosmos::Llm::Evaluate.run(ScriptedProgram.new('2+2?' => '4'), dataset,
                                       metric: Cosmos::Llm::Evaluate::Metrics.exact_match(:answer))

    assert_in_delta 1.0, result.score
  end
end
