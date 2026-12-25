require "../errors/decompression_error"
require "../errors/field_section_too_large_error"
require "../headers"
require "../tables/dynamic_table"
require "../tables/static_table"
require "../wire/reader"

module QPACK
  # :nodoc:
  #
  # Decodes the field lines of one section (RFC 9204 Section 4.5).
  struct SectionDecoder
    @largest_reference = 0_u64
    @remaining : UInt64

    def initialize(lines : Bytes, @table : DynamicTable, @required_insert_count : UInt64, @base : UInt64, @max_size : UInt64)
      @reader = Wire::Reader(DecompressionError).new(lines)
      @headers = Headers.new
      @remaining = @max_size
    end

    def decode : Headers
      until @reader.finished?
        decode_line
      end
      # A smaller value would have been noticed on the reference itself.
      if @largest_reference != @required_insert_count
        raise DecompressionError.new("Required Insert Count is #{@required_insert_count} but #{@largest_reference} would do")
      end
      @headers
    end

    private def decode_line : Nil
      first = @reader.peek
      if first.bit(7) == 1
        static = first.bit(6) == 1
        index = @reader.integer(6)
        add(*(static ? static_entry(index) : dynamic_entry(relative(index))))
      elsif first.bit(6) == 1
        static = first.bit(4) == 1
        index = @reader.integer(4)
        entry = static ? static_entry(index) : dynamic_entry(relative(index))
        add(entry[0], @reader.string(7), first.bit(5) == 1)
      elsif first.bit(5) == 1
        name = @reader.string(3)
        add(name, @reader.string(7), first.bit(4) == 1)
      elsif first.bit(4) == 1
        add(*dynamic_entry(@base + @reader.integer(4)))
      else
        name, _ = dynamic_entry(@base + @reader.integer(3))
        add(name, @reader.string(7), first.bit(3) == 1)
      end
    end

    private def add(name : String, value : String, never_index : Bool = false) : Nil
      field = Field.new(name, value, never_index)
      raise FieldSectionTooLargeError.new("Field section exceeds #{@max_size} bytes") if field.size > @remaining
      @remaining -= field.size
      @headers << field
    end

    private def relative(index : UInt64) : UInt64
      raise DecompressionError.new("Relative index #{index} is not below base #{@base}") if index >= @base
      @base - index - 1
    end

    private def static_entry(index : UInt64) : {String, String}
      StaticTable[index]? || raise DecompressionError.new("Invalid static table index #{index}")
    end

    private def dynamic_entry(index : UInt64) : {String, String}
      if index >= @required_insert_count
        raise DecompressionError.new("Dynamic table index #{index} is not below Required Insert Count #{@required_insert_count}")
      end
      entry = @table[index]? || raise DecompressionError.new("Dynamic table entry #{index} was evicted")
      @largest_reference = Math.max(@largest_reference, index + 1)
      entry
    end
  end
end
