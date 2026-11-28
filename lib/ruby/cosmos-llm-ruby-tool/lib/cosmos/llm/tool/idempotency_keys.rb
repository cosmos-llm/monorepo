# frozen_string_literal: true

require 'monitor'

module Cosmos
  module Llm
    # See {Cosmos::Llm::Tool}.
    module Tool
      # A bounded set of keys for work that must not run twice (the Rust
      # +IdempotencyKeys+).
      #
      # The rule it supports is *record only after success*: check the key
      # before doing the work, and record it only once the work has
      # succeeded. A failure leaves the key unrecorded, so a retry runs; a
      # success is recorded, so a repeat is skipped.
      # {#commit_after_success} does the recording half around a block.
      #
      # Recording a key that is already present makes it the most recent
      # again; recording past capacity evicts the least recently recorded
      # key. The set lives in memory only, so a restart forgets every key.
      # It is safe to share between threads.
      #
      # This file has no dependencies, so it can be required on its own.
      #
      # @example
      #   keys = Cosmos::Llm::Tool::IdempotencyKeys.new(2)
      #   keys.commit_after_success('a') { raise 'timeout' } rescue nil
      #   keys.include?('a') # => false, a failure can be retried
      #   keys.commit_after_success('a') { :done }
      #   keys.include?('a') # => true, a success is not repeated
      #   keys.record('b')
      #   keys.record('c')
      #   keys.include?('a') # => false, evicted at capacity
      class IdempotencyKeys
        # How many keys {.new} keeps by default.
        DEFAULT_CAPACITY = 256

        # @return [Integer]
        attr_reader :capacity

        # @param capacity [Integer] the most keys held; at least one
        def initialize(capacity = DEFAULT_CAPACITY)
          @capacity = [capacity.to_i, 1].max
          @keys = {}
          @lock = Monitor.new
        end

        # @return [Integer] how many keys are held
        def size = @lock.synchronize { @keys.size }
        alias length size

        # @return [Boolean]
        def empty? = size.zero?

        # @param key [String]
        # @return [Boolean] whether +key+ has been recorded and not evicted
        def include?(key) = @lock.synchronize { @keys.key?(key.to_s) }
        alias contains? include?

        # Records +key+ as the most recent, evicting the oldest past capacity.
        #
        # @param key [String]
        # @return [self]
        def record(key)
          key = key.to_s
          @lock.synchronize do
            @keys.delete(key)
            @keys[key] = true
            @keys.delete(@keys.first.first) while @keys.size > @capacity
          end
          self
        end

        # Forgets +key+.
        #
        # @param key [String]
        # @return [Boolean] whether it was held
        def forget(key) = @lock.synchronize { !@keys.delete(key.to_s).nil? }

        # Runs the block and records +key+ only if it returns without
        # raising. The block's value is returned and its error re-raised.
        #
        # @param key [String]
        # @yieldreturn [Object]
        # @return [Object] the block's value
        def commit_after_success(key)
          result = yield
          record(key)
          result
        end

        # @return [Array<String>] the keys, oldest first
        def to_a = @lock.synchronize { @keys.keys }
      end
    end
  end
end
