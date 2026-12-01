# cosmos-llm-predict

Runs [cosmos-llm-signature](../cosmos-llm-ruby-signature) signatures against
language models.

An adapter renders the signature and its inputs into messages, the client sends
them, and the adapter parses the reply back into typed values. The result is a
`Prediction`.

## Installation

```ruby
gem 'cosmos-llm-predict'
```

## Usage

```ruby
require 'cosmos/llm'
require 'cosmos/llm/predict'

Cosmos::Llm::Predict.configure do |settings|
  settings.client = Cosmos::Llm::Client.new(:anthropic, model: 'claude-opus-4')
end

answer = Cosmos::Llm::Predict::Predict.new('question -> answer')
prediction = answer.call(question: 'What is 2+2?')

prediction.answer      # => '4'
prediction.completion  # => the raw model output
prediction.usage       # => { 'input_tokens' => 34, ... }
```

Anything responding to `completion(**params)` works as a client, so tests can
pass a double instead of hitting the network.

## Adapters

Three prompting strategies, same signature.

`ChatAdapter` (default) delimits fields with section headers:

```
[[ ## summary ## ]]
The document argues that ...

[[ ## confidence ## ]]
0.82

[[ ## done ## ]]
```

It asks less of the model than strict JSON — no escaping, no balanced braces,
multi-line prose needs no special handling — which makes it the safer default.

`JsonAdapter` asks for one JSON object. Where a provider supports native
structured output, it sends the signature's schema so the format is enforced
rather than requested:

```ruby
adapter = Cosmos::Llm::Predict::Adapters::JsonAdapter.new(native_structured_output: true)
Cosmos::Llm::Predict::Predict.new(Summarize, adapter: adapter)
```

The schema goes out as `response_format`, and the client lowers it for each
provider: OpenAI-compatible APIs get it as it is, Anthropic as
`output_config.format`, Gemini as `responseSchema`. When the client says its
provider has no structured output (`client.structured_output?` is false, as for
Cohere), the schema is left out and the call relies on the format instructions
and parse retries. The prompt describes the format either way, and parse
retries still run. `strict` is set only when every output field is required.

Extraction tolerates fenced code blocks and surrounding prose, since models add
both regardless of instructions.

`TaggedAdapter` puts each field inside its own tag, for long free text and
code that models escape badly inside JSON strings:

```
<summary>
The document argues that ...
</summary>
```

A value holding its own close tag goes in `<![CDATA[ … ]]>`, which
`TaggedAdapter.render_field` adds when needed. `max_field_bytes:` caps each
field in UTF-8 bytes. Replies are read with the streaming tagged parser below.

## Tagged replies

`Tagged::StreamParser` reads an XML-ish reply as it streams, driven by a
`Tagged::Grammar`: the tags, their typed attributes and children, which bodies
are raw payloads, and how many UTF-8 bytes each block may take. It is the Ruby
half of the Rust `cosmos_llm_adapter::tagged` module, and a grammar reads the
same from either.

```ruby
T = Cosmos::Llm::Predict::Tagged
grammar = T::Grammar.new(top: ['answer'], tags: [T::TagSpec.text('answer', max_bytes: 4096)])
parser = T::StreamParser.new(grammar)
events = parser.feed('Sure: <answer>4 <') + parser.feed(' 5</answer>') + parser.finish
events.last.text  # => "4 < 5"
```

- **Chunking does not matter.** Any split, down to one byte at a time, gives
  the same events and the same error at the same byte offsets.
- **Caps are bytes**, for complete blocks and for blocks still arriving, so
  CJK text and emoji cannot slip past a character count.
- **CDATA is opaque.** A payload holding `</ARTIFACT>` cannot close its own
  artifact.
- **Soft by default.** An unknown tag, a clamped number, a duplicate block or
  stray text is a `Tagged::Warning` event; `strict: true` (or `#strict!`)
  raises `Tagged::StrictError` instead. Structural problems raise a
  `Tagged::ParseError` subclass.

## Parse retries

When a reply cannot be parsed, the call is retried with the malformed output and
the parse error fed back as a correction turn. Models usually fix a format
mistake when shown it, and this costs one extra call rather than failing the run.
Set `settings.max_parse_retries` to control it (default 1).

## Retrying failures

`Cosmos::Llm::Predict.retryable?(error)` (and `Predict::Error#retryable?`)
says whether running the same call again could succeed, and
`Predict.retry_after(error)` gives the delay the provider asked for, if any.
A model error defers to the client's own classification, found through the
cause chain, so an exhausted quota or bad credentials are not retried while
a rate limit is. A model that is not a `Cosmos::Llm::Client` can raise a
`ClassifiedError`, or any error answering `retryable?`, to say the same. An
unknown model error and a `ParseError` are retryable; a `TruncatedError`,
`RefusedError` or `ConfigurationError` is not.

```ruby
begin
  predictor.call(question: 'q')
rescue StandardError => e
  raise unless Cosmos::Llm::Predict.retryable?(e)

  sleep(Cosmos::Llm::Predict.retry_after(e) || 1)
  retry
end
```

## Few-shot demonstrations

```ruby
demos = [Example.new(document: '...', summary: '...', confidence: 0.9)]
predictor = Cosmos::Llm::Predict::Predict.new(Summarize, demos: demos)
```

Demos are rendered as alternating user/assistant turns in the adapter's own
format, so they teach the output contract as well as the task.

## Caching

Evaluation loops and optimizers replay identical calls constantly. The cache
checks an in-process LRU, then a directory of JSON files keyed by a digest of the
request:

```ruby
cache = Cosmos::Llm::Predict::Cache.new(directory: '~/.cache/cosmos-llm')
Cosmos::Llm::Predict.configure { |settings| settings.cache = cache }

prediction.cached?  # => true on a repeat call
```

Entries are JSON, not marshalled objects — a cache directory is a file a later
process trusts, and JSON keeps arbitrary Ruby objects out of it.

The key covers the signature's instructions and fields, the adapter, and the
request, so changing any of them misses correctly. A client that answers
`identity` (an installed agent CLI from cosmos-llm-backend gives
`backend:<id>`) adds it to the key, so a reply is never served across
backends.

## Modules

`Predict` is one call. `Module` is the composable unit built from it:

```ruby
class Rag < Cosmos::Llm::Predict::Module
  def initialize
    super
    @generate = Cosmos::Llm::Predict::Predict.new('context, question -> answer')
  end

  def forward(question:)
    @generate.call(context: retrieve(question), question: question)
  end
end

Rag.new.named_predictors  # => { "generate" => #<Predict ...> }
```

`named_predictors` walks instance variables, arrays, and hashes to find every
nested predictor. That is what lets an optimizer install demonstrations into a
program without knowing its shape.

### ChainOfThought

Derives a signature with a `reasoning` field ahead of the declared outputs.
Because adapters render fields in order, the model reasons first and answers
after — the whole mechanism is field ordering.

```ruby
cot = Cosmos::Llm::Predict::ChainOfThought.new('question -> answer')
prediction = cot.call(question: 'If a train leaves at 3pm ...')
prediction.reasoning  # => 'The train travels for two hours, so ...'
```

### BestOfN

Samples a module at raised temperature and keeps the best-scoring result. A
threshold short-circuits the rest, so an easy input costs one call:

```ruby
sampler = Cosmos::Llm::Predict::BestOfN.new(predictor, n: 5, threshold: 1.0) do |_inputs, pred|
  valid_json?(pred.answer) ? 1.0 : 0.0
end
```

Attempts that raise are skipped rather than aborting the run.

### Refine

Re-runs a module with lint findings as feedback until no P0 finding is left.
Each repair round costs one call and no judge. The linter and the repair
prompt come from cosmos-llm-evaluate (`Evaluate::Lint`), which is loaded on
first use; this gem does not depend on it.

```ruby
copy = Cosmos::Llm::Predict::Predict.new(Cosmos::Llm::Predict.repair_inputs('brief -> copy'))
refine = Cosmos::Llm::Predict::Refine.new(copy, field: :copy, target: 'landing copy', max_rounds: 3)
prediction = refine.call(brief: 'a build tool')
prediction.refine_rounds    # => calls made
prediction.refine_clean     # => no P0 finding left
prediction.refine_findings  # => what is left, as hashes
```

`repair_inputs` adds optional `draft` and `feedback` inputs to a signature.
Out of rounds, the round with the fewest P0 findings is returned (the later
one on a tie). A failed first call raises; a failed repair call keeps the
draft in hand and sets `refine_error`.

### Critique

Runs an author, a weighted judge panel (`Evaluate::Panel` from
cosmos-llm-evaluate), and revisions until the panel ships a draft or the
rounds run out. Judges run concurrently; their must-fix items and notes go
back to the author as `feedback`. A judge whose reply is cut off, refused, or
unreadable gives no verdict: it is left out of the round with a
`judge_failed` warning, never scored as zero.

```ruby
judge = Cosmos::Llm::Predict::Predict.new(Cosmos::Llm::Predict::Critique.judge_signature)
critique = Cosmos::Llm::Predict::Critique.new(author, panel: panel, field: :copy,
                                              judges: { critic: judge, copy: judge })
result = critique.run(brief: 'a build tool')
result.report.status.type   # => "converged", "fallback" or "failed"
critique.call(brief: 'a build tool').critique  # the chosen draft, with the report
```

An `Evaluate::Judge` can be seated directly.

The other way to run a panel is one combined call: a model plays every judge
in a single tagged reply (`Critique.critique_grammar(panel)`, the open-design
critique v1 format), and the host reads it and re-scores every round itself.

```ruby
transcript = Cosmos::Llm::Predict::Critique.parse_transcript(panel, reply)
transcript.report.status.type  # decided by the host, whatever the model claimed
transcript.final_artifact      # the chosen round's artifact
```

A round counts only once its `ROUND_END` closes it, and a repeated round
number is ignored whole. A claimed composite that is off by more than 0.01 is
a `composite_mismatch` warning, and a `SHIP` for a round that never closed is
dropped with `round_not_open`. To read a reply as it streams, feed it to a
`Tagged::StreamParser` built on the grammar and pass the events to
`Critique.lower_transcript`.

### Conformance

`Conformance` measures whether a model follows a tagged output protocol, not
whether its answers are right. A `Protocol` is a grammar, a `render` lambda
(inputs to messages), and a `read` lambda (parsed events to an
`Evaluate::Conformance::Observation`). Each reply is drained whole through a
lenient parser, so a warning after the result still counts.

```ruby
protocol = Cosmos::Llm::Predict::Protocol.critique(panel, render: ->(inputs) { [{ role: 'user', content: inputs[:brief] }] })
report = Cosmos::Llm::Predict::Conformance.new(protocol, client: client, model: 'claude-sonnet-4-5').run(devset)
report.summary  # => "claude-sonnet-4-5 on critique: 90.0% shipped, 95.0% clean (...)"

health = Cosmos::Llm::ModelHealth.new
Cosmos::Llm::Predict::Conformance.record_health(health, report, ttl: 3600)
```

`record_health` marks the model degraded (source `conformance`) when a run had
a protocol problem; a failed call marks nothing, since it is the provider's.
Fallback routing (`Chat#with_fallbacks`) skips a marked model until the mark
expires. A failed call is a `failed` row, so `run` never raises for one.

## Development

```
rake test      # minitest
rake rubocop
rake doc       # yard
```

## License

MIT. Copyright (c) 2025 Durable Programming, LLC.
