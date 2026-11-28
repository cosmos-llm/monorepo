# frozen_string_literal: true

require_relative 'tagged/errors'
require_relative 'tagged/events'
require_relative 'tagged/grammar'
require_relative 'tagged/stream_parser'

module Cosmos
  module Llm
    module Predict
      # A streaming parser for XML-ish tagged replies. The Ruby half of the
      # Rust +cosmos_llm_adapter::tagged+ module, with the same IRs and serde
      # shapes (Rust name in brackets):
      #
      # - {Grammar} [+TaggedGrammar+], {TagSpec}, {AttrSpec}, {AttrType},
      #   {AttrRef}: which tags a reply may hold and how each is read;
      # - {StreamParser} [+TaggedStreamParser+]: +feed+ / +finish+;
      # - {Open}, {Body}, {Close}, {Warning} [+TaggedEvent+] and
      #   {ParserWarning}: what the parser saw;
      # - {ParseError} [+TaggedParseError+] and its subclasses: why a reply
      #   could not be parsed.
      #
      # Some formats are easier for a model to write as tags than as JSON:
      # long free text, code, a whole HTML document. {Adapters::TaggedAdapter}
      # uses this parser for a signature's outputs, and
      # {Critique.parse_transcript} for a one-call critique run.
      #
      # @example
      #   grammar = Tagged::Grammar.new(
      #     top: ['review'],
      #     tags: [Tagged::TagSpec.children('review', %w[note file]),
      #            Tagged::TagSpec.text('note', attrs: [Tagged::AttrSpec.new(name: 'score',
      #                                                                     type: Tagged::AttrType.number(0, 10))]),
      #            Tagged::TagSpec.raw('file', max_bytes: 1 << 20)]
      #   )
      #   parser = Tagged::StreamParser.new(grammar)
      #   events = parser.feed('<review><note score="14">ok</no')
      #   events += parser.feed('te><file><![CDATA[</file>]]></file></review>')
      #   events += parser.finish
      #   events.grep(Tagged::Warning).first.kind  # => "value_clamped"
      #   events.grep(Tagged::Body).first.body     # => "</file>"
      module Tagged
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
