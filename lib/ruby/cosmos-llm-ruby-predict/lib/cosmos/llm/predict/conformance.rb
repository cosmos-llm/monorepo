# frozen_string_literal: true

require 'json'

require_relative 'errors'
require_relative 'tagged'
require_relative 'refine'
require_relative 'critique_transcript'

module Cosmos
  module Llm
    module Predict
      # A tagged output protocol: its grammar, how to prompt for it, and how
      # to tell a complete result. The Ruby half of the Rust
      # +cosmos_llm_predict::conformance::Protocol+.
      #
      # +render+ turns an example's inputs (a hash) into the messages to
      # send. +read+ gets every event of a reply that parsed and returns the
      # protocol's own reading as an +Evaluate::Conformance::Observation+:
      # its +result+, plus any warnings of its own (a composite that does not
      # add up, say). Parser warnings are added by {#observe}; +read+ does
      # not need to repeat them.
      #
      # @example
      #   grammar = Tagged::Grammar.new(top: ['answer'], tags: [Tagged::TagSpec.text('answer')])
      #   c = Cosmos::Llm::Evaluate::Conformance
      #   protocol = Protocol.new('answer', grammar,
      #                           render: ->(inputs) { [{ role: 'user', content: inputs[:question] }] },
      #                           read: lambda { |events|
      #                             done = events.any? { |e| e.is_a?(Tagged::Close) && e.tag == 'answer' }
      #                             done ? c::Observation.complete : c::Observation.new
      #                           })
      #   protocol.observe('<answer>4</answer>').clean_parse?  # => true
      class Protocol
        # @return [String] the name, used as the report's module
        attr_reader :name

        # @return [Tagged::Grammar]
        attr_reader :grammar

        # @param name [String]
        # @param grammar [Tagged::Grammar]
        # @param render [#call] inputs hash -> messages
        # @param read [#call] events -> +Evaluate::Conformance::Observation+
        def initialize(name, grammar, render:, read:)
          @name = name.to_s
          @grammar = grammar
          @render = render
          @read = read
        end

        # The one-call critique protocol for +panel+
        # ({Critique.critique_grammar}).
        #
        # The result is the +SHIP+ block the host accepted. It is complete
        # when every role on the panel reported in the round it ships;
        # otherwise the missing roles are named. Every panel warning the host
        # raised while re-scoring (a composite mismatch, a weak debate, a ship
        # for a round that never closed) counts as a warning, as its JSON.
        #
        # @param panel [Object] an +Evaluate::Panel+ (or its hash)
        # @param render [#call] inputs hash -> messages
        # @return [Protocol]
        def self.critique(panel, render:)
          evaluate = Cosmos::Llm::Predict.evaluate!
          panel = evaluate::Panel.from_h(panel) if panel.is_a?(Hash)
          read = ->(events) { read_critique(evaluate, panel, Critique.lower_transcript(panel, events)) }
          new('critique', Critique.critique_grammar(panel), render: render, read: read)
        end

        # @api private
        def self.read_critique(evaluate, panel, transcript)
          c = evaluate::Conformance
          warnings = [*transcript.warnings, *transcript.report.rounds.flat_map(&:warnings)]
          ship = transcript.ship
          result = if ship.nil?
                     c::ResultState.absent
                   else
                     round = transcript.report.rounds.find { |r| r.n == ship.round }
                     reported = round ? round.judgments.map(&:role) : []
                     missing = panel.judges.map(&:role).reject { |role| reported.include?(role) }
                     missing.empty? ? c::ResultState.complete : c::ResultState.incomplete(missing)
                   end
          c::Observation.new(warnings: warnings.map { |w| JSON.generate(w.to_h) }, result: result)
        end

        # @param inputs [Hash]
        # @return [Array<Hash>] the messages for +inputs+
        def render(inputs)
          @render.call(inputs)
        end

        # Drains +reply+ through a lenient parser and records what it saw.
        #
        # The parser's soft warnings come first, in stream order, then the
        # protocol's own. A reply that breaks the grammar's structure is a
        # +parse_error+, with the warnings seen before it kept.
        #
        # @param reply [String]
        # @return [Evaluate::Conformance::Observation]
        def observe(reply)
          c = Cosmos::Llm::Predict.evaluate!::Conformance
          events = []
          parse_error = nil
          begin
            parser = Tagged::StreamParser.new(@grammar)
            events.concat(parser.feed(reply.to_s))
            events.concat(parser.finish)
          rescue Tagged::GrammarError => e
            return c::Observation.errored(e.message)
          rescue Tagged::ParseError => e
            parse_error = e.message
          end
          warnings = events.grep(Tagged::Warning).map { |w| w.warning.to_s }
          seen = parse_error ? c::Observation.parse_failed(parse_error) : @read.call(events)
          seen.with(warnings: warnings + seen.warnings)
        end

        # @return [String]
        def inspect
          "#<#{self.class.name} #{@name}>"
        end
      end

      # Runs a {Protocol} against one model over a devset: protocol
      # conformance, the Ruby half of the Rust
      # +cosmos_llm_predict::conformance::Conformance+.
      #
      # Each example's inputs are rendered, sent with +client.completion+,
      # and the whole reply is drained through the protocol's parser. A
      # failed call is a +failed+ (+error+) row, so one bad example cannot
      # lose the report. The report feeds +Evaluate::Ratchet+ through
      # +Ratchet::DailyStat.from_report+, and {.record_health} marks the
      # model in a +Cosmos::Llm::ModelHealth+ when a run was not
      # protocol-clean.
      #
      # @example
      #   report = Conformance.new(protocol, client: client, model: 'mock-model').run(devset)
      #   report.summary  # => "mock-model on critique: 100.0% shipped, ..."
      class Conformance
        # How many examples run at once by default.
        DEFAULT_THREADS = 4

        # @return [Protocol]
        attr_reader :protocol

        # @param protocol [Protocol]
        # @param client [#completion, nil] defaults to the configured client
        # @param model [String, nil] sent as +model:+ with each request
        # @param model_id [String, nil] names the model in the report;
        #   defaults to +model+, else the client's +model+, else its class
        # @param threads [Integer] how many examples run at once; at least 1
        # @param params [Hash] more request parameters (+max_tokens:+, ...)
        def initialize(protocol, client: nil, model: nil, model_id: nil, threads: DEFAULT_THREADS, **params)
          @protocol = protocol
          @client = client
          @model = model
          @model_id = model_id
          @threads = [Integer(threads), 1].max
          @params = params
        end

        # @return [String] the model's name in the report
        def model_name
          return @model_id.to_s if @model_id
          return @model.to_s if @model

          c = client
          c.respond_to?(:model) && c.model ? c.model.to_s : c.class.name.to_s
        end

        # Runs one example: a failed call is an +error+, anything else is
        # what {Protocol#observe} saw in the reply.
        #
        # @param inputs [Hash]
        # @return [Evaluate::Conformance::Observation]
        def observe(inputs)
          request = { messages: @protocol.render(inputs), **@params }
          request[:model] = @model if @model
          @protocol.observe(text_of(client.completion(**request)))
        rescue StandardError => e
          Cosmos::Llm::Predict.evaluate!::Conformance::Observation.errored(e.message)
        end

        # Runs every example and classifies each row. Never raises for a
        # failing call.
        #
        # @param devset [Array<Example, Hash>]
        # @return [Evaluate::Conformance::Report]
        def run(devset)
          c = Cosmos::Llm::Predict.evaluate!::Conformance
          examples = devset.to_a
          rows = Array.new(examples.length)
          queue = Queue.new
          examples.each_with_index { |e, i| queue << [e, i] }
          workers = Array.new([@threads, examples.length].min) do
            Thread.new do
              loop do
                example, index = queue.pop(true)
                rows[index] = c::Row.from_observation(index, observe(inputs_of(example)))
              end
            rescue ThreadError
              nil
            end
          end
          workers.each(&:join)
          c::Report.new(model: model_name, module_name: @protocol.name, rows: rows)
        end

        # Marks +report.model+ in +health+ when a run had a protocol problem
        # (a degraded run, or one that ended with no result), with the first
        # such row's reason and detail and source +:conformance+. A report
        # whose only failures are failed calls marks nothing: those are the
        # provider's, for +ModelHealth#mark_failure+.
        #
        # @param health [Cosmos::Llm::ModelHealth]
        # @param report [Evaluate::Conformance::Report]
        # @param ttl [Numeric] seconds
        # @return [Cosmos::Llm::HealthMark, nil] the mark written, if any
        def self.record_health(health, report, ttl: 24 * 60 * 60)
          row = report.first_protocol_problem
          return nil unless row

          health.mark(report.model, source: :conformance, reason: row.outcome.reason_name,
                                    detail: row.outcome.detail, ttl: ttl)
        end

        private

        def client
          resolved = @client || Cosmos::Llm::Predict.settings.client
          raise ConfigurationError, 'Conformance needs a client: pass client: or configure Predict' unless resolved

          resolved
        end

        def inputs_of(example)
          return example.inputs if example.respond_to?(:inputs)

          example.to_h.transform_keys(&:to_sym)
        end

        def text_of(response)
          return response if response.is_a?(String)
          return response.text.to_s if response.respond_to?(:text)

          choice = response.respond_to?(:choices) ? Array(response.choices).first : nil
          message = choice.respond_to?(:message) ? choice.message : nil
          message.respond_to?(:content) ? message.content.to_s : ''
        end
      end
    end
  end
end
