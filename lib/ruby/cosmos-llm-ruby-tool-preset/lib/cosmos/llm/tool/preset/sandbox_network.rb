# frozen_string_literal: true

module Cosmos
  module Llm
    module Tool
      module Preset
        # The network a {SandboxPolicy} allows, tagged by +type+:
        # +{"type":"none"}+, +{"type":"all"}+, or
        # +{"type":"allow","hosts":[...]}+.
        SandboxNetwork = Data.define(:type, :hosts) do
          def initialize(type:, hosts: [])
            type = type.to_sym
            raise ArgumentError, "unknown network type #{type.inspect}" unless %i[none all allow].include?(type)

            hosts = Array(hosts).map { |h| h.to_s.downcase }.uniq.sort.freeze
            raise ArgumentError, 'an allow network needs at least one host' if type == :allow && hosts.empty?

            super(type: type, hosts: type == :allow ? hosts : [].freeze)
          end

          # @param value [Symbol, String, Array<String>, Hash, SandboxNetwork]
          #   +:none+, +:all+, a host list, or the {#to_h} shape
          # @return [SandboxNetwork]
          def self.coerce(value)
            case value
            when SandboxNetwork then value
            when Symbol, String then new(type: value)
            when Array then new(type: :allow, hosts: value)
            when Hash
              h = value.transform_keys(&:to_s)
              new(type: h.fetch('type'), hosts: h['hosts'] || [])
            else raise ArgumentError, "a network is :none, :all, a host list or a Hash, not #{value.inspect}"
            end
          end

          # @return [Boolean]
          def none?
            type == :none
          end

          # @return [Hash]
          def to_h
            type == :allow ? { 'type' => 'allow', 'hosts' => hosts } : { 'type' => type.to_s }
          end

          # @return [String]
          def summary
            case type
            when :none then 'none'
            when :all then 'any host'
            else hosts.join(', ')
            end
          end
        end
      end
    end
  end
end

# Copyright (c) 2025 Durable Programming, LLC. All rights reserved.
