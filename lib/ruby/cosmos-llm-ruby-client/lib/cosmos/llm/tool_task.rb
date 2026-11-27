# frozen_string_literal: true

require 'json'

module Cosmos
  module Llm
    # A tool call that finishes later. A tool returns one instead of a
    # result; a {Chat} records it on the call and is {Chat#waiting?} until
    # the tool's +resume+ returns a result. Each {Chat#complete} resumes
    # every pending task once.
    #
    # - +status+: +:working+ or +:input_required+ (it waits on a person, so
    #   checking changes nothing until they act);
    # - +message+: what it is doing, for display;
    # - +poll_interval_ms+: when to check again, if the tool knows;
    # - +data+: the tool's own state for +resume+, JSON.
    #
    # @example
    #   Cosmos::Llm::ToolTask.new(data: { 'envelope_id' => 'e1' }).to_h
    #   # => { "status" => "working", "data" => { "envelope_id" => "e1" } }
    ToolTask = Data.define(:status, :message, :poll_interval_ms, :data) do
      def initialize(status: :working, message: nil, poll_interval_ms: nil, data: {})
        status = status.to_sym
        raise ArgumentError, "unknown task status #{status.inspect}" unless %i[working input_required].include?(status)

        super(status: status, message: message&.to_s, poll_interval_ms: poll_interval_ms&.to_i,
              data: JSON.parse(JSON.generate(data || {})).freeze)
      end

      # @param hash [Hash]
      # @return [ToolTask]
      def self.from_h(hash)
        hash = hash.transform_keys(&:to_s)
        new(status: hash['status'] || :working, message: hash['message'], poll_interval_ms: hash['poll_interval_ms'],
            data: hash['data'] || {})
      end

      # @return [Boolean]
      def input_required? = status == :input_required

      # @return [Hash] string keys
      def to_h
        { 'status' => status.to_s, 'message' => message, 'poll_interval_ms' => poll_interval_ms,
          'data' => (data unless data.empty?) }.compact
      end
    end
  end
end
