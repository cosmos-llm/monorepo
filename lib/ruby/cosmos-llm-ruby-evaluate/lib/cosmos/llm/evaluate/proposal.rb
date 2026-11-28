# frozen_string_literal: true

require 'json'

require 'cosmos/llm/observe'

require_relative 'errors'

module Cosmos
  module Llm
    module Evaluate
      # A proposal could not be applied; the Rust +ProposalError+.
      class ProposalError < Error
        # @return [String] the proposal's id
        attr_reader :id

        def initialize(message, id:)
          @id = id
          super(message)
        end
      end

      # The proposal was rejected.
      class ProposalRejectedError < ProposalError; end

      # The proposal's last review did not say apply.
      class ProposalNotApprovedError < ProposalError; end

      # The patch does not fit the target: demos applied as text, or text as demos.
      class ProposalWrongPatchError < ProposalError; end

      # Proposals: suggested changes with provenance, gated by review or by an
      # evaluation. The Ruby half of the Rust +cosmos_llm_evaluate::proposal+
      # module, with the same serde shapes and content-derived ids.
      #
      # A {Proposal} is data: what it changes ({Target}), the change
      # ({Patch}), why, where the idea came from ({SourceRef}s, usually a
      # cosmos-llm-observe +SourcePacket+ or eval record), a confidence, and a
      # state (+pending+, +applied+, +rejected+ with a reason). Whoever
      # drafts proposals (a predict signature, an optimizer, a person) is
      # outside this module.
      #
      # A {ReviewPolicy} decides whether one may be applied without a person:
      #
      # - +manual+: always needs review.
      # - +auto_if_trusted+: applies when any source is on the trusted list.
      # - +auto_if_eval_delta+: runs the devset without and with the patch
      #   ({.gate}) and applies only when the score rises by at least
      #   +min_delta+; otherwise rejects. Both scores are recorded on the
      #   {Review}. This is the hook an optimizer plugs into.
      #
      # Applying is idempotent by proposal id. {Proposal#apply_text} writes
      # provenance lines (+Source packet: …+, +Proposal: …+) under the
      # patched text and skips lines already there. {Book} keeps proposals by
      # id and never lets a resubmission reset a decided one.
      module Proposals
        # The proposal format version.
        PROPOSAL_V = 1

        # The book format version.
        PROPOSAL_BOOK_V = 1

        # The tolerance on an eval delta, so that 0.82 - 0.80 clears 0.02.
        DELTA_EPSILON = 1e-9

        # What a source can be: the Rust +SourceKind+.
        SOURCE_KINDS = %i[packet run record feedback proposal].freeze

        # A review's verdict: the Rust +GateDecision+.
        DECISIONS = %i[apply reject needs_review].freeze

        # @api private
        def self.enum(value, allowed, what)
          sym = value.to_s.to_sym
          return sym if allowed.include?(sym)

          raise ConfigurationError, "unknown #{what} #{value.inspect} (expected one of #{allowed.join(', ')})"
        end

        # @api private
        # Rust's +f64+ +Display+: +1+ for 1.0, +0.02+ for 0.02.
        def self.number(value)
          value == value.to_i ? value.to_i.to_s : value.to_s
        end

        # What a proposal changes; the Rust +ProposalTarget+, tagged by
        # +type+: +memory+ and +skill+ name an +id+, +instructions+ and
        # +demos+ a +signature+.
        Target = Data.define(:type, :name) do
          def initialize(type:, name:)
            super(type: Proposals.enum(type, %i[memory skill instructions demos], 'proposal target'), name: name.to_s)
          end

          # @return [Target] a memory entry (cosmos-llm-memory)
          def self.memory(id)
            new(type: :memory, name: id)
          end

          # @return [Target]
          def self.skill(id)
            new(type: :skill, name: id)
          end

          # @return [Target] a signature's instructions
          def self.instructions(signature)
            new(type: :instructions, name: signature)
          end

          # @return [Target] a signature's demos
          def self.demos(signature)
            new(type: :demos, name: signature)
          end

          # @param hash [Hash]
          # @return [Target]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_s)
            new(type: h.fetch('type'), name: h['id'] || h.fetch('signature'))
          end

          # @return [String] +id+ or +signature+
          def field
            %i[memory skill].include?(type) ? 'id' : 'signature'
          end

          # @return [Hash] the serde shape
          def to_h
            { 'type' => type.to_s, field => name }
          end
        end

        # The change; the Rust +Patch+, tagged by +type+: +replace+ and
        # +append+ carry +text+, +demos+ a list of field-value hashes.
        Patch = Data.define(:type, :text, :demos) do
          def initialize(type:, text: nil, demos: nil)
            type = Proposals.enum(type, %i[replace append demos], 'patch')
            super(type: type, text: type == :demos ? nil : text.to_s,
                  demos: type == :demos ? Array(demos).map { |d| Observe.plain_json(d) }.freeze : nil)
          end

          # @return [Patch]
          def self.replace(text)
            new(type: :replace, text: text)
          end

          # @return [Patch]
          def self.append(text)
            new(type: :append, text: text)
          end

          # @return [Patch]
          def self.demos(demos)
            new(type: :demos, demos: demos)
          end

          # @param hash [Hash]
          # @return [Patch]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_s)
            new(type: h.fetch('type'), text: h['text'], demos: h['demos'])
          end

          # @return [Hash] the serde shape
          def to_h
            type == :demos ? { 'type' => 'demos', 'demos' => demos } : { 'type' => type.to_s, 'text' => text }
          end
        end

        # Where a proposal's idea came from; the Rust +SourceRef+.
        SourceRef = Data.define(:kind, :id) do
          def initialize(kind:, id:)
            super(kind: Proposals.enum(kind, SOURCE_KINDS, 'source kind'), id: id.to_s)
          end

          # @param hash [Hash]
          # @return [SourceRef]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_s)
            new(kind: h.fetch('kind'), id: h.fetch('id'))
          end

          # @return [String] the provenance line, e.g. +Source packet: 3f2a…+
          def line
            "Source #{kind}: #{id}"
          end

          # @return [Hash] the serde shape
          def to_h
            { 'kind' => kind.to_s, 'id' => id }
          end
        end

        # Who may apply a proposal without a person; the Rust +ReviewPolicy+,
        # tagged by +type+: +manual+, +auto_if_eval_delta+ (+min_delta+, in
        # score units: 0.02 is two points) or +auto_if_trusted+ (+sources+,
        # trusted source ids).
        ReviewPolicy = Data.define(:type, :min_delta, :sources) do
          def initialize(type:, min_delta: nil, sources: nil)
            type = Proposals.enum(type, %i[manual auto_if_eval_delta auto_if_trusted], 'review policy')
            super(type: type, min_delta: type == :auto_if_eval_delta ? Float(min_delta) : nil,
                  sources: type == :auto_if_trusted ? Array(sources).map(&:to_s).freeze : nil)
          end

          # @return [ReviewPolicy]
          def self.manual
            new(type: :manual)
          end

          # @return [ReviewPolicy]
          def self.auto_if_eval_delta(min_delta)
            new(type: :auto_if_eval_delta, min_delta: min_delta)
          end

          # @return [ReviewPolicy]
          def self.auto_if_trusted(sources)
            new(type: :auto_if_trusted, sources: sources)
          end

          # @param hash [Hash]
          # @return [ReviewPolicy]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_s)
            new(type: h.fetch('type'), min_delta: h['min_delta'], sources: h['sources'])
          end

          # Decides without an evaluation: +manual+ and an eval gate with no
          # scores need review; +auto_if_trusted+ applies when a source is
          # trusted.
          #
          # @param proposal [Proposal]
          # @return [Review]
          def review(proposal)
            decision, detail = case type
                               when :manual then [:needs_review, 'manual review']
                               when :auto_if_eval_delta then [:needs_review, 'needs an evaluation']
                               else trusted_review(proposal)
                               end
            Review.new(policy: self, decision: decision, detail: detail)
          end

          # @api private
          def trusted_review(proposal)
            trusted = proposal.provenance.find { |s| sources.include?(s.id) }
            trusted ? [:apply, "trusted source #{trusted.id}"] : [:needs_review, 'no trusted source']
          end

          # Decides from the scores of the program without (+baseline+) and
          # with (+candidate+) the patch. Policies other than
          # +auto_if_eval_delta+ record the scores and need review.
          #
          # @param baseline [Float]
          # @param candidate [Float]
          # @return [Review]
          def review_scores(baseline, candidate)
            delta = candidate.to_f - baseline.to_f
            shown = format('%+.4f', delta)
            decision, detail = if type != :auto_if_eval_delta
                                 [:needs_review, "eval delta #{shown}; policy is not eval-gated"]
                               elsif delta + DELTA_EPSILON >= min_delta
                                 [:apply, "eval delta #{shown} >= #{Proposals.number(min_delta)}"]
                               else
                                 [:reject, "eval delta #{shown} < #{Proposals.number(min_delta)}"]
                               end
            Review.new(policy: self, decision: decision, baseline: baseline, candidate: candidate, detail: detail)
          end

          # As {#review_scores}, from two evaluation results.
          #
          # @param baseline [Result]
          # @param candidate [Result]
          # @return [Review]
          def review_results(baseline, candidate)
            review_scores(baseline.score, candidate.score)
          end

          # @return [Hash] the serde shape
          def to_h
            case type
            when :auto_if_eval_delta then { 'type' => 'auto_if_eval_delta', 'min_delta' => min_delta }
            when :auto_if_trusted then { 'type' => 'auto_if_trusted', 'sources' => sources }
            else { 'type' => 'manual' }
            end
          end
        end

        # What a policy decided, and on what evidence; the Rust +Review+.
        Review = Data.define(:policy, :decision, :baseline, :candidate, :detail) do
          def initialize(policy:, decision:, detail:, baseline: nil, candidate: nil)
            policy = ReviewPolicy.from_h(policy) if policy.is_a?(Hash)
            super(policy: policy, decision: Proposals.enum(decision, DECISIONS, 'gate decision'),
                  baseline: baseline&.to_f, candidate: candidate&.to_f, detail: detail.to_s)
          end

          # @param hash [Hash]
          # @return [Review]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_s)
            new(policy: h.fetch('policy'), decision: h.fetch('decision'), baseline: h['baseline'],
                candidate: h['candidate'], detail: h.fetch('detail'))
          end

          # @return [Float, nil] +candidate - baseline+, when both are known
          def delta
            baseline && candidate ? candidate - baseline : nil
          end

          # @return [Hash] the serde shape
          def to_h
            { 'policy' => policy.to_h, 'decision' => decision.to_s, 'baseline' => baseline, 'candidate' => candidate,
              'detail' => detail }.compact
          end
        end

        # A suggested change; the Rust +Proposal+. See {Proposals}.
        #
        # Mutable, as in Rust: {#decide}, {#approve}, {#reject} and the
        # +apply_*+ methods change its state.
        #
        # @example
        #   p = Proposal.new(Target.memory('deploys'), Patch.append('Deploys need a green CI run.'),
        #                    'the run waited on CI twice').with_source(SourceRef.new(kind: :packet, id: 'pk-1'))
        #   p.decide(ReviewPolicy.manual.review(p))
        #   p.approve
        #   once = p.apply_text('Deploy from main.')
        #   p.apply_text(once) == once  # => true
        class Proposal
          # @return [Integer] {PROPOSAL_V}
          attr_reader :v
          # @return [String] by default a hash of the target and patch, so
          #   the same suggestion made twice is one proposal
          attr_reader :id
          # @return [Target]
          attr_reader :target
          # @return [Patch]
          attr_reader :patch
          # @return [String] why
          attr_reader :rationale
          # @return [Array<SourceRef>] where the idea came from
          attr_reader :provenance
          # @return [Float, nil] how sure the proposer is, 0.0..1.0
          attr_reader :confidence
          # @return [Symbol] +:pending+, +:applied+ or +:rejected+
          attr_reader :state
          # @return [String, nil] why it was rejected
          attr_reader :reason
          # @return [Review, nil] the latest review
          attr_reader :review

          # The first 16 hex characters of the observe event id over the
          # target and patch JSON, as Rust computes it.
          #
          # @return [String]
          def self.content_id(target, patch)
            body = JSON.generate({ 'target' => target.to_h, 'patch' => patch.to_h })
            Observe.event_id('proposal', 'proposal', body)[0, 16]
          end

          # A pending proposal with a content-derived id.
          #
          # @param target [Target]
          # @param patch [Patch]
          # @param rationale [String]
          # @param id [String, nil] overrides the content-derived id
          def initialize(target, patch, rationale = '', id: nil)
            @v = PROPOSAL_V
            @target = target.is_a?(Target) ? target : Target.from_h(target)
            @patch = patch.is_a?(Patch) ? patch : Patch.from_h(patch)
            @id = (id || self.class.content_id(@target, @patch)).to_s
            @rationale = rationale.to_s
            @provenance = []
            @confidence = nil
            @state = :pending
            @reason = nil
            @review = nil
          end

          # @param hash [Hash] the serde shape
          # @return [Proposal]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_s)
            p = new(h.fetch('target'), h.fetch('patch'), h.fetch('rationale', ''), id: h.fetch('id'))
            p.restore(h)
            p
          end

          # @api private
          def restore(hash)
            @v = Integer(hash.fetch('v', PROPOSAL_V))
            @provenance = Array(hash['provenance']).map { |s| SourceRef.from_h(s) }
            @confidence = hash['confidence']&.to_f
            @state = Proposals.enum(hash.fetch('state', 'pending'), %i[pending applied rejected], 'proposal state')
            @reason = @state == :rejected ? hash.fetch('reason').to_s : nil
            @review = hash['review'] && Review.from_h(hash['review'])
          end

          # Adds a source, once.
          #
          # @param source [SourceRef]
          # @return [self]
          def with_source(source)
            source = SourceRef.from_h(source) if source.is_a?(Hash)
            @provenance << source unless @provenance.include?(source)
            self
          end

          # Sets the confidence, clamped to 0.0..1.0.
          #
          # @return [self]
          def with_confidence(confidence)
            @confidence = Float(confidence).clamp(0.0, 1.0)
            self
          end

          # @return [Boolean]
          def pending?
            state == :pending
          end

          # @return [Boolean]
          def applied?
            state == :applied
          end

          # @return [Boolean]
          def rejected?
            state == :rejected
          end

          # Records a review. A +reject+ rejects a pending proposal with the
          # review's detail; a decided proposal keeps its state.
          #
          # @param review [Review]
          # @return [Symbol] the decision
          def decide(review)
            if pending? && review.decision == :reject
              @state = :rejected
              @reason = review.detail
            end
            @review = review
            review.decision
          end

          # A person approves: records a manual +apply+ review.
          #
          # @return [Symbol] +:apply+
          def approve
            decide(Review.new(policy: ReviewPolicy.manual, decision: :apply, detail: 'approved'))
          end

          # A person rejects. A decided proposal keeps its state.
          #
          # @param reason [String]
          # @return [self]
          def reject(reason)
            if pending?
              @state = :rejected
              @reason = reason.to_s
            end
            self
          end

          # @return [Array<String>] the provenance lines this proposal writes:
          #   one per source, then +Proposal: <id>+
          def provenance_lines
            [*provenance.map(&:line), "Proposal: #{id}"]
          end

          # Applies a text patch to +current+, adding the provenance lines
          # not already there, and marks the proposal applied. When
          # +current+ already carries this proposal's +Proposal:+ line it is
          # returned unchanged.
          #
          # @param current [String]
          # @return [String]
          # @raise [ProposalError] when the proposal was rejected, not
          #   approved, or carries demos
          def apply_text(current)
            check_applicable!
            current = current.to_s
            marker = "Proposal: #{id}"
            if current.lines(chomp: true).include?(marker)
              @state = :applied
              return current
            end
            text = patched(current)
            present = text.lines(chomp: true)
            fresh = provenance_lines.reject { |l| present.include?(l) }
            text = "#{text.sub(/\n+\z/, '')}\n\n#{fresh.join("\n")}" unless fresh.empty?
            @state = :applied
            text
          end

          # Applies a demos patch: adds each demo not already in +current+,
          # and marks the proposal applied.
          #
          # @param current [Array<Hash>]
          # @return [Array<Hash>]
          # @raise [ProposalError] as for {#apply_text}, and when the patch is text
          def apply_demos(current)
            check_applicable!
            raise ProposalWrongPatchError.new(wrong_patch, id: id) unless patch.type == :demos

            out = current.map { |d| Observe.plain_json(d) }
            patch.demos.each { |d| out << d unless out.include?(d) }
            @state = :applied
            out
          end

          # @return [Hash] the serde shape, the state flattened in
          def to_h
            { 'v' => v, 'id' => id, 'target' => target.to_h, 'patch' => patch.to_h, 'rationale' => rationale,
              'provenance' => (provenance.map(&:to_h) unless provenance.empty?), 'confidence' => confidence,
              'state' => state.to_s, 'reason' => reason, 'review' => review&.to_h }.compact
          end

          def to_json(*args)
            to_h.to_json(*args)
          end

          # @return [Boolean]
          def ==(other)
            other.is_a?(Proposal) && other.to_h == to_h
          end
          alias eql? ==

          # @return [Integer]
          def hash
            to_h.hash
          end

          # @return [String]
          def inspect
            "#<#{self.class.name} #{id} #{target.type}:#{target.name} #{state}>"
          end

          private

          def check_applicable!
            raise ProposalRejectedError.new("proposal #{id} was rejected: #{reason}", id: id) if rejected?
            return if applied? || review&.decision == :apply

            raise ProposalNotApprovedError.new("proposal #{id} has not been approved", id: id)
          end

          def patched(current)
            case patch.type
            when :replace then patch.text
            when :append then current.empty? ? patch.text : "#{current.sub(/\n+\z/, '')}\n#{patch.text}"
            else raise ProposalWrongPatchError.new(wrong_patch, id: id)
            end
          end

          def wrong_patch
            "proposal #{id}: the patch does not fit this target"
          end
        end

        # Proposals by id: the data a store persists; the Rust +ProposalBook+.
        class Book
          # @return [Integer] {PROPOSAL_BOOK_V}
          attr_reader :v

          # @return [Hash{String => Proposal}] by id, sorted
          def proposals
            @proposals.sort.to_h
          end

          def initialize
            @v = PROPOSAL_BOOK_V
            @proposals = {}
          end

          # @param hash [Hash] the serde shape
          # @return [Book]
          def self.from_h(hash)
            h = hash.transform_keys(&:to_s)
            book = new
            h.fetch('proposals', {}).each_value { |p| book.submit(Proposal.from_h(p)) }
            book
          end

          # @param json [String]
          # @return [Book]
          def self.from_json(json)
            from_h(JSON.parse(json))
          end

          # Adds a proposal. A pending proposal with the same id gains the new
          # one's sources; a decided one is left alone.
          #
          # @param proposal [Proposal]
          # @return [Boolean] whether the id was new
          def submit(proposal) # rubocop:disable Naming/PredicateMethod
            existing = @proposals[proposal.id]
            if existing.nil?
              @proposals[proposal.id] = proposal
              return true
            end
            proposal.provenance.each { |s| existing.with_source(s) } if existing.pending?
            false
          end

          # @param id [String]
          # @return [Proposal, nil] the proposal, to read, decide or apply
          def [](id)
            @proposals[id.to_s]
          end
          alias get []

          # @return [Array<Proposal>] pending proposals, by id
          def pending
            proposals.values.select(&:pending?)
          end

          # @return [Hash] the serde shape
          def to_h
            { 'v' => v, 'proposals' => proposals.transform_values(&:to_h) }
          end

          def to_json(*args)
            to_h.to_json(*args)
          end

          # @return [Boolean]
          def ==(other)
            other.is_a?(Book) && other.to_h == to_h
          end
        end

        # Runs +devset+ through the program without (+baseline+) and with
        # (+candidate+) the patch, and reviews the scores under +policy+. The
        # two programs are the caller's: applying a patch to a running
        # program is not this module's business.
        #
        # @param policy [ReviewPolicy]
        # @param devset [Array<Cosmos::Llm::Predict::Example>]
        # @param baseline [#call] the program without the patch
        # @param candidate [#call] the program with it
        # @param evaluator [Evaluator, nil] defaults to one over +metric:+
        # @param metric [#call, nil]
        # @return [Review]
        def self.gate(policy, devset, baseline:, candidate:, evaluator: nil, metric: nil)
          evaluator ||= Evaluator.new(metric: metric)
          policy.review_results(evaluator.call(baseline, devset), evaluator.call(candidate, devset))
        end
      end

      Proposal = Proposals::Proposal
      ProposalBook = Proposals::Book
      ReviewPolicy = Proposals::ReviewPolicy
    end
  end
end
