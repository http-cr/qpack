require "http/headers"
require "./errors"
require "./headers"
require "./static_table"
require "./dynamic_table"
require "hpack/huffman"

module QPACK
  # QPACK Encoder (RFC 9204)
  class Encoder
    # Headers that should never be indexed (RFC 9204 Section 2.1.3)
    NEVER_INDEXED_HEADERS = Set{
      "authorization",
      "cookie",
      "set-cookie",
    }

    getter dynamic_table : DynamicTable
    getter max_blocked_streams : Int32
    getter max_table_capacity : Int32
    getter known_received_count : UInt64
    property? use_huffman : Bool
    property? use_dynamic_table : Bool

    @blocked_streams : Set(UInt64)
    # Per-stream list of unacknowledged sections: each section records {required_insert_count, min_referenced_index?}
    @unacked_sections : Hash(UInt64, Array(Tuple(UInt64, UInt64?)))

    def initialize(max_table_size : Int32 = 4096, @max_blocked_streams : Int32 = 100, @use_huffman : Bool = true, @use_dynamic_table : Bool = true)
      @max_table_capacity = max_table_size
      @dynamic_table = DynamicTable.new(max_table_size)
      @blocked_streams = Set(UInt64).new
      @known_received_count = 0_u64
      @unacked_sections = Hash(UInt64, Array(Tuple(UInt64, UInt64?))).new
    end

    def blocked_stream_count : Int32
      @blocked_streams.size
    end

    def update_known_received_count(count : UInt64) : Nil
      @known_received_count = count if count > @known_received_count
    end

    def acknowledge_stream(stream_id : UInt64) : Nil
      if sections = @unacked_sections[stream_id]?
        if section = sections.shift?
          ric = section[0]
          @known_received_count = ric if ric > @known_received_count
          @unacked_sections.delete(stream_id) if sections.empty?
        end
      end
      @blocked_streams.delete(stream_id)
    end

    def cancel_stream(stream_id : UInt64) : Nil
      @unacked_sections.delete(stream_id)
      @blocked_streams.delete(stream_id)
    end

    # Process decoder stream instructions (RFC 9204 Section 4.4)
    def process_decoder_instructions(instructions : Bytes) : Nil
      io = IO::Memory.new(instructions, writable: false)

      while io.pos < io.size
        first_byte = io.read_byte
        break if first_byte.nil?

        if (first_byte & 0x80) == 0x80
          # Section Acknowledgment: 1 StreamID(7+)
          stream_id = decode_integer(io, first_byte, 7)
          sections = @unacked_sections[stream_id]?
          if sections.nil? || sections.empty?
            raise DecoderStreamError.new("Section acknowledgment for stream #{stream_id} with no unacknowledged sections")
          end
          acknowledge_stream(stream_id)
        elsif (first_byte & 0xC0) == 0x40
          # Stream Cancellation: 01 StreamID(6+)
          stream_id = decode_integer(io, first_byte, 6)
          cancel_stream(stream_id)
        else
          # Insert Count Increment: 00 Increment(6+)
          increment = decode_integer(io, first_byte, 6)
          if increment == 0
            raise DecoderStreamError.new("Insert Count Increment must be non-zero")
          end
          if @known_received_count + increment > @dynamic_table.insertion_count
            raise DecoderStreamError.new("Insert Count Increment (#{increment}) exceeds insertion count (#{@dynamic_table.insertion_count})")
          end
          @known_received_count += increment
        end
      end
    end

    # Encode ordered header pairs (supports HTTP/3 pseudo-headers and duplicate header names).
    # Returns: `{encoded_field_section, encoder_stream_instructions, required_insert_count, blocks}`
    def encode(headers : Enumerable(Tuple(String, String)), stream_id : UInt64? = nil) : {Bytes, Bytes, UInt64, Bool}
      encoder_instructions = IO::Memory.new
      field_section = IO::Memory.new

      min_pinned = oldest_referenced_index
      can_block = can_block_stream?(stream_id)

      # First pass: plan encodings and perform dynamic table insertions where beneficial
      planned = Array(Tuple(String, String, Symbol, UInt64?)).new
      largest_reference = 0_u64
      min_ref_in_section : UInt64? = nil

      headers.each do |raw_name, value|
        name = ascii_downcase(raw_name)
        never_index = NEVER_INDEXED_HEADERS.includes?(name)
        effective_pinned = min_optional(min_pinned, min_ref_in_section)
        type, index, ref_idx = plan_field(name, value, never_index, encoder_instructions, can_block, effective_pinned)

        planned << {name, value, type, index}
        if ref_idx
          largest_reference = ref_idx + 1 if ref_idx + 1 > largest_reference
          min_ref_in_section = min_optional(min_ref_in_section, ref_idx)
        end
      end

      required_insert_count = largest_reference
      base = required_insert_count
      blocks = required_insert_count > @known_received_count

      encode_prefix(field_section, required_insert_count, 0_i64)

      planned.each do |name, value, type, index|
        never_index = NEVER_INDEXED_HEADERS.includes?(name)
        encode_single_field(field_section, name, value, type, index, base, never_index)
      end

      record_unacked_section(stream_id, required_insert_count, min_ref_in_section, blocks)

      {field_section.to_slice, encoder_instructions.to_slice, required_insert_count, blocks}
    end

    # Encode `HTTP::Headers` (for non-pseudo headers or legacy callers).
    def encode(headers : HTTP::Headers, stream_id : UInt64? = nil) : {Bytes, Bytes, UInt64, Bool}
      pairs = Headers.new(headers.size)
      headers.each do |name, values|
        values.each do |value|
          pairs.add(name, value)
        end
      end
      encode(pairs, stream_id)
    end

    # Update dynamic table capacity (generates Set Dynamic Table Capacity instruction: 001xxxxx)
    def update_dynamic_table_size(new_size : Int32) : Bytes
      raise EncoderStreamError.new("Capacity (#{new_size}) exceeds max_table_capacity (#{@max_table_capacity})") if new_size > @max_table_capacity
      io = IO::Memory.new(4)
      encode_integer(io, new_size.to_u64, 5, 0x20_u8)
      @dynamic_table.update_max_size(new_size)
      io.to_slice
    end

    # Insert a header with name reference (RFC 9204 Section 4.3.2)
    # When `static` is false, `name_index` is an absolute index in the dynamic table,
    # encoded on the wire as encoder-stream relative index `insert_count - abs - 1`.
    def insert_with_name_reference(name_index : Int32 | UInt64, value : String, static : Bool) : Bytes
      io = IO::Memory.new
      value_huffman = should_use_huffman?(value)

      if static
        entry = StaticTable.get(name_index.to_i32)
        raise EncoderStreamError.new("Invalid static table index: #{name_index}") if entry.nil?
        encode_integer(io, name_index.to_u64, 6, 0xC0_u8)
        encode_string(io, value, value_huffman)
        @dynamic_table.insert(entry[0], value)
      else
        abs_index = name_index.to_u64
        entry = @dynamic_table.get(abs_index)
        raise EncoderStreamError.new("Invalid dynamic table index: #{abs_index}") if entry.nil?
        # RFC 9204 Section 3.2.5: encoder stream relative index = insert_count - abs - 1
        rel_index = @dynamic_table.insertion_count - abs_index - 1_u64
        encode_integer(io, rel_index, 6, 0x80_u8)
        encode_string(io, value, value_huffman)
        @dynamic_table.insert(entry.name, value)
      end

      io.to_slice
    end

    # Generate a Duplicate instruction (RFC 9204 Section 4.3.4)
    # `index` is the absolute index in the dynamic table.
    def duplicate(index : UInt64) : Bytes
      entry = @dynamic_table.get(index)
      raise EncoderStreamError.new("Invalid dynamic table index for duplicate: #{index}") if entry.nil?

      io = IO::Memory.new(4)
      # RFC 9204 Section 3.2.5: encoder stream relative index = insert_count - abs - 1
      rel_index = @dynamic_table.insertion_count - index - 1_u64
      encode_integer(io, rel_index, 5, 0x00_u8)

      @dynamic_table.insert(entry.name, entry.value)
      io.to_slice
    end

    # Insert a header with literal name into the dynamic table (RFC 9204 Section 4.3.3)
    def insert_with_literal_name(name : String, value : String) : Bytes
      io = IO::Memory.new
      insert_with_literal_name_internal(io, name, value)
      io.to_slice
    end

    private def oldest_referenced_index : UInt64?
      oldest : UInt64? = nil
      @unacked_sections.each_value do |sections|
        sections.each do |(_ric, min_ref)|
          if ref = min_ref
            oldest = oldest ? Math.min(oldest, ref) : ref
          end
        end
      end
      oldest
    end

    private def at_blocked_limit? : Bool
      @blocked_streams.size >= @max_blocked_streams
    end

    private def can_block_stream?(stream_id : UInt64?) : Bool
      !at_blocked_limit? || (!stream_id.nil? && @blocked_streams.includes?(stream_id))
    end

    private def min_optional(first : UInt64?, second : UInt64?) : UInt64?
      if first && second
        Math.min(first, second)
      else
        first || second
      end
    end

    private def record_unacked_section(stream_id : UInt64?, required_insert_count : UInt64, min_ref_in_section : UInt64?, blocks : Bool) : Nil
      return unless stream_id && required_insert_count > 0
      sections = (@unacked_sections[stream_id] ||= Array(Tuple(UInt64, UInt64?)).new)
      sections << {required_insert_count, min_ref_in_section}
      @blocked_streams.add(stream_id) if blocks
    end

    private def plan_field(name : String, value : String, never_index : Bool, encoder_instructions : IO, can_block : Bool, effective_pinned : UInt64?) : {Symbol, UInt64?, UInt64?}
      if static_idx = StaticTable.find(name, value)
        return {:static_indexed, static_idx.to_u64, nil}
      end

      if @use_dynamic_table && @dynamic_table.max_size > 0 && !never_index
        if dyn_idx = plan_dynamic_field(name, value, encoder_instructions, can_block, effective_pinned)
          return {:dynamic_indexed, dyn_idx, dyn_idx}
        end
      end

      plan_fallback_field(name, never_index, can_block)
    end

    private def plan_dynamic_field(name : String, value : String, encoder_instructions : IO, can_block : Bool, effective_pinned : UInt64?) : UInt64?
      # Check existing dynamic table exact match
      if dyn_idx = @dynamic_table.find(name, value)
        return dyn_idx if dyn_idx + 1 <= @known_received_count || can_block
      end

      # Consider inserting into dynamic table if it fits and won't evict pinned entries
      entry_size = name.bytesize + value.bytesize + 32
      return nil unless can_block && entry_size <= @dynamic_table.max_size // 2 &&
                        @dynamic_table.can_insert?(entry_size, effective_pinned)

      if static_name_idx = StaticTable.find_name(name)
        insert_with_static_name(encoder_instructions, static_name_idx, value)
      else
        insert_with_literal_name_internal(encoder_instructions, name, value)
      end
    end

    private def plan_fallback_field(name : String, never_index : Bool, can_block : Bool) : {Symbol, UInt64?, UInt64?}
      if static_name_idx = StaticTable.find_name(name)
        return {:static_literal, static_name_idx.to_u64, nil}
      end

      if @use_dynamic_table && !never_index
        if dyn_name_idx = @dynamic_table.find_name(name)
          if dyn_name_idx + 1 <= @known_received_count || can_block
            return {:dynamic_literal, dyn_name_idx, dyn_name_idx}
          end
        end
      end

      {:literal, nil, nil}
    end

    private def ascii_downcase(str : String) : String
      needs_downcase = false
      str.each_byte do |byte|
        if byte >= 'A'.ord && byte <= 'Z'.ord
          needs_downcase = true
          break
        end
      end
      needs_downcase ? str.downcase : str
    end

    private def insert_with_static_name(io : IO, name_index : Int32, value : String) : UInt64
      encode_integer(io, name_index.to_u64, 6, 0xC0_u8)
      encode_string(io, value, should_use_huffman?(value))
      entry = StaticTable.get(name_index) || raise EncoderStreamError.new("Invalid static index #{name_index}")
      @dynamic_table.insert(entry[0], value)
    end

    private def insert_with_literal_name_internal(io : IO, name : String, value : String) : UInt64
      if @use_huffman && !name.empty?
        huff_size = Hpack::Huffman.encoded_size(name)
        if huff_size < name.bytesize
          encode_integer(io, huff_size.to_u64, 5, 0x60_u8) # 011xxxxx (H=1)
          Hpack::Huffman.encode(name, io)
        else
          encode_integer(io, name.bytesize.to_u64, 5, 0x40_u8) # 010xxxxx (H=0)
          io.write(name.to_slice)
        end
      else
        encode_integer(io, name.bytesize.to_u64, 5, 0x40_u8)
        io.write(name.to_slice)
      end

      encode_string(io, value, should_use_huffman?(value))
      @dynamic_table.insert(name, value)
    end

    private def encode_single_field(field_section : IO, name : String, value : String, type : Symbol, index : UInt64?, base : UInt64, never_index : Bool) : Nil
      if type == :literal || index.nil?
        encode_literal_without_name_ref(field_section, name, value, never_index: never_index)
        return
      end

      case type
      when :static_indexed
        encode_integer(field_section, index, 6, 0xC0_u8)
      when :static_literal
        encode_literal_with_name_ref(field_section, index, value, static: true, never_index: never_index)
      when :dynamic_indexed
        encode_dynamic_indexed(field_section, index, base)
      when :dynamic_literal
        encode_dynamic_literal(field_section, index, value, base, never_index)
      end
    end

    private def encode_dynamic_indexed(io : IO, abs_index : UInt64, base : UInt64) : Nil
      if abs_index >= base
        # Post-base indexed: 0001xxxx
        encode_integer(io, abs_index - base, 4, 0x10_u8)
      else
        # Pre-base indexed: 10xxxxxx (relative = base - abs - 1)
        encode_integer(io, base - abs_index - 1_u64, 6, 0x80_u8)
      end
    end

    private def encode_dynamic_literal(io : IO, abs_index : UInt64, value : String, base : UInt64, never_index : Bool) : Nil
      if abs_index >= base
        # Post-base name reference: 0000Nxxx
        encode_literal_with_name_ref(io, abs_index - base, value, static: false, never_index: never_index)
      else
        # Pre-base name reference: 01N0xxxx (relative = base - abs - 1)
        relative_index = base - abs_index - 1_u64
        prefix = 0x40_u8
        prefix |= 0x20_u8 if never_index
        encode_integer(io, relative_index, 4, prefix)
        encode_string(io, value, should_use_huffman?(value))
      end
    end

    protected def encode_prefix(io : IO, required_insert_count : UInt64, delta_base : Int64) : Nil
      encoded_ric = encode_required_insert_count(required_insert_count)
      encode_integer(io, encoded_ric, 8)

      # RFC 9204 Section 4.5.1.2:
      # S=0: Base = RIC + DeltaBase (delta_base >= 0)
      # S=1: Base = RIC - DeltaBase - 1 (delta_base < 0, encoded value = -delta_base - 1)
      if delta_base < 0
        encode_integer(io, (-delta_base - 1).to_u64, 7, 0x80_u8)
      else
        encode_integer(io, delta_base.to_u64, 7, 0x00_u8)
      end
    end

    # RFC 9204 Section 4.5.1.1
    protected def encode_required_insert_count(required_insert_count : UInt64) : UInt64
      return 0_u64 if required_insert_count == 0

      max_entries = (@dynamic_table.max_size // 32).to_u64
      return 0_u64 if max_entries == 0

      ((required_insert_count % (2_u64 * max_entries)) + 1_u64)
    end

    protected def encode_literal_with_name_ref(io : IO, name_index : Int32 | UInt64, value : String, static : Bool, never_index : Bool = false) : Nil
      if static
        prefix = 0x50_u8 # 0101xxxx (T=1)
        prefix |= 0x20_u8 if never_index
        encode_integer(io, name_index.to_u64, 4, prefix)
      else
        prefix = 0x00_u8 # 0000Nxxx (post-base)
        prefix |= 0x08_u8 if never_index
        encode_integer(io, name_index.to_u64, 3, prefix)
      end
      encode_string(io, value, should_use_huffman?(value))
    end

    protected def encode_literal_without_name_ref(field_io : IO, name : String, value : String, never_index : Bool = false) : Nil
      prefix = 0x20_u8
      prefix |= 0x10_u8 if never_index

      if @use_huffman && !name.empty?
        huff_size = Hpack::Huffman.encoded_size(name)
        if huff_size < name.bytesize
          encode_integer(field_io, huff_size.to_u64, 3, prefix | 0x08_u8)
          Hpack::Huffman.encode(name, field_io)
        else
          encode_integer(field_io, name.bytesize.to_u64, 3, prefix)
          field_io.write(name.to_slice)
        end
      else
        encode_integer(field_io, name.bytesize.to_u64, 3, prefix)
        field_io.write(name.to_slice)
      end

      encode_string(field_io, value, should_use_huffman?(value))
    end

    protected def encode_string(io : IO, str : String, use_huffman : Bool) : Nil
      if use_huffman && @use_huffman && !str.empty?
        huff_size = Hpack::Huffman.encoded_size(str)
        if huff_size < str.bytesize
          encode_integer(io, huff_size.to_u64, 7, 0x80_u8)
          Hpack::Huffman.encode(str, io)
          return
        end
      end
      encode_integer(io, str.bytesize.to_u64, 7, 0x00_u8)
      io.write(str.to_slice)
    end

    protected def should_use_huffman?(str : String) : Bool
      @use_huffman && !str.empty?
    end

    protected def encode_integer(io : IO, value : UInt64, prefix_bits : Int32, prefix_byte : UInt8 = 0_u8) : Nil
      max_prefix = (1_u64 << prefix_bits) - 1

      if value < max_prefix
        io.write_byte((prefix_byte | value).to_u8)
      else
        io.write_byte((prefix_byte | max_prefix).to_u8)
        remaining = value - max_prefix
        while remaining >= 128
          io.write_byte(((remaining & 0x7F) | 0x80).to_u8)
          remaining >>= 7
        end
        io.write_byte(remaining.to_u8)
      end
    end

    private def decode_integer(io : IO, first_byte : UInt8, prefix_bits : Int32) : UInt64
      max_prefix = (1_u64 << prefix_bits) - 1
      value = (first_byte & max_prefix).to_u64
      return value if value < max_prefix

      multiplier = 0_u64
      bytes_read = 0
      loop do
        byte = io.read_byte
        raise DecoderStreamError.new("Unexpected EOF decoding integer") if byte.nil?

        bytes_read += 1
        if bytes_read > 9 || multiplier >= 63
          raise DecoderStreamError.new("Integer encoding too long (exceeds 62 bits)")
        end

        low = (byte & 0x7F).to_u64
        if low > ((MAX_INTEGER_VALUE - value) >> multiplier)
          raise DecoderStreamError.new("Integer value exceeds maximum (#{MAX_INTEGER_VALUE})")
        end
        value += low << multiplier
        multiplier += 7

        break if (byte & 0x80) == 0
      end

      value
    end
  end
end
