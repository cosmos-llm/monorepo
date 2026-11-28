# frozen_string_literal: true

require 'json'
require 'cosmos/llm/observe'
require 'cosmos/llm/predict'
require_relative 'proposal'

module Cosmos
  module Llm
    module Memory
      # Distilling verified rules from user feedback (the Rust +distill+
      # module).
      #
      # Notes in the user's words ("the hero text was lorem ipsum again")
      # become rule drafts in the shape the self-check rubric reads: an
      # assertion, a +Check:+ line, and how it is verified. Two passes run:
      #
      # - {Distill.heuristic_rules} always runs: one draft per note, no model.
      # - The model pass ({Distill.signature}) generalizes related notes into
      #   fewer rules, names the notes each rule covers, and lists the notes
      #   that are one-off tweaks ("make THIS button green") rather than
      #   durable preferences.
      #
      # {Distill.merge} puts the model's drafts first and drops a heuristic
      # draft when a model draft has the same normalized assertion or covers
      # all its notes, and {RuleDistiller} also drops heuristic drafts for
      # one-off notes, rules already in memory, and anything past the cap.
      # When the model call fails (an error, a refusal, a reply cut off at
      # the token limit, a reply that does not parse) the heuristic drafts
      # are returned on their own, each with source +heuristic+, and the
      # failure is on the {Distillation}.
      #
      # Nothing here writes memory. A rule binds every later reply through
      # the rubric, and feedback is noisy, so each draft becomes a pending
      # +Cosmos::Llm::Evaluate::Proposals::Proposal+
      # ({Distillation#proposals}) for a +ReviewPolicy+ to decide, and
      # {Memory.apply_proposal} writes the approved ones.
      #
      # Unlike the Rust crate, {RuleDistiller} masks every note with a
      # +Cosmos::Llm::Observe::Redactor+ (the built-in rules by default)
      # before either pass reads it, so a secret in a feedback reason reaches
      # neither the model nor a draft.
      module Distill
        # How many notes one distillation reads. Later notes are dropped.
        MAX_NOTES = 24

        # How many drafts one distillation returns.
        MAX_RULES = 8

        # The longest note sent, in characters.
        MAX_NOTE_CHARS = 600

        # The longest assertion kept, in characters.
        MAX_ASSERTION_CHARS = 200

        # +verified_by+ when a draft gives none.
        DEFAULT_VERIFIED_BY = 'self-check scorecard'

        # The distillation format version.
        DISTILLATION_V = 1

        # Which pass drafted a rule.
        DRAFT_SOURCES = %i[heuristic llm].freeze

        # The signature's instructions. The same text as the Rust +INSTRUCTIONS+.
        INSTRUCTIONS = <<~TEXT.chomp
          You turn a user's feedback notes on an assistant's work into rules the assistant should verify its future output against.

          Generalize: when several notes point at the same problem, write one rule that covers them. Each rule has an assertion (what must be true of future output), a check (how to tell, concretely, by looking at the output), and verified_by (what does the checking, such as "self-check scorecard" or "lint").

          Some notes are one-off tweaks to a single artifact ("make THIS button green", "move the logo left"). They are not durable preferences: list their numbers under one_off and write no rule for them.

          Do not repeat a rule that is already in the existing rules.
        TEXT

        # The +rules+ output field's description.
        RULES_DESC = 'The rules, each an object {"assertion": "...", "check": "...", "verified_by": "...", ' \
                     '"notes": [numbers of the notes it covers]}. An empty array when no note calls for a rule.'

        # One note of feedback, in the user's words (the Rust
        # +FeedbackNote+). +id+ is where it came from, such as an observe
        # +Feedback+ id, and is the provenance of every rule drawn from it.
        # +verdict+ is +:positive+, +:neutral+, +:negative+ or nil.
        #
        # Serde shape: +{"id": "...", "text": "...", "verdict": "negative"}+,
        # with no verdict left out.
        FeedbackNote = Data.define(:id, :text, :verdict) do
          def initialize(id:, text:, verdict: nil)
            verdict = Distill.symbol(verdict, Observe::VERDICTS, 'verdict') unless verdict.nil?
            super(id: id.to_s.freeze, text: text.to_s.freeze, verdict: verdict)
          end

          # The note in a score's reason, with the score's id and verdict, or
          # nil when there is no reason. The reason is not masked here;
          # {RuleDistiller} masks it before use.
          #
          # @param feedback [Cosmos::Llm::Observe::Feedback]
          # @return [FeedbackNote, nil]
          def self.from_feedback(feedback)
            reason = feedback.reason && Text.trim(feedback.reason.to_s)
            return nil if reason.nil? || reason.empty?

            new(id: feedback.id, text: reason, verdict: feedback.verdict)
          end

          # @return [FeedbackNote] a copy with this verdict
          def with_verdict(verdict) = FeedbackNote.new(id: id, text: text, verdict: verdict)

          # @return [Hash] the Rust serde shape
          def to_h
            hash = { 'id' => id, 'text' => text }
            hash['verdict'] = verdict.to_s if verdict
            hash
          end

          # @return [String]
          def to_json(*args) = to_h.to_json(*args)

          # @param hash [Hash]
          # @return [FeedbackNote]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_s)
            new(id: h.fetch('id'), text: h.fetch('text'), verdict: h['verdict'])
          end
        end

        # A rule drafted from feedback (the Rust +RuleDraft+): what must be
        # true of future output, how to tell, what does the checking, which
        # pass drafted it ({DRAFT_SOURCES}), and the ids of the notes it came
        # from.
        RuleDraft = Data.define(:assertion, :check, :verified_by, :source, :notes) do
          def initialize(assertion:, check:, verified_by:, source:, notes: [])
            super(assertion: assertion.to_s.freeze, check: check.to_s.freeze, verified_by: verified_by.to_s.freeze,
                  source: Distill.symbol(source, DRAFT_SOURCES, 'draft source'),
                  notes: notes.map(&:to_s).uniq.freeze)
          end

          # @return [RuleDraft] a copy that also names these notes
          def from_notes(ids) = with(notes: (notes + ids.map(&:to_s)).uniq.freeze)

          # The normalized assertion two drafts must share to be the same
          # rule: lowercase alphanumeric words joined by single spaces.
          #
          # @return [String]
          def key = Distill.normalize(assertion)

          # The entry body: +Assertion:+, +Check:+ and +Verified by:+ lines.
          #
          # @return [String]
          def body = "Assertion: #{assertion}\nCheck: #{check}\nVerified by: #{verified_by}"

          # The +rule+ entry this draft becomes: the assertion as its name,
          # the check as its description, {#body} as its body, and source
          # +heuristic+ or +llm+.
          #
          # @return [MemoryEntry]
          def to_entry
            MemoryEntry.create(:rule, Text.cut(assertion, Extract::MAX_NAME_CHARS), body,
                               description: Text.cut(check, Extract::MAX_DESCRIPTION_CHARS), source: source)
          end

          # A pending proposal to write {#to_entry}, with a +feedback+ source
          # per note.
          #
          # @return [Cosmos::Llm::Evaluate::Proposals::Proposal]
          def to_proposal
            rationale = "rule distilled from #{notes.length} feedback note(s) (#{source} pass)"
            notes.reduce(Memory.entry_proposal(to_entry, rationale)) do |p, id|
              p.with_source(Cosmos::Llm::Evaluate::Proposals::SourceRef.new(kind: :feedback, id: id))
            end
          end

          # One element of the model's +rules+, read tolerantly, or nil
          # without an assertion. An object's keys match whatever their case
          # and punctuation (+verified_by+, +verifiedBy+, +Verified by+); a
          # string is read as +Assertion: / Check: / Verified by:+ lines, its
          # first line being the assertion when unlabelled. +notes+ (or
          # +from+) holds 1-based numbers into +notes+. A missing check
          # restates the assertion; a missing +verified_by+ is
          # {DEFAULT_VERIFIED_BY}.
          #
          # @param value [Object]
          # @param notes [Array<FeedbackNote>]
          # @return [RuleDraft, nil]
          def self.from_value(value, notes)
            assertion, check, verified_by, cited = Distill.read_rule(value)
            return nil if assertion.nil?

            assertion = Text.cut(Distill.collapse(assertion), MAX_ASSERTION_CHARS)
            return nil if assertion.empty?

            ids = cited.filter_map { |n| n >= 1 ? notes[n - 1]&.id : nil }
            new(assertion: assertion, check: Distill.collapse(check || Distill.default_check(assertion)),
                verified_by: Distill.collapse(verified_by || DEFAULT_VERIFIED_BY), source: :llm, notes: ids)
          end

          # @return [Hash] the Rust serde shape
          def to_h
            hash = { 'assertion' => assertion, 'check' => check, 'verified_by' => verified_by,
                     'source' => source.to_s }
            hash['notes'] = notes.dup unless notes.empty?
            hash
          end

          # @return [String]
          def to_json(*args) = to_h.to_json(*args)

          # @param hash [Hash]
          # @return [RuleDraft]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_s)
            new(assertion: h.fetch('assertion'), check: h.fetch('check'), verified_by: h.fetch('verified_by'),
                source: h.fetch('source'), notes: h.fetch('notes', []))
          end
        end

        # How the model pass went (the Rust +ModelPass+, tagged by
        # +status+): +:skipped+ (no notes, or a heuristic-only distiller),
        # +:succeeded+ with how many drafts parsed and how many elements of
        # +rules+ did not, or +:failed+ with an {Extract::FAILURE_KINDS}
        # +failure+ and its message.
        ModelPass = Data.define(:status, :drafts, :invalid, :failure, :message) do
          def initialize(status:, drafts: 0, invalid: 0, failure: nil, message: nil)
            status = Distill.symbol(status, %i[skipped succeeded failed], 'model pass status')
            failed = status == :failed
            super(status: status, drafts: Integer(drafts), invalid: Integer(invalid),
                  failure: failed ? Distill.symbol(failure, Extract::FAILURE_KINDS, 'failure kind') : nil,
                  message: failed ? message.to_s : nil)
          end

          # @return [ModelPass]
          def self.skipped = new(status: :skipped)

          # @return [ModelPass]
          def self.succeeded(drafts, invalid = 0) = new(status: :succeeded, drafts: drafts, invalid: invalid)

          # @return [ModelPass]
          def self.failed(failure, message) = new(status: :failed, failure: failure, message: message)

          # @return [Boolean]
          def succeeded? = status == :succeeded

          # @return [Boolean]
          def failed? = status == :failed

          # @return [Hash] the Rust serde shape
          def to_h
            case status
            when :skipped then { 'status' => 'skipped' }
            when :succeeded then { 'status' => 'succeeded', 'drafts' => drafts, 'invalid' => invalid }
            else { 'status' => 'failed', 'failure' => failure.to_s, 'message' => message }
            end
          end

          # @param hash [Hash]
          # @return [ModelPass]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_s)
            new(status: h.fetch('status'), drafts: h.fetch('drafts', 0), invalid: h.fetch('invalid', 0),
                failure: h['failure'], message: h['message'])
          end
        end

        # What one distillation produced (the Rust +Distillation+): the
        # drafts (model drafts first, at most the cap), how the model pass
        # went, what the call cost, the ids of notes past {MAX_NOTES}, the
        # ids of notes the model called one-off, and how many drafts were
        # dropped as already in memory (+known+) or past the cap.
        Distillation = Data.define(:v, :drafts, :model, :usage, :notes_dropped, :one_off, :known, :over_cap) do
          def initialize(drafts: [], model: ModelPass.skipped, v: DISTILLATION_V, usage: nil, notes_dropped: [], # rubocop:disable Naming/MethodParameterName
                         one_off: [], known: 0, over_cap: 0)
            super(v: v, drafts: drafts.freeze, model: model, usage: usage, notes_dropped: notes_dropped.freeze,
                  one_off: one_off.freeze, known: known, over_cap: over_cap)
          end

          # Every draft as a pending proposal. See {RuleDraft#to_proposal}.
          #
          # @return [Array<Cosmos::Llm::Evaluate::Proposals::Proposal>]
          def proposals = drafts.map(&:to_proposal)

          # @return [Hash] the Rust serde shape
          def to_h
            hash = { 'v' => v, 'drafts' => drafts.map(&:to_h), 'model' => model.to_h }
            hash['usage'] = Extract.usage_h(usage) if usage
            hash['notes_dropped'] = notes_dropped.dup unless notes_dropped.empty?
            hash['one_off'] = one_off.dup unless one_off.empty?
            hash.merge('known' => known, 'over_cap' => over_cap)
          end

          # @return [String]
          def to_json(*args) = to_h.to_json(*args)

          # @param hash [Hash]
          # @return [Distillation]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_s)
            new(v: h.fetch('v', DISTILLATION_V), drafts: h.fetch('drafts', []).map { |d| RuleDraft.from_h(d) },
                model: ModelPass.from_h(h.fetch('model')), usage: h['usage'] && Extract.usage_from_h(h['usage']),
                notes_dropped: h.fetch('notes_dropped', []), one_off: h.fetch('one_off', []),
                known: h.fetch('known', 0), over_cap: h.fetch('over_cap', 0))
          end
        end

        class << self
          # The +DistillRules+ signature: +existing_rules, notes -> rules,
          # one_off+, with {INSTRUCTIONS}. +one_off+ is optional.
          #
          # @return [Class] a +Cosmos::Llm::Signature+ subclass
          def signature
            @signature ||= Cosmos::Llm::Signature.build do
              instructions INSTRUCTIONS
              input :existing_rules, desc: 'Rules already in memory, one per line, or (none).'
              input :notes, desc: 'The feedback notes, numbered from 1.'
              output :rules, Array, desc: RULES_DESC
              output :one_off, Array, required: false,
                                      desc: 'Numbers of the notes that are one-off tweaks, or an empty array.'
            end
          end

          # A predictor for {signature} with the JSON adapter.
          #
          # @param client [Object, nil] the LLM client; defaults to predict's configured one
          # @param params [Hash] extra request parameters, such as +max_tokens:+
          # @return [Cosmos::Llm::Predict::Predict]
          def predictor(client: nil, **params)
            Cosmos::Llm::Predict::Predict.new(signature, client: client,
                                                         adapter: Cosmos::Llm::Predict::Adapters::JsonAdapter.new,
                                                         **params)
          end

          # The heuristic pass: one draft per non-empty note, its whitespace
          # collapsed and cut to {MAX_ASSERTION_CHARS} as the assertion, with
          # the check "Verify future artifacts satisfy: ...", source
          # +heuristic+. Notes that restate an earlier one (the same
          # normalized text) add their id to its draft.
          #
          # @param notes [Array<FeedbackNote>]
          # @return [Array<RuleDraft>]
          # @example
          #   note = Cosmos::Llm::Memory::Distill::FeedbackNote.new(id: 'n1', text: 'No lorem ipsum in hero text.')
          #   Cosmos::Llm::Memory::Distill.heuristic_rules([note]).first.check
          #   # => "Verify future artifacts satisfy: No lorem ipsum in hero text."
          def heuristic_rules(notes)
            notes.each_with_object([]) do |note, out|
              assertion = Text.cut(collapse(note.text), MAX_ASSERTION_CHARS)
              next if assertion.empty?

              draft = RuleDraft.new(assertion: assertion, check: default_check(assertion),
                                    verified_by: DEFAULT_VERIFIED_BY, source: :heuristic, notes: [note.id])
              at = out.index { |d| d.key == draft.key }
              if at
                out[at] = out[at].from_notes([note.id])
              else
                out << draft
              end
            end
          end

          # The model's drafts first, without repeats, then each heuristic
          # draft that no model draft beats. A model draft beats a heuristic
          # one when their normalized assertions match, or when it cites
          # every note the heuristic draft came from.
          #
          # @param llm [Array<RuleDraft>]
          # @param heuristic [Array<RuleDraft>]
          # @return [Array<RuleDraft>]
          def merge(llm, heuristic)
            out = []
            llm.each { |d| out << d unless out.any? { |o| o.key == d.key } }
            cited = out.flat_map(&:notes)
            rest = []
            heuristic.each do |d|
              covered = !d.notes.empty? && d.notes.all? { |n| cited.include?(n) }
              next if covered || (out + rest).any? { |o| o.key == d.key }

              rest << d
            end
            out + rest
          end

          # Lowercase alphanumeric words joined by single spaces.
          #
          # @param str [String]
          # @return [String]
          def normalize(str) = str.downcase.split(/[^[:alnum:]]+/).reject(&:empty?).join(' ')

          # @api private
          def collapse(str) = str.split(/\p{White_Space}+/).reject(&:empty?).join(' ')

          # @api private
          def default_check(assertion) = "Verify future artifacts satisfy: #{assertion}"

          # @api private
          def symbol(value, allowed, what)
            sym = value.to_s.to_sym
            raise ArgumentError, "unknown #{what} #{value.inspect}" unless allowed.include?(sym)

            sym
          end

          # Note numbers from +[1, "2", "#3"]+ or +"1, 2"+.
          #
          # @api private
          def numbers(value)
            case value
            when Array then value.filter_map { |v| number(v) }
            when String then value.split(/[, ]/).filter_map { |part| number(part) }
            else [number(value)].compact
            end
          end

          # The assertion, check, verified_by and cited note numbers of one
          # element of +rules+, or nils.
          #
          # @api private
          def read_rule(value)
            case value
            when Hash then read_object(value)
            when String then [*parse_labelled(value), []]
            else [nil, nil, nil, []]
            end
          end

          private

          def number(value)
            case value
            when Integer then value.negative? ? nil : value
            when String
              digits = Text.trim(value).sub(/\A#+/, '')
              digits.match?(/\A\d+\z/) ? digits.to_i : nil
            end
          end

          def label(key) = key.to_s.gsub(/[^A-Za-z0-9]/, '').downcase

          def read_object(obj)
            fields = obj.to_h { |k, v| [label(k), v] }
            text = lambda do |*keys|
              keys.each do |k|
                v = fields[k]
                next unless v.is_a?(String)

                v = Text.trim(v)
                return v unless v.empty?
              end
              nil
            end
            cited = fields.key?('notes') ? fields['notes'] : fields['from']
            [text.call('assertion', 'rule', 'statement'), text.call('check', 'how', 'test'),
             text.call('verifiedby', 'verification', 'verifier'), cited.nil? ? [] : numbers(cited)]
          end

          # +Assertion: / Check: / Verified by:+ lines, with or without
          # bullets and bold markers.
          def parse_labelled(str)
            found = {}
            first = nil
            Text.lines(str).each do |line|
              l = Text.trim(Text.trim(line).sub(/\A[-*•]+/, '')).gsub('**', '')
              next if l.empty?

              key, rest = l.split(':', 2)
              slot = rest && { 'assertion' => :a, 'rule' => :a, 'check' => :c, 'verifiedby' => :v,
                               'verification' => :v }[label(key)]
              if slot
                found[slot] = Text.trim(rest)
              else
                first ||= l
              end
            end
            [found[:a] || first, found[:c], found[:v]]
          end
        end

        # Distills rule drafts from feedback notes (the Rust
        # +RuleDistiller+). See {Distill}.
        #
        # @example
        #   notes = [Cosmos::Llm::Memory::Distill::FeedbackNote.new(id: 'n1', text: 'Never ship lorem ipsum.')]
        #   d = Cosmos::Llm::Memory::Distill::RuleDistiller.heuristic_only
        #                                                  .distill(Cosmos::Llm::Memory::MemorySnapshot.new, notes)
        #   d.model.status      # => :skipped
        #   d.proposals.length  # => 1
        class RuleDistiller
          # @return [Integer]
          attr_reader :cap
          # @return [Integer]
          attr_reader :max_notes

          # A distiller with the heuristic pass alone.
          #
          # @return [RuleDistiller]
          def self.heuristic_only(**) = new(heuristic_only: true, **)

          # @param predictor [#call, nil] any module taking {Distill.signature}'s
          #   inputs and returning +rules+ (and optionally +one_off+); defaults
          #   to {Distill.predictor} over +client+
          # @param client [Object, nil] the LLM client for the default predictor
          # @param cap [Integer] how many drafts are returned
          # @param max_notes [Integer] how many notes are read
          # @param redactor [Cosmos::Llm::Observe::Redactor, nil] masks each
          #   note before either pass reads it; nil sends notes as given
          # @param heuristic_only [Boolean] skip the model pass
          def initialize(predictor: nil, client: nil, cap: MAX_RULES, max_notes: MAX_NOTES,
                         redactor: Observe::Redactor.builtin, heuristic_only: false)
            @predictor = heuristic_only ? nil : predictor || Distill.predictor(client: client)
            @cap = cap
            @max_notes = max_notes
            @redactor = redactor
          end

          # Distills +notes+ against the rules in +existing+. Never raises: a
          # model failure is a failed {ModelPass} beside the heuristic drafts.
          #
          # @param existing [MemorySnapshot]
          # @param notes [Array<FeedbackNote>]
          # @return [Distillation]
          def distill(existing, notes)
            dropped = notes.drop(@max_notes).map(&:id)
            notes = notes.first(@max_notes).map { |n| mask(n) }.reject { |n| Text.trim(n.text).empty? }
            return Distillation.new(notes_dropped: dropped) if notes.empty?

            rules = existing.entries.select { |e| e.kind == :rule }
            pass = @predictor ? model_pass(rules, notes) : { model: ModelPass.skipped, drafts: [], one_off: [] }
            one_off = pass[:one_off]
            heuristic = Distill.heuristic_rules(notes).reject { |d| d.notes.all? { |n| one_off.include?(n) } }
            known = rules.map { |e| Distill.normalize(e.name) }
            merged = Distill.merge(pass[:drafts], heuristic)
            drafts = merged.reject { |d| known.include?(Distill.normalize(d.to_entry.name)) }
            Distillation.new(drafts: drafts.first(@cap), model: pass[:model], usage: pass[:usage],
                             notes_dropped: dropped, one_off: one_off, known: merged.length - drafts.length,
                             over_cap: [drafts.length - @cap, 0].max)
          end

          private

          def mask(note)
            return note unless @redactor

            note.with(text: @redactor.mask(note.text).first)
          end

          def model_pass(rules, notes)
            listed = rules.map { |e| "- #{e.name}" }
            prediction = @predictor.call(existing_rules: listed.empty? ? '(none)' : listed.join("\n"),
                                         notes: numbered(notes))
            usage = prediction.respond_to?(:usage) ? prediction.usage : nil
            read_prediction(prediction, notes).merge(usage: usage)
          rescue StandardError => e
            { model: ModelPass.failed(Extract.failure_kind(e), e.message), drafts: [], one_off: [] }
          end

          def read_prediction(prediction, notes)
            items = prediction[:rules]
            items = [] if items.nil?
            unless items.is_a?(Array)
              return { model: ModelPass.failed(:parse, "rules is not an array: #{items.to_json}"), drafts: [],
                       one_off: [] }
            end

            drafts = items.filter_map { |v| RuleDraft.from_value(v, notes) }
            one_off = Distill.numbers(prediction[:one_off]).filter_map { |n| n >= 1 ? notes[n - 1]&.id : nil }.uniq
            { model: ModelPass.succeeded(drafts.length, items.length - drafts.length), drafts: drafts,
              one_off: one_off }
          end

          def numbered(notes)
            notes.each_with_index.map do |n, i|
              verdict = { negative: ' [negative]', positive: ' [positive]' }.fetch(n.verdict, '')
              "#{i + 1}.#{verdict} #{Text.cut(Distill.collapse(n.text), MAX_NOTE_CHARS)}"
            end.join("\n")
          end
        end
      end
    end
  end
end
