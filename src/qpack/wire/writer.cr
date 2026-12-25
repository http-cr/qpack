require "hpack/huffman"

module QPACK
  # :nodoc:
  #
  # Encodes the primitives of RFC 9204 Section 4.1.
  module Wire
    # Writes *value* as a prefixed integer, with *flags* in the bits above the
    # prefix.
    def self.write_integer(io : IO, value : UInt64, prefix_bits : Int32, flags : UInt8) : Nil
      limit = (1_u64 << prefix_bits) - 1
      return io.write_byte(flags | value.to_u8) if value < limit

      io.write_byte(flags | limit.to_u8)
      value -= limit
      while value >= 0x80
        io.write_byte(value.to_u8! | 0x80_u8)
        value >>= 7
      end
      io.write_byte(value.to_u8)
    end

    # Writes *string* after its prefixed length. The bit just above the prefix
    # says whether it is Huffman-coded, which is done only if that is shorter.
    def self.write_string(io : IO, string : String, prefix_bits : Int32, flags : UInt8, huffman : Bool) : Nil
      if huffman && (size = Hpack::Huffman.encoded_size(string)) < string.bytesize
        write_integer(io, size.to_u64, prefix_bits, flags | (1_u8 << prefix_bits))
        Hpack::Huffman.encode(string, io)
      else
        write_integer(io, string.bytesize.to_u64, prefix_bits, flags)
        io.write(string.to_slice)
      end
    end
  end
end
