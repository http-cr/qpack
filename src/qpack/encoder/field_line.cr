require "../field"
require "../wire/writer"

module QPACK
  # :nodoc:
  #
  # The representation chosen for one field (RFC 9204 Section 4.5). Indices are
  # absolute until written, because the base is only known at the end.
  struct FieldLine
    enum Kind
      StaticIndexed
      DynamicIndexed
      StaticName
      DynamicName
      Literal
    end

    def initialize(@kind : Kind, @field : Field, @index : UInt64 = 0_u64)
    end

    # Writes the line. *base* must exceed every dynamic index in the section.
    def write(io : IO, base : UInt64, huffman : Bool) : Nil
      never_index = @field.never_index?
      case @kind
      in .static_indexed?
        return Wire.write_integer(io, @index, 6, 0xc0)
      in .dynamic_indexed?
        return Wire.write_integer(io, base - @index - 1, 6, 0x80)
      in .static_name?
        Wire.write_integer(io, @index, 4, never_index ? 0x70_u8 : 0x50_u8)
      in .dynamic_name?
        Wire.write_integer(io, base - @index - 1, 4, never_index ? 0x60_u8 : 0x40_u8)
      in .literal?
        Wire.write_string(io, @field.name, 3, never_index ? 0x30_u8 : 0x20_u8, huffman)
      end
      Wire.write_string(io, @field.value, 7, 0x00, huffman)
    end
  end
end
