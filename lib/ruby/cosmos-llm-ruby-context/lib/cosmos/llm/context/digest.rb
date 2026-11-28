# frozen_string_literal: true

require 'digest'
require_relative 'plan'

module Cosmos
  module Llm
    # Digest types for the prompt plan; see {PlanDigests}.
    module Context
      # Prompt-plan digests, cache-drift attribution and section token blame,
      # mirroring Rust's +digest.rs+. The same plan digests to the same
      # hashes in both languages: sha256 of the rendered text, first 16 hex
      # digits.
      #
      # Digest the plan as it is sent, after {PromptPlan#prepare}.
      module PlanDigests
        # Hex digits kept from each sha256.
        HASH_HEX = 16

        # Why a cache miss happened.
        DRIFT_REASONS = %i[new_session no_previous changed reordered unattributed].freeze

        # What happened to a section.
        CHANGE_KINDS = %i[added removed changed].freeze

        # @return [String] the first 16 hex digits of sha256(+text+)
        def self.short_hash(text) = ::Digest::SHA256.hexdigest(text.to_s)[0, HASH_HEX]

        # @api private
        def self.label(section) = section.label || section.source

        # Changes between two lists of {SectionDigest}, as Rust's
        # +section_changes+: grouped by kind and label in first-appearance
        # order; identical hashes cancel, the rest pair up as changed, and any
        # left over are added or removed. Sorted removals last, then by index.
        #
        # @api private
        def self.section_changes(previous, current)
          groups = {}
          previous.each_with_index { |s, i| (groups[s.key] ||= [[], []])[0] << i }
          current.each_with_index { |s, i| (groups[s.key] ||= [[], []])[1] << i }
          out = groups.flat_map do |(kind, label), (prev, cur)|
            prev = prev.dup
            cur_left = cur.reject do |c|
              at = prev.index { |p| previous[p].text_hash == current[c].text_hash }
              prev.delete_at(at) if at
            end
            paired = [prev.size, cur_left.size].min
            change = ->(index, what) { SectionChange.new(kind: kind, label: label, index: index, change: what) }
            cur_left[0, paired].map { |c| change[c, :changed] } +
              cur_left[paired..].map { |c| change[c, :added] } +
              prev[paired..].map { |p| change[p, :removed] }
          end
          out.each_with_index.sort_by { |c, i| [c.change == :removed ? 1 : 0, c.index, i] }.map(&:first)
        end

        # Floors +total * w / sum+ for each weight; the remainder goes to the
        # largest weight (the first, on a tie).
        #
        # @api private
        def self.split(total, weights)
          return [] if weights.empty?

          sum = weights.sum
          out = sum.zero? ? Array.new(weights.size, 0) : weights.map { |w| total * w / sum }
          largest = weights.each_index.reduce(0) { |best, i| weights[i] > weights[best] ? i : best }
          out[largest] += total - out.sum
          out
        end
      end

      # The digest of one section. +text_hash+ is written as +hash+ (a Data
      # member named +hash+ would shadow +Object#hash+).
      SectionDigest = Data.define(:kind, :label, :text_hash, :bytes) do
        def initialize(kind:, text_hash:, bytes:, label: nil)
          super(kind: kind.to_sym, label: label, text_hash: text_hash, bytes: bytes)
        end

        # @api private
        def key = [kind, label]

        # @return [Hash]
        def to_h
          hash = { 'kind' => kind.to_s }
          hash['label'] = label if label
          hash.merge('hash' => text_hash, 'bytes' => bytes)
        end

        # @return [SectionDigest]
        def self.from_h(hash)
          new(kind: Plan.required(hash, :kind), label: Plan.fetch(hash, :label),
              text_hash: Plan.required(hash, :hash), bytes: Plan.required(hash, :bytes))
        end
      end

      # Hashes of a rendered plan: the whole prompt, and each non-empty
      # section in order.
      PlanDigest = Data.define(:whole, :sections) do
        def initialize(whole:, sections:)
          super(whole: whole, sections: sections.freeze)
        end

        # Compares with the previous prompt's digest.
        #
        # @param previous [PlanDigest]
        # @return [CacheDrift]
        def diff(previous)
          return CacheDrift.hit if whole == previous.whole

          changed = PlanDigests.section_changes(previous.sections, sections)
          return CacheDrift.miss(:changed, changed) unless changed.empty?

          CacheDrift.miss(sections == previous.sections ? :unattributed : :reordered)
        end

        # Splits token counts across the sections in proportion to their
        # bytes; each column sums exactly to its total. For diagnosis, not
        # billing.
        #
        # @param counts [TokenCounts]
        # @return [TokenBlame]
        def attribute(counts)
          bytes = sections.map(&:bytes)
          input = PlanDigests.split(counts.input, bytes)
          write = PlanDigests.split(counts.cache_write, bytes)
          read = PlanDigests.split(counts.cache_read, bytes)
          TokenBlame.new(sections: sections.each_with_index.map do |s, i|
            SectionTokens.new(kind: s.kind, label: s.label, bytes: s.bytes, input: input[i],
                              cache_write: write[i], cache_read: read[i])
          end)
        end

        # @return [Hash]
        def to_h = { 'whole' => whole, 'sections' => sections.map(&:to_h) }

        # @return [PlanDigest]
        def self.from_h(hash)
          new(whole: Plan.required(hash, :whole),
              sections: Plan.required(hash, :sections).map { |s| SectionDigest.from_h(s) })
        end
      end

      # A section that differs between two digests. +index+ is in the
      # current digest, or in the previous one when removed.
      SectionChange = Data.define(:kind, :label, :index, :change) do
        def initialize(kind:, index:, change:, label: nil)
          super(kind: kind.to_sym, label: label, index: index,
                change: Plan.symbol(change, PlanDigests::CHANGE_KINDS, 'change'))
        end

        # @return [Hash]
        def to_h
          hash = { 'kind' => kind.to_s }
          hash['label'] = label if label
          hash.merge('index' => index, 'change' => change.to_s)
        end

        # @return [SectionChange]
        def self.from_h(hash)
          new(kind: Plan.required(hash, :kind), label: Plan.fetch(hash, :label),
              index: Plan.required(hash, :index), change: Plan.required(hash, :change))
        end
      end

      # Whether the cached prefix still matches the previous prompt: +:hit+,
      # or +:miss+ with a +reason+ and, for +:changed+, the sections.
      CacheDrift = Data.define(:status, :reason, :changed) do
        def initialize(status:, reason: nil, changed: [])
          status = Plan.symbol(status, %i[hit miss], 'drift status')
          reason = Plan.symbol(reason, PlanDigests::DRIFT_REASONS, 'drift reason') if reason
          super(status: status, reason: reason, changed: changed.freeze)
        end

        # @return [CacheDrift]
        def self.hit = new(status: :hit)

        # @return [CacheDrift]
        def self.miss(reason, changed = []) = new(status: :miss, reason: reason, changed: changed)

        # @return [CacheDrift] a miss on the first prompt of a new session
        def self.new_session = miss(:new_session)

        # @return [CacheDrift] a miss for a resumed session with no stored digest
        def self.no_previous = miss(:no_previous)

        # @param current [PlanDigest]
        # @param previous [PlanDigest, nil]
        # @return [CacheDrift]
        def self.between(current, previous) = previous ? current.diff(previous) : no_previous

        # @return [Boolean]
        def hit? = status == :hit

        # @return [Hash]
        def to_h
          return { 'status' => 'hit' } if hit?

          hash = { 'status' => 'miss', 'reason' => reason.to_s }
          hash['changed'] = changed.map(&:to_h) unless changed.empty?
          hash
        end

        # @return [CacheDrift]
        def self.from_h(hash)
          new(status: Plan.required(hash, :status), reason: Plan.fetch(hash, :reason),
              changed: (Plan.fetch(hash, :changed) || []).map { |c| SectionChange.from_h(c) })
        end
      end

      # Token counts to attribute to prompt sections.
      TokenCounts = Data.define(:input, :cache_write, :cache_read) do
        def initialize(input: 0, cache_write: 0, cache_read: 0)
          super
        end

        # @return [Hash]
        def to_h = { 'input' => input, 'cache_write' => cache_write, 'cache_read' => cache_read }

        # @return [TokenCounts]
        def self.from_h(hash)
          new(input: Plan.fetch(hash, :input) || 0, cache_write: Plan.fetch(hash, :cache_write) || 0,
              cache_read: Plan.fetch(hash, :cache_read) || 0)
        end
      end

      # One section's share of the tokens.
      SectionTokens = Data.define(:kind, :label, :bytes, :input, :cache_write, :cache_read) do
        def initialize(kind:, bytes:, input:, cache_write:, cache_read:, label: nil)
          super(kind: kind.to_sym, label: label, bytes: bytes, input: input, cache_write: cache_write,
                cache_read: cache_read)
        end

        # @return [Hash]
        def to_h
          hash = { 'kind' => kind.to_s }
          hash['label'] = label if label
          hash.merge('bytes' => bytes, 'input' => input, 'cache_write' => cache_write, 'cache_read' => cache_read)
        end

        # @return [SectionTokens]
        def self.from_h(hash)
          new(**%i[kind bytes input cache_write cache_read].to_h { |k| [k, Plan.required(hash, k)] },
              label: Plan.fetch(hash, :label))
        end
      end

      # Token counts split across prompt sections. +blame_method+ (written
      # as +method+, which a Data member must not shadow) is always
      # +:proportional_by_section_bytes+: every value is an estimate.
      TokenBlame = Data.define(:blame_method, :sections) do
        def initialize(sections:, blame_method: :proportional_by_section_bytes)
          super(blame_method: Plan.symbol(blame_method, %i[proportional_by_section_bytes], 'blame method'),
                sections: sections.freeze)
        end

        # @return [Hash]
        def to_h = { 'method' => blame_method.to_s, 'sections' => sections.map(&:to_h) }

        # @return [TokenBlame]
        def self.from_h(hash)
          new(blame_method: Plan.required(hash, :method),
              sections: Plan.required(hash, :sections).map { |s| SectionTokens.from_h(s) })
        end
      end

      # Digest support on the plan.
      PromptPlan.class_eval do
        # Hashes the system prompt as it will render, in stored order. Empty
        # sections are left out rather than hashed as empty.
        #
        # @return [PlanDigest]
        def digest
          PlanDigest.new(
            whole: PlanDigests.short_hash(render),
            sections: system_sections.filter_map do |s|
              text = s.rendered
              next if text.empty?

              SectionDigest.new(kind: s.kind, label: PlanDigests.label(s), text_hash: PlanDigests.short_hash(text),
                                bytes: text.bytesize)
            end
          )
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
