# frozen_string_literal: true

require 'json'

require_relative 'critique'
require_relative 'tagged'

module Cosmos
  module Llm
    module Predict
      # The host side of a one-call critique: a model plays the whole panel in
      # a single tagged reply, and the host reads it with the streaming tagged
      # parser, then re-scores every round itself. The model's own composites
      # and ship decision are checked, never trusted. The Ruby half of the Rust
      # +critique_grammar+, +parse_transcript+ and +lower_transcript+.
      class Critique < Module
        # A ship claim the host accepted, because it names a round the host
        # closed: the round, the composite the model claimed (nil if none),
        # the shipped artifact, and the model's summary. The Rust +ShipClaim+.
        ShipClaim = Data.define(:round, :composite, :artifact, :summary) do
          def initialize(round:, artifact:, composite: nil, summary: '')
            super(round: Integer(round), composite: composite&.to_f, artifact: artifact.to_s, summary: summary.to_s)
          end

          # @param hash [Hash] the serde shape
          # @return [ShipClaim]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_s)
            new(round: h.fetch('round'), composite: h['composite'], artifact: h.fetch('artifact'),
                summary: h['summary'] || '')
          end

          # @return [Hash] the serde shape
          def to_h
            hash = { 'round' => round }
            hash['composite'] = composite unless composite.nil?
            hash['artifact'] = artifact
            hash['summary'] = summary unless summary.empty?
            hash
          end
        end

        # A one-call critique transcript, re-scored by the host. The Rust
        # +Transcript+:
        #
        # - +report+: the rounds as the host scored and decided them (an
        #   +Evaluate::CritiqueReport+). A claimed composite that is off is a
        #   +composite_mismatch+ warning on its round.
        # - +artifacts+: the last artifact a panelist emitted in each closed
        #   round, by round number.
        # - +ship+: the model's ship block, when it named a closed round.
        # - +warnings+: problems outside any closed round, such as a ship
        #   claim for a round that never closed, or a repeated round.
        # - +parser_warnings+: the parser's soft warnings, as it reported them.
        Transcript = Data.define(:report, :artifacts, :ship, :warnings, :parser_warnings) do
          def initialize(report:, artifacts: {}, ship: nil, warnings: [], parser_warnings: [])
            evaluate = Cosmos::Llm::Predict.evaluate!
            report = evaluate::CritiqueReport.from_h(report) if report.is_a?(Hash)
            ship = ShipClaim.from_h(ship) if ship.is_a?(Hash)
            warnings = warnings.map { |w| w.is_a?(evaluate::PanelWarning) ? w : evaluate::PanelWarning.from_h(w) }
            parser_warnings = parser_warnings.map do |w|
              w.is_a?(Tagged::ParserWarning) ? w : Tagged::ParserWarning.from_h(w)
            end
            super(report: report, artifacts: artifacts.to_h { |n, text| [Integer(n), text.to_s] }.sort.to_h.freeze,
                  ship: ship, warnings: warnings.freeze, parser_warnings: parser_warnings.freeze)
          end

          # @param hash [Hash] the serde shape
          # @return [Transcript]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_sym)
            new(**h.slice(*members))
          end

          # @param text [String] JSON
          # @return [Transcript]
          def self.from_json(text)
            from_h(JSON.parse(text))
          end

          # The artifact for the round the host chose: the ship block's when
          # it shipped that round, else that round's last panelist artifact.
          #
          # @return [String, nil]
          def final_artifact
            n = report.chosen
            return nil if n.nil?
            return ship.artifact if ship && ship.round == n

            artifacts[n]
          end

          # @return [Hash] the serde shape; empty fields left out, artifact
          #   keys as strings
          def to_h
            hash = { 'report' => report.to_h }
            hash['artifacts'] = artifacts.to_h { |n, text| [n.to_s, text] } unless artifacts.empty?
            hash['ship'] = ship.to_h if ship
            hash['warnings'] = warnings.map(&:to_h) unless warnings.empty?
            hash['parser_warnings'] = parser_warnings.map(&:to_h) unless parser_warnings.empty?
            hash
          end

          # @return [String]
          def to_json(*args)
            to_h.to_json(*args)
          end
        end

        # The statuses a +SHIP+ block may declare.
        SHIP_STATUSES = %w[shipped below_threshold timed_out interrupted].freeze

        class << self
          # The tagged format for a one-call critique run by +panel+: the
          # open-design critique v1 format.
          #
          # +<CRITIQUE_RUN scale=…>+ holds +<ROUND n=…>+ blocks and at most one
          # +<SHIP>+. A round holds +<PANELIST role=… score=…>+ blocks, with
          # +<DIM name=… score=…>+, +<MUST_FIX>+, +<NOTES>+ and a raw
          # +<ARTIFACT mime=…>+ inside, and ends with +<ROUND_END n=…
          # composite=… decision=…>+. Roles are the panel's; scores are capped
          # by the run's declared +scale+.
          #
          # @param panel [Object] an +Evaluate::Panel+ (or its hash)
          # @return [Tagged::Grammar]
          def critique_grammar(panel)
            panel = Cosmos::Llm::Predict.evaluate!::Panel.from_h(panel) if panel.is_a?(Hash)
            t = Tagged
            scaled = t::AttrType.scaled(0.0, t::AttrRef.new(tag: 'CRITIQUE_RUN', attr: 'scale'))
            ordinal = t::AttrType.integer(1)
            count = t::AttrType.integer(0)
            at = ->(name, type, required: false) { t::AttrSpec.new(name: name, type: type, required: required) }
            t::Grammar.new(
              top: ['CRITIQUE_RUN'], required_top: ['CRITIQUE_RUN'], max_tag_bytes: 512,
              tags: [
                t::TagSpec.children('CRITIQUE_RUN', %w[ROUND SHIP], max_count: 1, attrs: [
                                      at.call('version', ordinal), at.call('maxRounds', ordinal),
                                      at.call('threshold', scaled),
                                      at.call('scale', t::AttrType.number(1.0), required: true)
                                    ]),
                t::TagSpec.children('ROUND', %w[PANELIST ROUND_END], attrs: [at.call('n', ordinal, required: true)]),
                t::TagSpec.children('PANELIST', %w[NOTES ARTIFACT DIM MUST_FIX], attrs: [
                                      at.call('role', t::AttrType.one_of(panel.judges.map(&:role)), required: true),
                                      at.call('score', scaled), at.call('must_fix', count)
                                    ]),
                t::TagSpec.text('NOTES'),
                t::TagSpec.text('DIM', attrs: [at.call('name', t::AttrType.string, required: true),
                                               at.call('score', scaled, required: true)]),
                t::TagSpec.text('MUST_FIX'),
                t::TagSpec.raw('ARTIFACT', non_empty: true,
                                           attrs: [at.call('mime', t::AttrType.string, required: true)]),
                t::TagSpec.children('ROUND_END', ['REASON'], max_bytes: 4096, attrs: [
                                      at.call('n', ordinal, required: true), at.call('composite', scaled),
                                      at.call('must_fix', count),
                                      at.call('decision', t::AttrType.one_of(%w[continue ship]), required: true)
                                    ]),
                t::TagSpec.text('REASON'),
                t::TagSpec.children('SHIP', %w[ARTIFACT SUMMARY], required_children: ['ARTIFACT'],
                                                                  requires: ['ROUND_END'], max_count: 1, attrs: [
                                                                    at.call('round', ordinal),
                                                                    at.call('composite', scaled),
                                                                    at.call('status', t::AttrType.one_of(SHIP_STATUSES))
                                                                  ]),
                t::TagSpec.text('SUMMARY')
              ]
            )
          end

          # Parses a one-call critique reply with {.critique_grammar} and
          # lowers it with {.lower_transcript}.
          #
          # @param panel [Object] an +Evaluate::Panel+ (or its hash)
          # @param reply [String]
          # @param strict [Boolean] whether parser warnings raise
          # @return [Transcript]
          # @raise [Tagged::ParseError] for a reply that breaks the format
          def parse_transcript(panel, reply, strict: false)
            panel = Cosmos::Llm::Predict.evaluate!::Panel.from_h(panel) if panel.is_a?(Hash)
            lower_transcript(panel, Tagged::StreamParser.parse(critique_grammar(panel), reply, strict: strict))
          end

          # Lowers parsed critique events into rounds the host scores itself.
          #
          # - A round counts only once its +ROUND_END+ closes it. A +ROUND+
          #   whose number was already used is ignored whole, with a
          #   +round_not_open+ warning, so a late or repeated block cannot
          #   change a closed round.
          # - The host computes every composite and decision with +panel+. A
          #   +ROUND_END+ or +SHIP+ composite more than the panel's mismatch
          #   tolerance off is a +composite_mismatch+ warning on that round.
          # - A +SHIP+ for a round that never closed is dropped with
          #   +round_not_open+. Whether anything ships is the host's decision,
          #   made by +Panel#conclude+, whatever the model claimed.
          #
          # @param panel [Object] an +Evaluate::Panel+
          # @param events [Array<Tagged::Open, Tagged::Body, Tagged::Close, Tagged::Warning>]
          # @return [Transcript]
          def lower_transcript(panel, events)
            TranscriptLowering.new(panel).run(events)
          end
        end

        # The state {Critique.lower_transcript} keeps while it walks the events.
        #
        # @api private
        class TranscriptLowering
          def initialize(panel)
            @panel = panel
            @evaluate = Cosmos::Llm::Predict.evaluate!
            @closed = []
            @artifacts = {}
            @warnings = []
            @parser_warnings = []
            @used = []
            @round = nil
            @ignoring = false
            @panelist = nil
            @ship = nil
            @accepted = nil
          end

          def run(events)
            events.each do |event|
              case event
              when Tagged::Warning then @parser_warnings << event.warning
              when Tagged::Open then on_open(event.tag, event.attrs)
              when Tagged::Body then on_body(event) if event.tag == 'ARTIFACT'
              when Tagged::Close then on_close(event.tag, event.attrs, event.text.to_s.strip)
              end
            end
            Transcript.new(report: @panel.conclude(@closed), artifacts: @artifacts, ship: @accepted,
                           warnings: @warnings, parser_warnings: @parser_warnings)
          end

          private

          def on_open(tag, attrs)
            case tag
            when 'ROUND' then open_round(attrs)
            when 'PANELIST'
              return if @ignoring

              @panelist = { role: attrs['role'].to_s, score: number(attrs['score']), dims: {}, must_fix: [],
                            notes: +'' }
            when 'ROUND_END' then open_round_end(attrs)
            when 'SHIP'
              @ship = { round: ordinal(attrs['round']) || @closed.last&.n || 0, composite: number(attrs['composite']),
                        artifact: nil, summary: '' }
            end
          end

          def open_round(attrs)
            n = ordinal(attrs['n']) || 0
            if @used.include?(n)
              @warnings << @evaluate::PanelWarning.round_not_open(n)
              @ignoring = true
            else
              @used << n
              @ignoring = false
              @round = { n: n, judgments: [], artifact: nil, claimed: nil, warnings: [] }
            end
          end

          def open_round_end(attrs)
            return if @ignoring || @round.nil?

            @round[:claimed] = number(attrs['composite'])
            n = ordinal(attrs['n'])
            @round[:warnings] << @evaluate::PanelWarning.round_not_open(n || 0) unless n == @round[:n]
          end

          def on_body(event)
            if @ship
              @ship[:artifact] = event.body
            elsif !@ignoring && @panelist && @round
              @round[:artifact] = event.body
            end
          end

          def on_close(tag, attrs, text)
            case tag
            when 'DIM', 'MUST_FIX', 'NOTES' then panelist_detail(tag, attrs, text) unless @ignoring
            when 'SUMMARY' then @ship[:summary] = text if @ship
            when 'PANELIST' then close_panelist unless @ignoring
            when 'ROUND_END' then close_round unless @ignoring
            when 'ROUND'
              # A round with no ROUND_END never closed and does not count.
              @round = nil
              @panelist = nil
              @ignoring = false
            when 'SHIP' then close_ship
            end
          end

          def panelist_detail(tag, attrs, text)
            judgment = @panelist
            return if judgment.nil?

            case tag
            when 'DIM'
              name = attrs['name']
              score = number(attrs['score'])
              judgment[:dims][name] = score if name.is_a?(String) && score
            when 'MUST_FIX' then judgment[:must_fix] << text unless text.empty?
            when 'NOTES'
              return if text.empty?

              judgment[:notes] << "\n" unless judgment[:notes].empty?
              judgment[:notes] << text
            end
          end

          def close_panelist
            judgment = @panelist
            @panelist = nil
            @round[:judgments] << @evaluate::Judgment.new(**judgment) if judgment && @round
          end

          def close_round
            open = @round
            @round = nil
            return if open.nil?

            closed = @panel.close_round(open[:n], open[:judgments], warnings: open[:warnings])
            closed = with_claim(closed, open[:claimed]) if open[:claimed]
            @artifacts[open[:n]] = open[:artifact] if open[:artifact]
            @closed << closed
          end

          def close_ship
            open = @ship
            @ship = nil
            return if open.nil?

            i = @closed.index { |r| r.n == open[:round] }
            if i.nil?
              @warnings << @evaluate::PanelWarning.round_not_open(open[:round])
              return
            end
            @closed[i] = with_claim(@closed[i], open[:composite]) if open[:composite]
            @accepted = ShipClaim.new(round: open[:round], composite: open[:composite],
                                      artifact: open[:artifact].to_s, summary: open[:summary])
          end

          def with_claim(round, claimed)
            warning = @panel.check_claim(round, claimed)
            warning ? round.with(warnings: round.warnings + [warning]) : round
          end

          def number(value)
            value.is_a?(Numeric) ? value.to_f : nil
          end

          def ordinal(value)
            value.is_a?(Integer) && value.between?(0, (2**32) - 1) ? value : nil
          end
        end
        private_constant :TranscriptLowering
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
