module QPACK
  module Wire
    # :nodoc:
    #
    # A string literal as found in the input, not yet decoded.
    struct StringLiteral
      # Length in bits of the longest Huffman code (RFC 7541 Appendix B).
      LONGEST_CODE = 30_u64

      getter bytes : Bytes
      getter? huffman : Bool

      def initialize(@bytes : Bytes, @huffman : Bool)
      end

      # Returns the largest encoded size of a string of *size* bytes.
      def self.max_encoded_size(size : UInt64, huffman : Bool) : UInt64
        huffman ? (size * LONGEST_CODE + 7) // 8 : size
      end
    end
  end
end
