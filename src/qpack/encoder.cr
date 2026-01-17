require "http/headers"
require "./static_table"
require "./dynamic_table"
require "hpack/huffman"

module QPACK
  # QPACK Encoder (RFC 9204)
  #
  # Encodes HTTP headers for HTTP/3 using QPACK compression.
  # Unlike HPACK, QPACK is designed for out-of-order delivery on QUIC streams.
  class Encoder
    getter dynamic_table : DynamicTable
    getter max_blocked_streams : Int32
    property? use_huffman : Bool
    property? use_dynamic_table : Bool

    # Track blocked streams
    @blocked_streams : Set(UInt64)
    @known_received_count : UInt64

    def initialize(max_table_size : Int32 = 4096, @max_blocked_streams : Int32 = 100, @use_huffman : Bool = true, @use_dynamic_table : Bool = true)
      @dynamic_table = DynamicTable.new(max_table_size)
      @blocked_streams = Set(UInt64).new
      @known_received_count = 0_u64
    end

    # Get number of currently blocked streams
    def blocked_stream_count : Int32
      @blocked_streams.size
    end

    # Update known received count (from decoder acknowledgments)
    def update_known_received_count(count : UInt64)
      @known_received_count = count
    end

    # Acknowledge a stream (unblock it)
    def acknowledge_stream(stream_id : UInt64)
      @blocked_streams.delete(stream_id)
    end

    # Cancel a stream (unblock it)
    def cancel_stream(stream_id : UInt64)
      @blocked_streams.delete(stream_id)
    end

    # Encode headers to field section (for HEADERS frame)
    # Returns: {encoded_field_section, encoder_stream_instructions, required_insert_count, blocks}
    #
    # The encoder_stream_instructions should be sent on the encoder stream.
    # The encoded_field_section goes in the HEADERS frame on the request stream.
    # required_insert_count indicates which dynamic table entries must be available
    # blocks indicates whether this encoding will block the stream
    def encode(headers : HTTP::Headers, stream_id : UInt64? = nil) : {Bytes, Bytes, UInt64, Bool}
      encoder_instructions = IO::Memory.new
      field_section = IO::Memory.new

      # Determine encoding strategy for each header
      header_encodings, largest_reference, entries_to_insert = determine_header_encodings(headers)

      # Determine if we should skip dynamic table insertions
      potential_blocks = should_block?(largest_reference, entries_to_insert)
      skip_dynamic_insert = at_blocked_limit? && potential_blocks

      # Process dynamic table insertions
      process_dynamic_table_insertions(encoder_instructions, entries_to_insert, skip_dynamic_insert)
      required_insert_count = @use_dynamic_table && !skip_dynamic_insert && !entries_to_insert.empty? ? @dynamic_table.insertion_count : largest_reference

      # Calculate encoding parameters
      base = required_insert_count.to_i32
      delta_base = 0
      blocks = required_insert_count > @known_received_count

      # Encode prefix and field lines
      encode_prefix(field_section, required_insert_count, delta_base)
      encode_all_fields(field_section, header_encodings, base, skip_dynamic_insert)

      # Track blocked stream
      @blocked_streams.add(stream_id) if blocks && stream_id

      {field_section.to_slice, encoder_instructions.to_slice, required_insert_count, blocks}
    end

    # Headers that should never be indexed (RFC 9204 Section 2.1.3)
    NEVER_INDEXED_HEADERS = [
      "authorization",
      "cookie",
      "set-cookie",
    ]

    # Check if a header should never be indexed
    private def never_indexed?(name : String) : Bool
      NEVER_INDEXED_HEADERS.includes?(name.downcase)
    end

    # Check if encoding will block
    private def should_block?(largest_reference : UInt64, entries_to_insert)
      (largest_reference > @known_received_count) ||
        (!entries_to_insert.empty? && (@dynamic_table.insertion_count + entries_to_insert.size) > @known_received_count)
    end

    # Check if at blocked streams limit
    private def at_blocked_limit? : Bool
      @blocked_streams.size >= @max_blocked_streams
    end

    # Encode all field lines
    private def encode_all_fields(field_section : IO, header_encodings, base : Int32, skip_dynamic_insert : Bool)
      header_encodings.each do |name, value, type, index|
        never_index = never_indexed?(name)

        # Convert dynamic references to literals if we skipped insertion
        encoding_type = (skip_dynamic_insert && (type == :dynamic_indexed || type == :dynamic_literal)) ? :literal : type

        encode_single_field(field_section, name, value, encoding_type, index, base, never_index)
      end
    end

    # Simple heuristic for whether to insert into dynamic table
    private def should_insert_to_table?(name : String, value : String) : Bool
      # Never index sensitive headers
      return false if never_indexed?(name)

      # Don't insert very large values
      entry_size = name.bytesize + value.bytesize + 32
      return false if entry_size > @dynamic_table.max_size / 2

      # Insert common headers that might be reused
      true
    end

    # Determine encoding strategy for each header
    private def determine_header_encodings(headers : HTTP::Headers)
      header_encodings = [] of {String, String, Symbol, UInt64?}
      largest_reference = 0_u64
      entries_to_insert = [] of {String, String}

      headers.each do |name, values|
        values.each do |value|
          encoding, reference, should_insert = determine_single_header_encoding(name.downcase, value)
          header_encodings << encoding
          largest_reference = Math.max(largest_reference, reference) if reference > 0
          entries_to_insert << {encoding[0], value} if should_insert
        end
      end

      {header_encodings, largest_reference, entries_to_insert}
    end

    # Determine encoding for a single header
    private def determine_single_header_encoding(name : String, value : String)
      # Try static table first (exact match)
      if static_index = StaticTable.find(name, value)
        return { {name, value, :static_indexed, static_index.to_u64}, 0_u64, false }
      end

      # Try static table (name only)
      if name_index = StaticTable.find_name(name)
        return { {name, value, :static_literal, name_index.to_u64}, 0_u64, false }
      end

      # Try dynamic table if enabled
      if @use_dynamic_table
        # Try exact match in dynamic table
        if dynamic_index = @dynamic_table.find(name, value)
          return { {name, value, :dynamic_indexed, dynamic_index}, dynamic_index + 1, false }
        end

        # Try name match in dynamic table
        if name_index = @dynamic_table.find_name(name)
          return { {name, value, :dynamic_literal, name_index}, name_index + 1, true }
        end

        # Not in any table - will need to insert
        return { {name, value, :literal, nil}, 0_u64, true }
      end

      # Dynamic table disabled - use literal
      { {name, value, :literal, nil}, 0_u64, false }
    end

    # Process dynamic table insertions
    private def process_dynamic_table_insertions(encoder_instructions : IO, entries_to_insert, skip : Bool)
      return 0_u64 if !@use_dynamic_table || entries_to_insert.empty? || skip

      initial_count = @dynamic_table.insertion_count

      entries_to_insert.each do |name, value|
        next unless should_insert_to_table?(name, value)

        if name_index = StaticTable.find_name(name)
          insert_with_static_name(encoder_instructions, name_index, value)
        else
          insert_with_literal_name_internal(encoder_instructions, name, value)
        end
      end

      @dynamic_table.insertion_count - initial_count
    end

    # Insert entry using static table name reference
    private def insert_with_static_name(io : IO, name_index : Int32, value : String)
      value_huffman = should_use_huffman?(value)
      encode_integer(io, name_index.to_u64, 6, 0xC0_u8)
      encode_string(io, value, value_huffman)

      if entry = StaticTable.get(name_index)
        @dynamic_table.insert(entry[0], value)
      end
    end

    # Insert entry with literal name (internal version for encode)
    private def insert_with_literal_name_internal(io : IO, name : String, value : String)
      name_huffman = should_use_huffman?(name)
      value_huffman = should_use_huffman?(value)

      prefix = 0x40_u8
      prefix |= 0x20_u8 if name_huffman

      if name_huffman && @use_huffman
        encoded = Hpack::Huffman.encode(name)
        encode_integer(io, encoded.size.to_u64, 5, prefix)
        io.write(encoded)
      else
        encode_integer(io, name.bytesize.to_u64, 5, prefix)
        io.write(name.to_slice)
      end

      encode_string(io, value, value_huffman)
      @dynamic_table.insert(name, value)
    end

    # Encode a single field line
    private def encode_single_field(field_section : IO, name : String, value : String, type : Symbol, index : UInt64?, base : Int32, never_index : Bool)
      case type
      when :static_indexed
        encode_integer(field_section, index, 6, 0xC0_u8) if index
      when :static_literal
        encode_literal_with_name_ref(field_section, index, value, static: true, never_index: never_index) if index
      when :dynamic_indexed
        encode_dynamic_indexed(field_section, index, base) if index
      when :dynamic_literal
        encode_dynamic_literal(field_section, index, value, base, never_index) if index
      when :literal
        encode_literal_without_name_ref(field_section, IO::Memory.new, name, value, never_index: never_index)
      end
    end

    # Encode dynamic indexed field
    private def encode_dynamic_indexed(io : IO, abs_index : UInt64, base : Int32)
      if abs_index >= base
        # Post-base indexed
        encode_integer(io, abs_index - base, 4, 0x10_u8)
      else
        # Pre-base indexed
        encode_integer(io, (base - abs_index - 1).to_u64, 6, 0x80_u8)
      end
    end

    # Encode dynamic literal field
    private def encode_dynamic_literal(io : IO, abs_index : UInt64, value : String, base : Int32, never_index : Bool)
      if abs_index >= base
        # Post-base name reference
        encode_literal_with_name_ref(io, abs_index - base, value, static: false, never_index: never_index)
      else
        # Pre-base name reference
        relative_index = base - abs_index - 1
        prefix = 0x40_u8
        prefix |= 0x20_u8 if never_index
        encode_integer(io, relative_index.to_u64, 4, prefix)
        encode_string(io, value, should_use_huffman?(value))
      end
    end

    protected def encode_prefix(io : IO, required_insert_count : UInt64, delta_base : Int32)
      # RFC 9204 Section 4.5.1
      # Encode Required Insert Count
      encoded_ric = encode_required_insert_count(required_insert_count)
      encode_integer(io, encoded_ric, 8)

      # Delta Base (signed varint, 7-bit prefix, S bit for sign)
      if delta_base < 0
        # Negative delta base (S=1)
        encode_integer(io, delta_base.abs.to_u64, 7, 0x80_u8)
      else
        # Positive delta base (S=0)
        encode_integer(io, delta_base.to_u64, 7, 0x00_u8)
      end
    end

    # Encode Required Insert Count according to RFC 9204 Section 4.5.1.1
    protected def encode_required_insert_count(required_insert_count : UInt64) : UInt64
      return 0_u64 if required_insert_count == 0

      max_entries = (@dynamic_table.max_size // 32).to_u64
      return 0_u64 if max_entries == 0

      # EncInsertCount = (ReqInsertCount mod (2 × MaxEntries)) + 1
      ((required_insert_count % (2_u64 * max_entries)) + 1_u64)
    end

    protected def encode_field(name : String, value : String, field_io : IO, encoder_io : IO)
      # Try to find in static table (exact match)
      if static_index = StaticTable.find(name, value)
        # Indexed Field Line (static table)
        # Pattern: 1T (T=1 for static, 0 for dynamic), 6-bit index
        encode_integer(field_io, static_index.to_u64, 6, 0xC0_u8) # 11xxxxxx
        return
      end

      # Try to find name in static table
      if name_index = StaticTable.find_name(name)
        # Literal Field Line with Name Reference (static table)
        # Pattern: 01NT (N=0 no Huffman, T=1 static)
        # We'll use N=1 if Huffman encoding is beneficial
        encode_literal_with_name_ref(field_io, name_index, value, static: true)
        return
      end

      # Try dynamic table (exact match)
      if dynamic_index = @dynamic_table.find(name, value)
        # Indexed Field Line (dynamic table)
        # We need to convert absolute index to relative
        # For simplicity in this initial implementation, use post-base indexing
        # Pattern: 0001xxxx (post-base indexed)
        relative_index = dynamic_index - @dynamic_table.base_index
        encode_integer(field_io, relative_index.to_u64, 4, 0x10_u8)
        return
      end

      # Try dynamic table (name only)
      if name_index = @dynamic_table.find_name(name)
        # Literal with name reference (dynamic table)
        relative_index = name_index - @dynamic_table.base_index
        encode_literal_with_name_ref(field_io, relative_index, value, static: false)
        return
      end

      # Literal Field Line with Literal Name
      # Pattern: 001N (N=Huffman bit for name)
      encode_literal_without_name_ref(field_io, encoder_io, name, value)
    end

    protected def encode_literal_with_name_ref(io : IO, name_index : Int32 | UInt64, value : String, static : Bool, never_index : Bool = false)
      # Literal Field Line With Name Reference
      # RFC 9204 Section 4.5.4:
      # Static:  01NT NNNN (N=Never Index bit 5, T=Table bit 4, NNNN=4-bit name index)
      # Dynamic: 0100 NNNN (post-base name reference)
      # The Huffman bit is in the value length byte, not the name byte

      value_huffman = should_use_huffman?(value)

      if static
        # Static table reference: 01NT NNNN
        prefix = 0x40_u8                 # 0100 0000 (base pattern)
        prefix |= 0x20_u8 if never_index # Set N bit (bit 5) if never-indexed
        prefix |= 0x10_u8                # Set T bit (bit 4) for static table
        encode_integer(io, name_index.to_u64, 4, prefix)
      else
        # Dynamic table reference (post-base): 0000 NHHH (N=never-index bit 3, H=3-bit index)
        prefix = 0x00_u8
        prefix |= 0x08_u8 if never_index # Set N bit (bit 3) if never-indexed
        encode_integer(io, name_index.to_u64, 3, prefix)
      end

      # Encode value (Huffman bit is in the value length byte)
      encode_string(io, value, value_huffman)
    end

    protected def encode_literal_without_name_ref(field_io : IO, encoder_io : IO, name : String, value : String, never_index : Bool = false)
      # Literal Field Line With Literal Name
      # Pattern: 001N H LLL (N=Never-indexed, H=Huffman for name, LLL=3-bit name length)

      name_huffman = should_use_huffman?(name)
      value_huffman = should_use_huffman?(value)

      prefix = 0x20_u8                  # 0010 0000
      prefix |= 0x10_u8 if never_index  # Set N bit (bit 4)
      prefix |= 0x08_u8 if name_huffman # Set H bit (bit 3)

      # Encode name length with 3-bit prefix in the first byte
      if name_huffman && @use_huffman
        encoded = Hpack::Huffman.encode(name)
        encode_integer(field_io, encoded.size.to_u64, 3, prefix)
        field_io.write(encoded)
      else
        encode_integer(field_io, name.bytesize.to_u64, 3, prefix)
        field_io.write(name.to_slice)
      end

      # Encode value (with H bit in value length prefix)
      encode_string(field_io, value, value_huffman)
    end

    protected def encode_string(io : IO, str : String, use_huffman : Bool)
      if use_huffman && @use_huffman
        encoded = Hpack::Huffman.encode(str)
        # H bit set (0x80) for Huffman encoding
        encode_integer(io, encoded.size.to_u64, 7, 0x80_u8)
        io.write(encoded)
      else
        # H bit not set (0x00) for literal
        encode_integer(io, str.bytesize.to_u64, 7, 0x00_u8)
        io.write(str.to_slice)
      end
    end

    protected def should_use_huffman?(str : String) : Bool
      return false unless @use_huffman
      Hpack::Huffman.should_encode?(str)
    end

    # Encode an integer with N-bit prefix (RFC 9204 Section 4.1.1)
    # This is the same as HPACK integer encoding (RFC 7541 Section 5.1)
    protected def encode_integer(io : IO, value : UInt64, prefix_bits : Int32, prefix_byte : UInt8 = 0_u8)
      max_prefix = (1_u64 << prefix_bits) - 1

      if value < max_prefix
        # Value fits in prefix
        io.write_byte((prefix_byte | value).to_u8)
      else
        # Value doesn't fit, use continuation
        io.write_byte((prefix_byte | max_prefix).to_u8)

        remaining = value - max_prefix
        while remaining >= 128
          io.write_byte(((remaining & 0x7F) | 0x80).to_u8)
          remaining >>= 7
        end
        io.write_byte(remaining.to_u8)
      end
    end

    # Update dynamic table size (generates encoder instruction)
    def update_dynamic_table_size(new_size : Int32) : Bytes
      io = IO::Memory.new
      # Set Dynamic Table Capacity instruction
      # Pattern: 001XXXXX (XXXXX = capacity value)
      encode_integer(io, new_size.to_u64, 5, 0x20_u8)
      @dynamic_table.update_max_size(new_size)
      io.to_slice
    end

    # Insert a header into the dynamic table (generates encoder instruction)
    def insert_with_name_reference(name_index : Int32 | UInt64, value : String, static : Bool) : Bytes
      io = IO::Memory.new

      value_huffman = should_use_huffman?(value)

      if static
        # Insert With Name Reference (static table)
        # Pattern: 1T (T=1 for static), 6-bit index
        encode_integer(io, name_index.to_u64, 6, 0xC0_u8)
      else
        # Insert With Name Reference (dynamic table)
        # Pattern: 1T (T=0 for dynamic), 6-bit index
        encode_integer(io, name_index.to_u64, 6, 0x80_u8)
      end

      # Encode value
      encode_string(io, value, value_huffman)

      # Add to our local dynamic table
      if static
        if entry = StaticTable.get(name_index.to_i)
          @dynamic_table.insert(entry[0], value)
        end
      else
        if entry = @dynamic_table.get(name_index.to_u64)
          @dynamic_table.insert(entry.name, value)
        end
      end

      io.to_slice
    end

    # Generate a Duplicate instruction (RFC 9204 Section 4.3.4)
    # Pattern: 000 Index(5+)
    def duplicate(index : UInt64) : Bytes
      io = IO::Memory.new

      # Duplicate instruction: 000xxxxx (index relative to base)
      relative_index = index - @dynamic_table.base_index
      encode_integer(io, relative_index, 5, 0x00_u8)

      # Duplicate in local table
      if entry = @dynamic_table.get(index)
        @dynamic_table.insert(entry.name, entry.value)
      end

      io.to_slice
    end

    # Insert a header with literal name into the dynamic table
    def insert_with_literal_name(name : String, value : String) : Bytes
      io = IO::Memory.new

      name_huffman = should_use_huffman?(name)
      value_huffman = should_use_huffman?(value)

      # Insert With Literal Name
      # Pattern: 01 H NameLen(5+) Name H ValueLen(7+) Value
      # H bit (bit 5) indicates Huffman encoding for the name
      prefix = 0x40_u8
      prefix |= 0x20_u8 if name_huffman # Bit 5 for name Huffman

      # Encode name length with 5-bit prefix
      if name_huffman && @use_huffman
        encoded = Hpack::Huffman.encode(name)
        encode_integer(io, encoded.size.to_u64, 5, prefix)
        io.write(encoded)
      else
        encode_integer(io, name.bytesize.to_u64, 5, prefix)
        io.write(name.to_slice)
      end

      # Encode value (H bit goes in value length byte)
      encode_string(io, value, value_huffman)

      # Add to our local dynamic table
      @dynamic_table.insert(name, value)

      io.to_slice
    end
  end
end
