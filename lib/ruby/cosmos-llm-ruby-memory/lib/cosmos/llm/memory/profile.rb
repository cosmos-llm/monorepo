# frozen_string_literal: true

module Cosmos
  module Llm
    # The profile entry, merged field by field. See {Cosmos::Llm::Memory}.
    module Memory
      # The id of the singleton profile entry (open-design's +PROFILE_MEMORY_ID+).
      PROFILE_ID = 'user_profile'

      class << self
        # A new, empty profile entry.
        #
        # @return [MemoryEntry]
        def empty_profile
          MemoryEntry.new(id: PROFILE_ID, name: 'Profile', kind: :profile,
                          description: 'Who the user is and how they work, one field per line.')
        end

        # +entry+ with +fields+ merged into its body by label.
        #
        # A label matches an existing +- Label: value+ line ignoring ASCII
        # case, and that line's value is replaced while its label keeps the
        # existing spelling. An empty value removes the line. New labels are
        # appended in the order given. Other lines in the body stay where
        # they are, and the entry's other fields are unchanged.
        #
        # @param entry [MemoryEntry]
        # @param fields [Hash, Array<Array(String, String)>] label => value
        # @return [MemoryEntry]
        # @example
        #   m = Cosmos::Llm::Memory
        #   p = m.merge_profile(m.empty_profile, 'Role' => 'designer', 'Domain' => 'fintech')
        #   m.merge_profile(p, 'role' => 'engineer').body
        #   # => "- Role: engineer\n- Domain: fintech"
        def merge_profile(entry, fields)
          lines = Text.lines(entry.body)
          fields.to_a.each do |label, value|
            label = Text.trim(label.to_s)
            value = Text.trim(value.to_s)
            next if label.empty?

            at = lines.index { |l| (existing = field_label(l)) && existing.casecmp(label).zero? }
            if at && value.empty?
              lines.delete_at(at)
            elsif at
              lines[at] = "- #{field_label(lines[at])}: #{value}"
            elsif !value.empty?
              lines << "- #{label}: #{value}"
            end
          end
          entry.with(body: Text.trim(lines.join("\n")))
        end

        # The profile's fields, in body order.
        #
        # @param entry [MemoryEntry]
        # @return [Array<Array(String, String)>]
        def profile_fields(entry)
          Text.lines(entry.body).filter_map do |line|
            label = field_label(line)
            label && [label, Text.trim(line.partition(':').last)]
          end
        end

        # @api private
        # @return [String, nil] the +Label+ of a +- Label: value+ line
        def field_label(line)
          rest = Text.trim_start(line)
          return nil unless rest.start_with?('- ')

          label, sep, = rest.delete_prefix('- ').partition(':')
          return nil if sep.empty?

          label = Text.trim(label)
          label.empty? ? nil : label
        end
      end
    end
  end
end
