# frozen_string_literal: true

module Cosmos
  module Llm
    # Trace export. See {Cosmos::Llm::Observe}.
    module Observe
      # Which side of a migration actually sends: +:primary+ (only the
      # primary; nothing compared), +:dual+ (the primary sends, the
      # candidate's payload is built locally and compared, never sent) or
      # +:candidate+ (the migration is done).
      SHADOW_MODES = %i[primary dual candidate].freeze

      # The most differences a mismatch lists.
      MAX_DIFF = 50

      # One difference between two payloads: a JSON pointer (+""+ for the
      # root) and each side's value there. A side with no value there is
      # {MISSING}, and left out of {#to_h}, as Rust's +None+ is.
      DiffEntry = Data.define(:path, :primary, :candidate) do
        def initialize(path:, primary: DiffEntry::MISSING, candidate: DiffEntry::MISSING)
          super
        end

        # @param hash [Hash]
        # @return [DiffEntry]
        def self.from_h(hash)
          h = hash.to_h.transform_keys(&:to_s)
          new(path: h.fetch('path'), primary: h.fetch('primary', DiffEntry::MISSING),
              candidate: h.fetch('candidate', DiffEntry::MISSING))
        end

        # @return [Hash] the serde shape
        def to_h
          h = { 'path' => path }
          h['primary'] = primary unless primary.equal?(DiffEntry::MISSING)
          h['candidate'] = candidate unless candidate.equal?(DiffEntry::MISSING)
          h
        end
      end
      # No value on that side.
      DiffEntry::MISSING = Object.new.tap { |o| o.define_singleton_method(:inspect) { 'MISSING' } }.freeze

      # What a dual-mode comparison found: the Rust +ShadowOutcome+,
      # +matched+, +mismatch+ (with +diff+) or +render_failed+ (+side+ and
      # +message+).
      ShadowOutcome = Data.define(:type, :diff, :side, :message) do
        def initialize(type:, diff: nil, side: nil, message: nil)
          super(type: Observe.enum(type, %i[matched mismatch render_failed], 'shadow outcome'),
                diff: diff&.map { |d| d.is_a?(DiffEntry) ? d : DiffEntry.from_h(d) }, side: side&.to_s,
                message: message)
        end

        def self.matched = new(type: :matched)

        # @param hash [Hash]
        # @return [ShadowOutcome]
        def self.from_h(hash)
          h = hash.to_h.transform_keys(&:to_s)
          new(type: h.fetch('type'), diff: h['diff'], side: h['side'], message: h['message'])
        end

        # @return [Hash] the serde shape
        def to_h
          case type
          when :mismatch then { 'type' => 'mismatch', 'diff' => diff.map(&:to_h) }
          when :render_failed then { 'type' => 'render_failed', 'side' => side, 'message' => message }
          else { 'type' => 'matched' }
          end
        end

        def to_json(*args) = to_h.to_json(*args)
      end

      # Migrates from one exporter mapping to another without
      # double-writing: sends through +primary+ and, in +:dual+ mode,
      # compares what +candidate+ would have sent ({#outcomes}). The
      # candidate's +export+ is never called in dual mode. The Rust +Shadow+.
      #
      # @example
      #   old = Cosmos::Llm::Observe::MemoryExporter.new(name: 'old')
      #   new = Cosmos::Llm::Observe::MemoryExporter.new(name: 'new')
      #   shadow = Cosmos::Llm::Observe::Shadow.new(old, new)
      #   shadow.export(Cosmos::Llm::Observe::Feedback.thumbs('r', true).to_batch)
      #   shadow.outcomes.map(&:type) # => [:matched]
      #   new.export_calls            # => 0
      class Shadow
        # @return [Symbol]
        attr_reader :mode

        # @param primary [#export, #render]
        # @param candidate [#export, #render]
        # @param mode [Symbol] one of {SHADOW_MODES}
        def initialize(primary, candidate, mode: :dual)
          @primary = primary
          @candidate = candidate
          @mode = Observe.enum(mode, SHADOW_MODES, 'shadow mode')
          @outcomes = []
          @lock = Mutex.new
        end

        # @return [Array<ShadowOutcome>] one per dual-mode export
        def outcomes = @lock.synchronize { @outcomes.dup }

        # @return [String]
        def name = sender.name

        def render(batch) = sender.render(batch)

        # @return [Array<Delivery>]
        def export(batch)
          return sender.export(batch) unless @mode == :dual

          outcome = compare(batch)
          @lock.synchronize { @outcomes << outcome }
          @primary.export(batch)
        end

        # Compares the two payloads for +batch+ without sending anything.
        #
        # @return [ShadowOutcome]
        def compare(batch)
          primary = render_side(@primary, batch, 'primary')
          return primary if primary.is_a?(ShadowOutcome)

          candidate = render_side(@candidate, batch, 'candidate')
          return candidate if candidate.is_a?(ShadowOutcome)

          diff = []
          Shadow.diff('', Observe.plain_json(primary), Observe.plain_json(candidate), diff)
          diff.empty? ? ShadowOutcome.matched : ShadowOutcome.new(type: :mismatch, diff: diff)
        end

        # Appends the differences between +a+ and +b+ under +path+, at most
        # {MAX_DIFF}. Keys are visited in sorted order, as Rust does.
        #
        # @api private
        def self.diff(path, left, right, out)
          return if out.size >= MAX_DIFF

          if left.is_a?(Hash) && right.is_a?(Hash)
            (left.keys | right.keys).sort.each do |k|
              diff("#{path}/#{escape(k)}", left.fetch(k, DiffEntry::MISSING), right.fetch(k, DiffEntry::MISSING), out)
            end
          elsif left.is_a?(Array) && right.is_a?(Array)
            [left.size, right.size].max.times { |i| diff("#{path}/#{i}", at(left, i), at(right, i), out) }
          elsif !same?(left, right)
            out << DiffEntry.new(path: path, primary: left, candidate: right)
          end
        end

        # @api private
        def self.escape(key) = key.to_s.gsub('~', '~0').gsub('/', '~1')

        # @api private
        def self.at(list, index) = index < list.size ? list[index] : DiffEntry::MISSING

        # Equality as serde_json's: an integer and a float are different values.
        #
        # @api private
        def self.same?(left, right) = left == right && (left.is_a?(Float) == right.is_a?(Float))

        private

        def sender = @mode == :candidate ? @candidate : @primary

        def render_side(exporter, batch, side)
          exporter.render(batch)
        rescue StandardError => e
          ShadowOutcome.new(type: :render_failed, side: side, message: e.message)
        end
      end
    end
  end
end
