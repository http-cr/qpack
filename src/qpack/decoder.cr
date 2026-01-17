require "http/headers"
require "./static_table"
require "./dynamic_table"
require "hpack/huffman"

module QPACK
  # QPACK Decoder (RFC 9204)
  #
  # Decodes HTTP headers from HTTP/3 using QPACK compression.
  # Unlike HPACK, QPACK is designed for out-of-order delivery on QUIC streams.
  # Stream state for blocked stream management
  private struct StreamState
    property? blocked : Bool
    property required_insert_count : UInt64
    property largest_reference : UInt64
    property pending_headers : Bytes?

    def initialize(@required_insert_count : UInt64, @largest_reference : UInt64 = 0_u64, @blocked : Bool = false, @pending_headers : Bytes? = nil)
    end
  end

  class Decoder
    getter dynamic_table : DynamicTable

    # Known Received Count - tracks which dynamic table entries this decoder knows about
    @known_received_count : UInt64

    # Track per-stream state for blocking
    @stream_states : Hash(UInt64, StreamState)

    def initialize(max_table_size : Int32 = 4096)
      @dynamic_table = DynamicTable.new(max_table_size)
      @known_received_count = 0
      @stream_states = Hash(UInt64, StreamState).new
    end

    # Get known received count (for generating Insert Count Increment instructions)
    def known_received_count : UInt64
      @known_received_count
    end

    # Check if a stream is blocked
    def stream_blocked?(stream_id : UInt64) : Bool
      if state = @stream_states[stream_id]?
        state.blocked?
      else
        false
      end
    end

    # Get count of blocked streams
    def blocked_stream_count : Int32
      @stream_states.values.count(&.blocked)
    end

    # Cancel a stream (clean up state)
    def cancel_stream(stream_id : UInt64)
      @stream_states.delete(stream_id)
    end

    # Result of decoding operation
    struct DecodeResult
      getter headers : HTTP::Headers?
      getter? blocked : Bool
      getter required_insert_count : UInt64
      getter error : String?

      def initialize(@headers : HTTP::Headers? = nil, @blocked : Bool = false, @required_insert_count : UInt64 = 0_u64, @error : String? = nil)
      end

      def success? : Bool
        !blocked? && !headers.nil? && error.nil?
      end
    end

    # Decode a field section (from HEADERS frame)
    # Returns DecodeResult indicating success, blocking, or error
    def decode(field_section : Bytes, stream_id : UInt64? = nil) : DecodeResult
      io = IO::Memory.new(field_section, writeable: false)

      # Decode prefix (Required Insert Count and Delta Base)
      required_insert_count, base = decode_prefix(io)

      # Check if we need to block this stream
      if required_insert_count > @dynamic_table.insertion_count
        # We don't have all the required entries yet - block
        if stream_id
          @stream_states[stream_id] = StreamState.new(
            required_insert_count: required_insert_count,
            blocked: true,
            pending_headers: field_section
          )
        end

        return DecodeResult.new(
          headers: nil,
          blocked: true,
          required_insert_count: required_insert_count
        )
      end

      # We have all required entries - decode
      headers = HTTP::Headers.new

      begin
        # Decode field lines
        while io.pos < io.size
          decode_field_line(io, headers, base)
        end

        # Update known received count
        @known_received_count = Math.max(@known_received_count, required_insert_count)

        # Update stream state (unblocked, successful)
        if stream_id
          @stream_states[stream_id] = StreamState.new(
            required_insert_count: required_insert_count,
            blocked: false
          )
        end

        DecodeResult.new(
          headers: headers,
          blocked: false,
          required_insert_count: required_insert_count
        )
      rescue ex
        DecodeResult.new(
          headers: nil,
          blocked: false,
          required_insert_count: required_insert_count,
          error: ex.message
        )
      end
    end

    # Try to unblock blocked streams after dynamic table update
    # Returns array of {stream_id, headers} for newly unblocked streams
    def try_unblock_streams : Array({UInt64, HTTP::Headers})
      unblocked = [] of {UInt64, HTTP::Headers}

      @stream_states.each do |stream_id, state|
        next unless state.blocked?
        next if state.required_insert_count > @dynamic_table.insertion_count
        # Try to decode again if we have pending headers
        if pending = state.pending_headers
          result = decode(pending, stream_id)
          if result.success?
            if headers = result.headers
              unblocked << {stream_id, headers}
            end
          end
        end
      end

      unblocked
    end

    # Process encoder stream instructions
    # These update the dynamic table and may unblock streams
    # Returns array of {stream_id, headers} for newly unblocked streams
    def process_encoder_instructions(instructions : Bytes) : Array({UInt64, HTTP::Headers})
      io = IO::Memory.new(instructions, writeable: false)
      table_modified = false

      while io.pos < io.size
        first_byte = io.read_byte
        return [] of {UInt64, HTTP::Headers} if first_byte.nil?

        # Rewind to re-read the byte in decode methods
        io.pos -= 1

        # Determine instruction type by bit pattern
        if (first_byte & 0x80) == 0x80
          # Insert With Name Reference: 1T (T=table bit)
          process_insert_with_name_reference(io)
          table_modified = true
        elsif (first_byte & 0xC0) == 0x40
          # Insert With Literal Name: 01
          process_insert_with_literal_name(io)
          table_modified = true
        elsif (first_byte & 0xE0) == 0x20
          # Set Dynamic Table Capacity: 001
          process_set_dynamic_table_capacity(io)
        elsif (first_byte & 0xE0) == 0x00
          # Duplicate: 000
          process_duplicate(io)
          table_modified = true
        else
          raise EncoderStreamError.new("Unknown encoder instruction: 0x#{first_byte.to_s(16)}")
        end
      end

      # Update known received count
      @known_received_count = @dynamic_table.insertion_count

      # Try to unblock any waiting streams
      if table_modified
        try_unblock_streams
      else
        [] of {UInt64, HTTP::Headers}
      end
    end

    private def decode_prefix(io : IO) : {UInt64, Int32}
      # RFC 9204 Section 4.5.1
      # Required Insert Count (8-bit prefix)
      encoded_ric = decode_integer(io, 8)

      # Decode Required Insert Count from encoded value
      required_insert_count = decode_required_insert_count(encoded_ric)

      # RFC 9204: Check for Required Insert Count smaller than expected
      # This is a MUST condition - treat as connection error
      if required_insert_count < @known_received_count
        raise DecompressionError.new("Required Insert Count (#{required_insert_count}) smaller than expected (#{@known_received_count})")
      end

      # RFC 9204: MAY treat larger-than-expected RIC as error (we log but allow)
      # This could indicate encoder is ahead, which is valid

      # Delta Base (7-bit prefix with sign bit)
      first_byte = io.read_byte
      raise IO::EOFError.new if first_byte.nil?

      sign = (first_byte & 0x80) != 0
      io.pos -= 1

      delta = decode_integer(io, 7)

      # Calculate Base from Required Insert Count and Delta Base
      # RFC 9204 Section 4.5.1.2: Base MUST NOT be negative
      base = if sign
               # Sign=1: Base = RequiredInsertCount - DeltaBase - 1
               # RFC 9204: MUST treat as invalid if RIC <= Delta Base
               if required_insert_count <= delta
                 raise DecompressionError.new("Invalid field section: Sign=1 with RequiredInsertCount (#{required_insert_count}) <= DeltaBase (#{delta})")
               end
               calculated_base = required_insert_count.to_i64 - delta.to_i64 - 1
               if calculated_base < 0
                 raise DecompressionError.new("Invalid field section: Base would be negative (#{calculated_base})")
               end
               calculated_base.to_i32
             else
               # Sign=0: Base = RequiredInsertCount + DeltaBase
               (required_insert_count + delta).to_i32
             end

      {required_insert_count, base}
    end

    # Decode Required Insert Count according to RFC 9204 Section 4.5.1.1
    private def decode_required_insert_count(encoded_insert_count : UInt64) : UInt64
      return 0_u64 if encoded_insert_count == 0

      max_entries = (@dynamic_table.max_size // 32).to_u64
      return 0_u64 if max_entries == 0

      # FullRange = 2 × MaxEntries
      full_range = 2_u64 * max_entries

      # ReqInsertCount = EncInsertCount - 1
      # But we need to handle wrapping using the Total Number of Inserts
      total_number_of_inserts = @dynamic_table.insertion_count

      # If EncInsertCount > TotalNumberOfInserts mod FullRange,
      # then ReqInsertCount = EncInsertCount - 1
      # else ReqInsertCount = EncInsertCount + FullRange - 1
      max_value = total_number_of_inserts + full_range
      max_wrapped = (max_value // full_range) * full_range
      req_insert_count = max_wrapped + encoded_insert_count - 1_u64

      # Ensure it's not greater than TotalNumberOfInserts
      if req_insert_count > total_number_of_inserts
        if req_insert_count >= full_range
          req_insert_count -= full_range
        end
      end

      req_insert_count.to_u64
    end

    private def decode_field_line(io : IO, headers : HTTP::Headers, base : Int32)
      first_byte = io.read_byte
      raise IO::EOFError.new if first_byte.nil?

      # Rewind to re-read in decode methods
      io.pos -= 1

      if (first_byte & 0xC0) == 0xC0
        # Indexed Field Line (static): 11
        decode_indexed_static(io, headers)
      elsif (first_byte & 0x80) == 0x80
        # Indexed Field Line (dynamic): 10
        decode_indexed_dynamic(io, headers, base)
      elsif (first_byte & 0xF0) == 0x10
        # Indexed Field Line (post-base): 0001
        decode_indexed_post_base(io, headers, base)
      elsif (first_byte & 0xD0) == 0x50
        # Literal With Name Reference (static): 01N1 (N can be 0 or 1)
        decode_literal_static_name(io, headers)
      elsif (first_byte & 0xD0) == 0x40
        # Literal With Name Reference (dynamic): 01N0 (N can be 0 or 1)
        decode_literal_dynamic_name(io, headers, base)
      elsif (first_byte & 0xF8) == 0x00
        # Literal With Post-Base Name Reference: 0000N
        decode_literal_post_base_name(io, headers, base)
      elsif (first_byte & 0xE0) == 0x20
        # Literal With Literal Name: 001NH
        decode_literal_literal_name(io, headers)
      else
        raise "Unknown field line type: #{first_byte.to_s(2)}"
      end
    end

    private def decode_indexed_static(io : IO, headers : HTTP::Headers)
      index = decode_integer(io, 6).to_i32

      if entry = StaticTable.get(index)
        headers.add(entry[0], entry[1])
      else
        raise "Invalid static table index: #{index}"
      end
    end

    private def decode_indexed_dynamic(io : IO, headers : HTTP::Headers, base : Int32)
      relative_index = decode_integer(io, 6)

      # Calculate absolute index (handle potential underflow)
      if base.to_i64 >= relative_index.to_i64
        absolute_index = (base.to_i64 - relative_index.to_i64).to_u64
      else
        raise "Invalid dynamic table relative index: base=#{base}, relative=#{relative_index}"
      end

      if entry = @dynamic_table.get(absolute_index)
        headers.add(entry.name, entry.value)
      else
        raise "Invalid dynamic table index: #{absolute_index}"
      end
    end

    private def decode_indexed_post_base(io : IO, headers : HTTP::Headers, base : Int32)
      relative_index = decode_integer(io, 4)
      absolute_index = base.to_u64 + relative_index

      if entry = @dynamic_table.get(absolute_index)
        headers.add(entry.name, entry.value)
      else
        raise "Invalid post-base dynamic table index: #{absolute_index}"
      end
    end

    private def decode_literal_static_name(io : IO, headers : HTTP::Headers)
      # 0101 NH (N=never index, H=Huffman for value)
      first_byte = io.read_byte
      raise IO::EOFError.new if first_byte.nil?

      _huffman = (first_byte & 0x08) != 0
      io.pos -= 1

      name_index = decode_integer(io, 4).to_i32

      if entry = StaticTable.get(name_index)
        name = entry[0]
        value = decode_string(io)
        headers.add(name, value)
      else
        raise "Invalid static table name index: #{name_index}"
      end
    end

    private def decode_literal_dynamic_name(io : IO, headers : HTTP::Headers, base : Int32)
      # 0100 NH (N=never index, H=Huffman for value)
      first_byte = io.read_byte
      raise IO::EOFError.new if first_byte.nil?

      _huffman = (first_byte & 0x08) != 0
      io.pos -= 1

      relative_index = decode_integer(io, 4)

      # Calculate absolute index (handle potential underflow)
      if base.to_i64 >= relative_index.to_i64
        absolute_index = (base.to_i64 - relative_index.to_i64).to_u64
      else
        raise "Invalid dynamic table relative index: base=#{base}, relative=#{relative_index}"
      end

      if entry = @dynamic_table.get(absolute_index)
        name = entry.name
        value = decode_string(io)
        headers.add(name, value)
      else
        raise "Invalid dynamic table name index: #{absolute_index}"
      end
    end

    private def decode_literal_post_base_name(io : IO, headers : HTTP::Headers, base : Int32)
      # 0000 NH (N=never index, H=Huffman for value)
      first_byte = io.read_byte
      raise IO::EOFError.new if first_byte.nil?

      _huffman = (first_byte & 0x08) != 0
      io.pos -= 1

      relative_index = decode_integer(io, 3)
      absolute_index = base.to_u64 + relative_index

      if entry = @dynamic_table.get(absolute_index)
        name = entry.name
        value = decode_string(io)
        headers.add(name, value)
      else
        raise "Invalid post-base dynamic table name index: #{absolute_index}"
      end
    end

    private def decode_literal_literal_name(io : IO, headers : HTTP::Headers)
      # 001N H LLL (N=Never-indexed, H=Huffman for name, LLL=name length)
      # Bit 4 = N (Never-indexed), Bit 3 = H (Huffman), Bits 2-0 = Name length
      first_byte = io.read_byte
      raise IO::EOFError.new if first_byte.nil?

      name_huffman = (first_byte & 0x08) != 0 # Bit 3 is H (Huffman for name)

      # Rewind to decode name length with 3-bit prefix
      io.pos -= 1

      # Decode name (the first byte includes 001NH pattern, so we use 3-bit prefix for length)
      name_length = decode_integer(io, 3).to_i32

      # RFC 9204 Section 7.4: Validate name length
      if name_length > MAX_STRING_LENGTH
        raise LimitError.new("Name literal length (#{name_length}) exceeds maximum (#{MAX_STRING_LENGTH})")
      end

      name_bytes = Bytes.new(name_length)
      io.read_fully(name_bytes) if name_length > 0
      name = name_huffman ? Hpack::Huffman.decode(name_bytes) : String.new(name_bytes)

      # Decode value
      value = decode_string(io)

      headers.add(name, value)
    end

    private def decode_string(io : IO, prefix_bits : Int32 = 7) : String
      # Read length with Huffman bit
      first_byte = io.read_byte
      raise IO::EOFError.new if first_byte.nil?

      huffman = (first_byte & 0x80) != 0
      io.pos -= 1

      length = decode_integer(io, prefix_bits).to_i32

      # RFC 9204 Section 7.4: Implementation limit for string literals
      # SHOULD be large enough to process largest individual field
      if length > MAX_STRING_LENGTH
        raise LimitError.new("String literal length (#{length}) exceeds maximum (#{MAX_STRING_LENGTH})")
      end

      if length == 0
        return ""
      end

      bytes = Bytes.new(length)
      io.read_fully(bytes)

      if huffman
        Hpack::Huffman.decode(bytes)
      else
        String.new(bytes)
      end
    end

    private def process_insert_with_name_reference(io : IO)
      first_byte = io.read_byte
      raise EncoderStreamError.new("Unexpected EOF in Insert With Name Reference") if first_byte.nil?

      static = (first_byte & 0x40) != 0
      io.pos -= 1

      begin
        name_index = decode_integer(io, 6)
        value = decode_string(io)
      rescue IO::EOFError
        raise EncoderStreamError.new("Unexpected EOF in Insert With Name Reference")
      end

      if static
        # RFC 9204 Section 4.3.2: Static table reference must be valid
        entry = StaticTable.get(name_index.to_i32)
        raise EncoderStreamError.new("Invalid static table reference: #{name_index}") if entry.nil?
        @dynamic_table.insert(entry[0], value)
      else
        # RFC 9204 Section 4.3.2: Dynamic table reference must be valid
        entry = @dynamic_table.get(name_index)
        raise EncoderStreamError.new("Invalid dynamic table reference: #{name_index}") if entry.nil?
        @dynamic_table.insert(entry.name, value)
      end
    end

    private def process_insert_with_literal_name(io : IO)
      # 01 H NameLen(5+) Name H ValueLen(7+) Value
      # H bit (bit 5) indicates Huffman encoding for the name
      first_byte = io.read_byte
      raise EncoderStreamError.new("Unexpected EOF in Insert With Literal Name") if first_byte.nil?

      name_huffman = (first_byte & 0x20) != 0 # Bit 5 is H (Huffman for name)

      io.pos -= 1

      begin
        # Decode name length (using 5-bit prefix: bits 4-0)
        name_length = decode_integer(io, 5).to_i32

        # RFC 9204 Section 7.4: Validate string length
        if name_length > MAX_STRING_LENGTH
          raise EncoderStreamError.new("Name literal too long: #{name_length}")
        end

        name_bytes = Bytes.new(name_length)
        io.read_fully(name_bytes) if name_length > 0
        name = name_huffman ? Hpack::Huffman.decode(name_bytes) : String.new(name_bytes)

        # Decode value
        value = decode_string(io)
      rescue IO::EOFError
        raise EncoderStreamError.new("Unexpected EOF in Insert With Literal Name")
      end

      @dynamic_table.insert(name, value)
    end

    private def process_set_dynamic_table_capacity(io : IO)
      capacity = decode_integer(io, 5).to_i32
      @dynamic_table.update_max_size(capacity)
    end

    private def process_duplicate(io : IO)
      index = decode_integer(io, 5)

      # RFC 9204 Section 4.3.4: Dynamic table reference must be valid
      entry = @dynamic_table.get(index)
      raise EncoderStreamError.new("Invalid dynamic table reference in Duplicate: #{index}") if entry.nil?

      @dynamic_table.insert(entry.name, entry.value)
    end

    # Decode an integer with N-bit prefix (RFC 9204 Section 4.1.1)
    # This is the same as HPACK integer decoding (RFC 7541 Section 5.1)
    # RFC 9204 Section 7.4: MUST be able to decode integers up to 62 bits
    private def decode_integer(io : IO, prefix_bits : Int32, skip_prefix : UInt8? = nil) : UInt64
      first_byte = io.read_byte
      raise IO::EOFError.new if first_byte.nil?

      max_prefix = (1_u64 << prefix_bits) - 1
      value = (first_byte & max_prefix).to_u64

      if value < max_prefix
        # Value fits in prefix
        # RFC 9204 Section 7.4: Check implementation limit
        if value > MAX_INTEGER_VALUE
          raise LimitError.new("Integer value (#{value}) exceeds maximum (#{MAX_INTEGER_VALUE})")
        end
        return value
      end

      # Value doesn't fit, read continuation bytes
      multiplier = 0_u64
      bytes_read = 0
      loop do
        byte = io.read_byte
        raise IO::EOFError.new if byte.nil?

        # RFC 9204: Prevent excessive integer size
        bytes_read += 1
        if bytes_read > 9 # 62 bits / 7 bits per byte = ~9 bytes max
          raise DecompressionError.new("Integer encoding too long (exceeds 62 bits)")
        end

        value += ((byte & 0x7F).to_u64 << multiplier)

        # Check for overflow / exceeding limit
        if value > MAX_INTEGER_VALUE
          raise LimitError.new("Integer value (#{value}) exceeds maximum (#{MAX_INTEGER_VALUE})")
        end

        multiplier += 7

        break if (byte & 0x80) == 0
      end

      value
    end

    # Encode an integer with N-bit prefix (same as encoder)
    private def encode_integer(io : IO, value : UInt64, prefix_bits : Int32, prefix_byte : UInt8 = 0_u8)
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

    # Generate Section Acknowledgment instruction (RFC 9204 Section 4.4.1)
    # Pattern: 1 StreamID(7+)
    def section_acknowledgment(stream_id : UInt64) : Bytes
      io = IO::Memory.new
      encode_integer(io, stream_id, 7, 0x80_u8)
      io.to_slice
    end

    # Generate Stream Cancellation instruction (RFC 9204 Section 4.4.2)
    # Pattern: 01 StreamID(6+)
    def stream_cancellation(stream_id : UInt64) : Bytes
      io = IO::Memory.new
      encode_integer(io, stream_id, 6, 0x40_u8)
      io.to_slice
    end

    # Generate Insert Count Increment instruction (RFC 9204 Section 4.4.3)
    # Pattern: 00 Increment(6+)
    def insert_count_increment(increment : UInt64) : Bytes
      io = IO::Memory.new
      encode_integer(io, increment, 6, 0x00_u8)
      io.to_slice
    end
  end
end
