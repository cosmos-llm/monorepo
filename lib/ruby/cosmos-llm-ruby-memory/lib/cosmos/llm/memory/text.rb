# frozen_string_literal: true

module Cosmos
  module Llm
    module Memory
      # String operations with Rust's semantics, so the two implementations
      # read and write memory files byte for byte the same.
      #
      # Ruby's +strip+ trims ASCII white space and NUL; Rust's +trim+ trims
      # Unicode +White_Space+ and not NUL. Ruby's +lines+ keeps terminators
      # and +chomp+ also drops a lone +\r+; Rust's +lines+ drops +\n+ and
      # +\r\n+ only.
      #
      # @api private
      module Text
        LEADING = /\A\p{White_Space}+/
        TRAILING = /\p{White_Space}+\z/
        private_constant :LEADING, :TRAILING

        module_function

        # @param str [String]
        # @return [String] +str+ without leading and trailing Unicode white space
        def trim(str) = trim_end(trim_start(str))

        # @param str [String]
        # @return [String]
        def trim_start(str) = str.sub(LEADING, '')

        # @param str [String]
        # @return [String]
        def trim_end(str) = str.sub(TRAILING, '')

        # Rust's +str::lines+: split on +\n+, drop a +\r+ before it, and no
        # empty last line for a trailing newline.
        #
        # @param str [String]
        # @return [Array<String>]
        def lines(str)
          parts = str.split("\n", -1)
          last = parts.pop
          parts.map! { |line| line.delete_suffix("\r") }
          parts << last unless last.nil? || last.empty?
          parts
        end

        # The first +max+ characters, trimmed at the end (Rust +cut+).
        #
        # @param str [String]
        # @param max [Integer]
        # @return [String]
        def cut(str, max) = trim_end(str[0, max] || '')
      end
    end
  end
end
