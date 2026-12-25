require "hpack/huffman"
require "./string_literal"

module QPACK
  module Wire
    # :nodoc:
    #
    # Decodes the primitives of RFC 9204 Section 4.1 from a slice.
    #
    # Methods ending in `?` return `nil` if the input ends too early; the caller
    # then restores `#position` and retries with more data. Everything invalid
    # raises *E*, the error class of the stream the bytes came from.
    class Reader(E)
      # Largest integer accepted, the largest QUIC variable-length integer.
      MAX_INTEGER = (1_u64 << 62) - 1

      # Enough bytes for 62 bits after the prefix. Bounds redundant zero bytes.
      MAX_CONTINUATION_BYTES = 9

      property position = 0

      def initialize(@bytes : Bytes)
      end

      def finished? : Bool
        @position >= @bytes.size
      end

      # Returns the next byte without consuming it. There must be one.
      def peek : UInt8
        @bytes[@position]
      end

      # Reads an integer with a prefix of *prefix_bits* bits.
      def integer?(prefix_bits : Int32) : UInt64?
        return if finished?
        limit = (1_u64 << prefix_bits) - 1
        value = peek.to_u64 & limit
        @position += 1
        return value if value < limit

        MAX_CONTINUATION_BYTES.times do |index|
          return if finished?
          byte = peek
          @position += 1
          group = (byte & 0x7f).to_u64
          shift = 7 * index
          raise E.new("Integer exceeds 62 bits") if group > (MAX_INTEGER - value) >> shift
          value += group << shift
          return value if byte < 0x80
        end
        raise E.new("Integer encoding is too long")
      end

      def integer(prefix_bits : Int32) : UInt64
        integer?(prefix_bits) || truncated
      end

      # Reads a string literal whose length has a prefix of *prefix_bits* bits.
      #
      # Raises as soon as the length shows that the decoded string would exceed
      # *max_size*, so that nobody waits for, or buffers, the rest of it.
      def string?(prefix_bits : Int32, max_size : UInt64? = nil) : StringLiteral?
        return if finished?
        huffman = peek.bit(prefix_bits) == 1
        return unless size = integer?(prefix_bits)
        if max_size && size > StringLiteral.max_encoded_size(max_size, huffman)
          raise E.new("String literal of #{size} bytes is too long")
        end
        return if size > @bytes.size - @position

        literal = StringLiteral.new(@bytes[@position, size], huffman)
        @position += size.to_i32
        literal
      end

      # Reads and decodes a string literal.
      def string(prefix_bits : Int32) : String
        decode(string?(prefix_bits) || truncated)
      end

      # Decodes a literal returned by `#string?`.
      def decode(literal : StringLiteral) : String
        literal.huffman? ? Hpack::Huffman.decode(literal.bytes) : String.new(literal.bytes)
      rescue error : Hpack::HuffmanError
        raise E.new("Invalid Huffman coding: #{error.message}", cause: error)
      end

      private def truncated : NoReturn
        raise E.new("Unexpected end of input")
      end
    end
  end
end
