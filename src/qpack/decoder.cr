require "http/headers"
require "./errors"
require "./static_table"
require "./dynamic_table"
require "./encoder"
require "hpack/huffman"

module QPACK
  # Stream state for blocked stream management
  private struct StreamState
    property? blocked : Bool
    property required_insert_count : UInt64
    property pending_headers : Bytes?

    def initialize(@required_insert_count : UInt64, @blocked : Bool = false, @pending_headers : Bytes? = nil)
    end
  end

  # Stateful QPACK header decoder (RFC 9204 Section 2.2).
  #
  # Decodes QPACK field sections from HTTP/3 `HEADERS` frames, applies encoder
  # stream instructions to its dynamic table, buffers blocked streams that
  # arrive before the required dynamic table insertions, and generates decoder
  # stream instructions (`section_acknowledgment`, `stream_cancellation`,
  # `insert_count_increment`).
  #
  # ```
  # encoder = QPACK::Encoder.new
  # decoder = QPACK::Decoder.new
  #
  # headers = QPACK::Headers.new([{":method", "GET"}, {":path", "/"}, {"x-a", "1"}])
  # field_section, enc_instructions, _ric, _blocks = encoder.encode(headers, stream_id: 0_u64)
  #
  # # Out-of-order delivery: field section arrives before encoder instructions
  # result = decoder.decode(field_section, stream_id: 0_u64)
  # result.blocked? # => true
  #
  # # Once encoder instructions arrive, blocked streams are automatically unblocked
  # unblocked = decoder.process_encoder_instructions(enc_instructions)
  # unblocked.size # => 1
  # ```
  class Decoder
    # Dynamic table maintained by this decoder.
    getter dynamic_table : DynamicTable

    # Maximum permitted byte capacity of the dynamic table (`SETTINGS_QPACK_MAX_TABLE_CAPACITY`).
    getter max_table_capacity : Int32

    # Maximum number of streams allowed to be blocked simultaneously (`SETTINGS_QPACK_BLOCKED_STREAMS`).
    getter max_blocked_streams : Int32

    # Highest insertion count known to have been received and processed by this decoder.
    getter known_received_count : UInt64

    @stream_states : Hash(UInt64, StreamState)

    # Creates a new `Decoder`.
    #
    # - `max_table_size`: maximum dynamic table capacity in bytes (default `4096`).
    # - `max_blocked_streams`: maximum concurrently blocked streams (default `100`).
    #
    # Raises `EncoderStreamError` if `max_table_size` is negative.
    #
    # ```
    # decoder = QPACK::Decoder.new(max_table_size: 4096, max_blocked_streams: 100)
    # decoder.blocked_stream_count # => 0
    # ```
    def initialize(max_table_size : Int32 = 4096, @max_blocked_streams : Int32 = 100)
      @max_table_capacity = max_table_size
      @dynamic_table = DynamicTable.new(max_table_size)
      @known_received_count = 0_u64
      @stream_states = Hash(UInt64, StreamState).new
    end

    # Returns `true` if `stream_id` is currently blocked waiting for dynamic
    # table insertions.
    #
    # ```
    # decoder = QPACK::Decoder.new
    # decoder.stream_blocked?(0_u64) # => false
    # ```
    def stream_blocked?(stream_id : UInt64) : Bool
      if state = @stream_states[stream_id]?
        state.blocked?
      else
        false
      end
    end

    # Returns the number of streams currently blocked awaiting dynamic table updates.
    #
    # ```
    # decoder = QPACK::Decoder.new
    # decoder.blocked_stream_count # => 0
    # ```
    def blocked_stream_count : Int32
      @stream_states.each_value.count(&.blocked?)
    end

    # Removes any tracked or blocked state for `stream_id`.
    #
    # Call this when a QUIC stream is reset or aborted, alongside sending a
    # `#stream_cancellation` instruction on the decoder stream.
    #
    # ```
    # decoder = QPACK::Decoder.new
    # decoder.cancel_stream(4_u64)
    # decoder.stream_blocked?(4_u64) # => false
    # ```
    def cancel_stream(stream_id : UInt64) : Nil
      @stream_states.delete(stream_id)
    end

    # Outcome of a `Decoder#decode` call.
    #
    # A `DecodeResult` represents one of three states:
    # 1. **Success** (`#success? == true`): `headers` is populated and `blocked?` is `false`.
    # 2. **Blocked** (`#blocked? == true`): `required_insert_count` exceeds the
    #    decoder's current `dynamic_table.insertion_count`; call
    #    `Decoder#process_encoder_instructions` when encoder stream bytes arrive.
    # 3. **Error** (`#error` non-`nil`): field-line decoding failed (e.g. invalid
    #    index, Huffman error, limit error, or truncated input).
    #
    # ```
    # result = decoder.decode(field_section, stream_id: 0_u64)
    # if result.success?
    #   puts result.headers
    # elsif result.blocked?
    #   puts "Waiting for insertion count #{result.required_insert_count}"
    # else
    #   puts "Decode error: #{result.error}"
    # end
    # ```
    struct DecodeResult
      # Decoded header list on success, or `nil` if blocked or failed.
      getter headers : HeaderList?

      # `true` if decoding is blocked waiting for dynamic table insertions.
      getter? blocked : Bool

      # Required Insert Count decoded from the field section prefix (RFC 9204 Section 4.5.1.1).
      getter required_insert_count : UInt64

      # Human-readable error message if field-line decoding failed, or `nil` otherwise.
      getter error : String?

      # Creates a new `DecodeResult`.
      #
      # ```
      # res = QPACK::Decoder::DecodeResult.new(headers: QPACK::Headers.new([{":status", "200"}]))
      # res.success? # => true
      # ```
      def initialize(@headers : HeaderList? = nil, @blocked : Bool = false, @required_insert_count : UInt64 = 0_u64, @error : String? = nil)
      end

      # Returns `true` if decoding succeeded (not blocked, `headers` is present,
      # and `error` is `nil`).
      #
      # ```
      # res = QPACK::Decoder::DecodeResult.new(blocked: true, required_insert_count: 2_u64)
      # res.success? # => false
      # ```
      def success? : Bool
        !blocked? && !headers.nil? && error.nil?
      end

      # Converts non-pseudo headers from `#headers` into a standard library
      # `HTTP::Headers`, or returns `nil` if `#headers` is `nil`.
      #
      # Pseudo-headers (names starting with `':'`) are omitted.
      #
      # ```
      # headers = QPACK::Headers.new([{":status", "200"}, {"server", "crystal"}])
      # res = QPACK::Decoder::DecodeResult.new(headers: headers)
      # res.to_http_headers.try(&.["server"]) # => "crystal"
      # ```
      def to_http_headers : HTTP::Headers?
        list = @headers
        return nil unless list
        http_headers = HTTP::Headers.new
        list.each do |name, value|
          next if name.starts_with?(':')
          http_headers.add(name, value)
        end
        http_headers
      end
    end

    # Decodes a QPACK encoded field section (RFC 9204 Section 4.5).
    #
    # If `required_insert_count > dynamic_table.insertion_count`, the stream is
    # marked blocked (caching `field_section` when `stream_id` is provided) and
    # a blocked `DecodeResult` is returned.
    #
    # Field-line decompression, Huffman, limit, and EOF errors are captured in
    # the returned `DecodeResult#error`.
    #
    # Raises `DecompressionError` if the field section prefix is malformed or if
    # blocking `stream_id` would exceed `max_blocked_streams`.
    #
    # ```
    # encoder = QPACK::Encoder.new
    # decoder = QPACK::Decoder.new
    # field_section, enc_inst, _ric, _ = encoder.encode(QPACK::Headers.new([{":method", "GET"}]), 0_u64)
    # decoder.process_encoder_instructions(enc_inst) unless enc_inst.empty?
    #
    # result = decoder.decode(field_section, stream_id: 0_u64)
    # result.success? # => true
    # ```
    def decode(field_section : Bytes, stream_id : UInt64? = nil) : DecodeResult
      io = IO::Memory.new(field_section, writable: false)

      required_insert_count, base = decode_prefix(io)

      # Check if we need to block this stream
      if required_insert_count > @dynamic_table.insertion_count
        return block_stream(stream_id, field_section, required_insert_count)
      end

      begin
        headers = decode_field_lines(io, base, required_insert_count)

        @known_received_count = required_insert_count if required_insert_count > @known_received_count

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
      rescue ex : Hpack::HuffmanError
        DecodeResult.new(
          headers: nil,
          blocked: false,
          required_insert_count: required_insert_count,
          error: "Huffman decoding error: #{ex.message}"
        )
      rescue ex : DecompressionError | LimitError | IO::EOFError
        DecodeResult.new(
          headers: nil,
          blocked: false,
          required_insert_count: required_insert_count,
          error: ex.message
        )
      end
    end

    private def block_stream(stream_id : UInt64?, field_section : Bytes, required_insert_count : UInt64) : DecodeResult
      if stream_id
        already_blocked = stream_blocked?(stream_id)
        if !already_blocked && blocked_stream_count >= @max_blocked_streams
          raise DecompressionError.new("Maximum blocked streams (#{@max_blocked_streams}) exceeded")
        end
        @stream_states[stream_id] = StreamState.new(
          required_insert_count: required_insert_count,
          blocked: true,
          pending_headers: field_section
        )
      end

      DecodeResult.new(
        headers: nil,
        blocked: true,
        required_insert_count: required_insert_count
      )
    end

    private def decode_field_lines(io : IO::Memory, base : UInt64, required_insert_count : UInt64) : Headers
      headers = Headers.new
      largest_reference = 0_u64

      while io.pos < io.size
        ref = decode_field_line(io, headers, base, required_insert_count)
        largest_reference = ref if ref > largest_reference
      end

      # RFC 9204 Section 4.5.1: Required Insert Count MUST equal largest referenced dynamic index + 1 (or 0 if none)
      if required_insert_count != largest_reference
        raise DecompressionError.new("Required Insert Count (#{required_insert_count}) does not match largest reference (#{largest_reference})")
      end

      headers
    end

    # Attempts to decode all currently blocked streams whose
    # `required_insert_count <= dynamic_table.insertion_count`.
    #
    # Returns an array of `{stream_id, headers}` tuples for each stream that
    # was successfully unblocked and decoded.
    #
    # ```
    # unblocked = decoder.try_unblock_streams
    # unblocked.each do |stream_id, headers|
    #   puts "Unblocked stream #{stream_id}: #{headers.size} headers"
    # end
    # ```
    def try_unblock_streams : Array({UInt64, HeaderList})
      unblocked = Array({UInt64, HeaderList}).new

      @stream_states.each do |stream_id, state|
        next unless state.blocked?
        next if state.required_insert_count > @dynamic_table.insertion_count
        if pending = state.pending_headers
          result = decode(pending, stream_id)
          if result.success? && (headers = result.headers)
            unblocked << {stream_id, headers}
          end
        end
      end

      unblocked
    end

    # Processes one or more QPACK encoder stream instructions (RFC 9204 Section 4.3):
    # - Set Dynamic Table Capacity (`001 Capacity(5+)`)
    # - Insert With Name Reference (`1T NameIndex(6+)`)
    # - Insert With Literal Name (`01 H NameLen(5+)`)
    # - Duplicate (`000 Index(5+)`)
    #
    # Automatically attempts to unblock any waiting streams when new entries are
    # inserted, returning an array of `{stream_id, headers}` tuples for streams
    # that became decodable.
    #
    # Raises `EncoderStreamError` on malformed instructions, invalid or evicted
    # table references, capacity violations, Huffman errors, or limit errors.
    #
    # ```
    # unblocked = decoder.process_encoder_instructions(enc_instructions)
    # unblocked.each do |stream_id, headers|
    #   puts "Decoded stream #{stream_id}: #{headers[":method"]?}"
    # end
    # ```
    def process_encoder_instructions(instructions : Bytes) : Array({UInt64, HeaderList})
      io = IO::Memory.new(instructions, writable: false)
      table_modified = false

      while io.pos < io.size
        first_byte = io.read_byte
        break if first_byte.nil?
        table_modified = true if dispatch_encoder_instruction(io, first_byte)
      end

      @known_received_count = @dynamic_table.insertion_count if @dynamic_table.insertion_count > @known_received_count

      table_modified ? try_unblock_streams : Array({UInt64, HeaderList}).new
    rescue ex : Hpack::HuffmanError
      raise EncoderStreamError.new("Huffman decoding error on encoder stream: #{ex.message}", cause: ex)
    rescue ex : LimitError
      raise EncoderStreamError.new(ex.message || "Limit exceeded on encoder stream", cause: ex)
    end

    private def dispatch_encoder_instruction(io : IO::Memory, first_byte : UInt8) : Bool
      if (first_byte & 0x80) == 0x80
        # Insert With Name Reference: 1T NameIndex(6+)
        process_insert_with_name_reference(io, first_byte)
        true
      elsif (first_byte & 0xC0) == 0x40
        # Insert With Literal Name: 01 H NameLen(5+)
        process_insert_with_literal_name(io, first_byte)
        true
      elsif (first_byte & 0xE0) == 0x20
        # Set Dynamic Table Capacity: 001 Capacity(5+)
        process_set_dynamic_table_capacity(io, first_byte)
        false
      else
        # Duplicate: 000 Index(5+)
        process_duplicate(io, first_byte)
        true
      end
    end

    # Encodes a Section Acknowledgment decoder stream instruction
    # (`1 StreamID(7+)`, RFC 9204 Section 4.4.1) for `stream_id`.
    #
    # Send these bytes on the QPACK decoder stream after successfully decoding
    # a field section whose `required_insert_count > 0`.
    #
    # ```
    # decoder = QPACK::Decoder.new
    # ack = decoder.section_acknowledgment(4_u64)
    # ack # => Bytes[0x84]
    # ```
    def section_acknowledgment(stream_id : UInt64) : Bytes
      io = IO::Memory.new(2)
      encode_integer(io, stream_id, 7, 0x80_u8)
      io.to_slice
    end

    # Encodes a Stream Cancellation decoder stream instruction
    # (`01 StreamID(6+)`, RFC 9204 Section 4.4.2) for `stream_id`.
    #
    # Send these bytes on the QPACK decoder stream when a stream is reset or
    # cancelled so the peer encoder can release pinned dynamic table entries.
    #
    # ```
    # decoder = QPACK::Decoder.new
    # cancel = decoder.stream_cancellation(4_u64)
    # cancel # => Bytes[0x44]
    # ```
    def stream_cancellation(stream_id : UInt64) : Bytes
      io = IO::Memory.new(2)
      encode_integer(io, stream_id, 6, 0x40_u8)
      io.to_slice
    end

    # Encodes an Insert Count Increment decoder stream instruction
    # (`00 Increment(6+)`, RFC 9204 Section 4.4.3).
    #
    # Notifies the peer encoder that `increment` additional dynamic table
    # entries have been received on the encoder stream. Per RFC 9204 Section
    # 4.4.3, `increment` MUST be non-zero.
    #
    # ```
    # decoder = QPACK::Decoder.new
    # inc = decoder.insert_count_increment(3_u64)
    # inc # => Bytes[0x03]
    # ```
    def insert_count_increment(increment : UInt64) : Bytes
      io = IO::Memory.new(2)
      encode_integer(io, increment, 6, 0x00_u8)
      io.to_slice
    end

    private def decode_prefix(io : IO) : {UInt64, UInt64}
      first_ric_byte = io.read_byte
      raise DecompressionError.new("Unexpected EOF reading Required Insert Count") if first_ric_byte.nil?
      encoded_ric = decode_integer(io, first_ric_byte, 8)
      required_insert_count = decode_required_insert_count(encoded_ric)

      first_delta_byte = io.read_byte
      raise DecompressionError.new("Unexpected EOF reading Delta Base") if first_delta_byte.nil?

      sign = (first_delta_byte & 0x80) != 0
      delta = decode_integer(io, first_delta_byte, 7)

      # RFC 9204 Section 4.5.1.2:
      # S=0: Base = RequiredInsertCount + DeltaBase
      # S=1: Base = RequiredInsertCount - DeltaBase - 1 (MUST NOT be negative)
      base = if sign
               if required_insert_count <= delta
                 raise DecompressionError.new("Invalid field section: Sign=1 with RequiredInsertCount (#{required_insert_count}) <= DeltaBase (#{delta})")
               end
               required_insert_count - delta - 1_u64
             else
               if delta > MAX_INTEGER_VALUE - required_insert_count
                 raise DecompressionError.new("Base overflow")
               end
               required_insert_count + delta
             end

      {required_insert_count, base}
    end

    # RFC 9204 Section 4.5.1.1: Required Insert Count decoding algorithm
    private def decode_required_insert_count(encoded_insert_count : UInt64) : UInt64
      return 0_u64 if encoded_insert_count == 0

      max_entries = (@max_table_capacity // 32).to_u64
      if max_entries == 0
        raise DecompressionError.new("Non-zero Encoded Insert Count (#{encoded_insert_count}) with MaxEntries == 0")
      end

      full_range = 2_u64 * max_entries
      if encoded_insert_count > full_range
        raise DecompressionError.new("Encoded Insert Count (#{encoded_insert_count}) exceeds FullRange (#{full_range})")
      end

      total_number_of_inserts = @dynamic_table.insertion_count
      max_value = total_number_of_inserts + max_entries
      max_wrapped = (max_value // full_range) * full_range
      req_insert_count = max_wrapped + encoded_insert_count - 1_u64

      if req_insert_count > max_value
        if req_insert_count <= full_range
          raise DecompressionError.new("Invalid Encoded Insert Count (#{encoded_insert_count})")
        end
        req_insert_count -= full_range
      end

      if req_insert_count == 0
        raise DecompressionError.new("Decoded Required Insert Count is 0 for non-zero Encoded Insert Count")
      end

      req_insert_count
    end

    # Decodes one field line and returns `abs_index + 1` if a dynamic table entry was referenced, or `0_u64`.
    private def decode_field_line(io : IO::Memory, headers : HeaderList, base : UInt64, ric : UInt64) : UInt64
      first_byte = io.read_byte
      raise DecompressionError.new("Unexpected EOF reading field line") if first_byte.nil?

      if (first_byte & 0xC0) == 0xC0
        # Indexed Field Line (static): 11xxxxxx
        decode_indexed_static(io, first_byte, headers)
        0_u64
      elsif (first_byte & 0x80) == 0x80
        # Indexed Field Line (dynamic, pre-base): 10xxxxxx
        decode_indexed_dynamic(io, first_byte, headers, base, ric)
      elsif (first_byte & 0xF0) == 0x10
        # Indexed Field Line (post-base): 0001xxxx
        decode_indexed_post_base(io, first_byte, headers, base, ric)
      elsif (first_byte & 0xD0) == 0x50
        # Literal With Name Reference (static): 01N1xxxx
        decode_literal_static_name(io, first_byte, headers)
        0_u64
      elsif (first_byte & 0xD0) == 0x40
        # Literal With Name Reference (dynamic, pre-base): 01N0xxxx
        decode_literal_dynamic_name(io, first_byte, headers, base, ric)
      elsif (first_byte & 0xF0) == 0x00
        # Literal With Post-Base Name Reference: 0000Nxxx
        decode_literal_post_base_name(io, first_byte, headers, base, ric)
      elsif (first_byte & 0xE0) == 0x20
        # Literal With Literal Name: 001NHxxx
        decode_literal_literal_name(io, first_byte, headers)
        0_u64
      else
        raise DecompressionError.new("Unknown field line type: 0x#{first_byte.to_s(16)}")
      end
    end

    private def decode_indexed_static(io : IO::Memory, first_byte : UInt8, headers : Headers) : Nil
      index = decode_integer(io, first_byte, 6)
      entry = index <= Int32::MAX ? StaticTable.get(index.to_i32) : nil
      raise DecompressionError.new("Invalid static table index: #{index}") if entry.nil?
      headers.add(entry[0], entry[1])
    end

    private def decode_indexed_dynamic(io : IO::Memory, first_byte : UInt8, headers : Headers, base : UInt64, ric : UInt64) : UInt64
      relative_index = decode_integer(io, first_byte, 6)
      # RFC 9204 Section 3.2.5: abs = Base - rel - 1
      if relative_index >= base
        raise DecompressionError.new("Invalid pre-base relative index: base=#{base}, relative=#{relative_index}")
      end
      absolute_index = base - relative_index - 1_u64
      if absolute_index >= ric
        raise DecompressionError.new("Dynamic index #{absolute_index} >= Required Insert Count #{ric}")
      end

      entry = @dynamic_table.get(absolute_index)
      raise DecompressionError.new("Invalid or evicted dynamic table index: #{absolute_index}") if entry.nil?
      headers.add(entry.name, entry.value)
      absolute_index + 1_u64
    end

    private def decode_indexed_post_base(io : IO::Memory, first_byte : UInt8, headers : Headers, base : UInt64, ric : UInt64) : UInt64
      relative_index = decode_integer(io, first_byte, 4)
      if relative_index > MAX_INTEGER_VALUE - base
        raise DecompressionError.new("Post-base index overflow")
      end
      absolute_index = base + relative_index
      if absolute_index >= ric
        raise DecompressionError.new("Post-base index #{absolute_index} >= Required Insert Count #{ric}")
      end

      entry = @dynamic_table.get(absolute_index)
      raise DecompressionError.new("Invalid or evicted post-base dynamic table index: #{absolute_index}") if entry.nil?
      headers.add(entry.name, entry.value)
      absolute_index + 1_u64
    end

    private def decode_literal_static_name(io : IO::Memory, first_byte : UInt8, headers : Headers) : Nil
      name_index = decode_integer(io, first_byte, 4)
      entry = name_index <= Int32::MAX ? StaticTable.get(name_index.to_i32) : nil
      raise DecompressionError.new("Invalid static table name index: #{name_index}") if entry.nil?
      value = decode_string(io)
      headers.add(entry[0], value)
    end

    private def decode_literal_dynamic_name(io : IO::Memory, first_byte : UInt8, headers : Headers, base : UInt64, ric : UInt64) : UInt64
      relative_index = decode_integer(io, first_byte, 4)
      # RFC 9204 Section 3.2.5: abs = Base - rel - 1
      if relative_index >= base
        raise DecompressionError.new("Invalid pre-base dynamic name relative index: base=#{base}, relative=#{relative_index}")
      end
      absolute_index = base - relative_index - 1_u64
      if absolute_index >= ric
        raise DecompressionError.new("Dynamic name index #{absolute_index} >= Required Insert Count #{ric}")
      end

      entry = @dynamic_table.get(absolute_index)
      raise DecompressionError.new("Invalid or evicted dynamic table name index: #{absolute_index}") if entry.nil?
      value = decode_string(io)
      headers.add(entry.name, value)
      absolute_index + 1_u64
    end

    private def decode_literal_post_base_name(io : IO::Memory, first_byte : UInt8, headers : Headers, base : UInt64, ric : UInt64) : UInt64
      relative_index = decode_integer(io, first_byte, 3)
      if relative_index > MAX_INTEGER_VALUE - base
        raise DecompressionError.new("Post-base name index overflow")
      end
      absolute_index = base + relative_index
      if absolute_index >= ric
        raise DecompressionError.new("Post-base name index #{absolute_index} >= Required Insert Count #{ric}")
      end

      entry = @dynamic_table.get(absolute_index)
      raise DecompressionError.new("Invalid or evicted post-base dynamic table name index: #{absolute_index}") if entry.nil?
      value = decode_string(io)
      headers.add(entry.name, value)
      absolute_index + 1_u64
    end

    private def decode_literal_literal_name(io : IO::Memory, first_byte : UInt8, headers : Headers) : Nil
      name_huffman = (first_byte & 0x08) != 0
      name_length = decode_integer(io, first_byte, 3)
      name = read_string_bytes(io, name_length, name_huffman)
      value = decode_string(io)
      headers.add(name, value)
    end

    private def decode_string(io : IO::Memory) : String
      first_byte = io.read_byte
      raise IO::EOFError.new("Unexpected EOF reading string") if first_byte.nil?

      huffman = (first_byte & 0x80) != 0
      length = decode_integer(io, first_byte, 7)
      read_string_bytes(io, length, huffman)
    end

    private def read_string_bytes(io : IO::Memory, length : UInt64, huffman : Bool) : String
      if length > MAX_STRING_LENGTH
        raise LimitError.new("String literal length (#{length}) exceeds maximum (#{MAX_STRING_LENGTH})")
      end

      len = length.to_i32
      return "" if len == 0

      remaining = io.size - io.pos
      raise IO::EOFError.new("Truncated string literal: need #{len}, have #{remaining}") if len > remaining

      if huffman
        slice = io.to_slice[io.pos, len]
        io.pos += len
        Hpack::Huffman.decode(slice)
      else
        io.read_string(len)
      end
    end

    private def process_insert_with_name_reference(io : IO::Memory, first_byte : UInt8) : Nil
      static = (first_byte & 0x40) != 0
      begin
        name_index = decode_integer(io, first_byte, 6)
        value = decode_string(io)
      rescue ex : IO::EOFError | DecompressionError
        raise EncoderStreamError.new("Invalid Insert With Name Reference: #{ex.message}", cause: ex)
      end

      if static
        entry = name_index <= Int32::MAX ? StaticTable.get(name_index.to_i32) : nil
        raise EncoderStreamError.new("Invalid static table reference: #{name_index}") if entry.nil?
        @dynamic_table.insert(entry[0], value)
      else
        # RFC 9204 Section 3.2.5: encoder stream relative index: abs = insert_count - rel - 1
        if name_index >= @dynamic_table.insertion_count
          raise EncoderStreamError.new("Invalid dynamic table reference: #{name_index}")
        end
        abs_index = @dynamic_table.insertion_count - name_index - 1_u64
        entry = @dynamic_table.get(abs_index)
        raise EncoderStreamError.new("Invalid or evicted dynamic table reference: #{abs_index}") if entry.nil?
        @dynamic_table.insert(entry.name, value)
      end
    end

    private def process_insert_with_literal_name(io : IO::Memory, first_byte : UInt8) : Nil
      name_huffman = (first_byte & 0x20) != 0
      begin
        name_length = decode_integer(io, first_byte, 5)
        name = read_string_bytes(io, name_length, name_huffman)
        value = decode_string(io)
      rescue ex : IO::EOFError | DecompressionError
        raise EncoderStreamError.new("Invalid Insert With Literal Name: #{ex.message}", cause: ex)
      end

      @dynamic_table.insert(name, value)
    end

    private def process_set_dynamic_table_capacity(io : IO::Memory, first_byte : UInt8) : Nil
      capacity = decode_integer(io, first_byte, 5)
      if capacity > @max_table_capacity.to_u64
        raise EncoderStreamError.new("Dynamic table capacity (#{capacity}) exceeds maximum (#{@max_table_capacity})")
      end
      @dynamic_table.update_max_size(capacity.to_i32)
    rescue ex : IO::EOFError | DecompressionError
      raise EncoderStreamError.new("Invalid Set Dynamic Table Capacity: #{ex.message}", cause: ex)
    end

    private def process_duplicate(io : IO::Memory, first_byte : UInt8) : Nil
      rel_index = decode_integer(io, first_byte, 5)
      # RFC 9204 Section 3.2.5: encoder stream relative index: abs = insert_count - rel - 1
      if rel_index >= @dynamic_table.insertion_count
        raise EncoderStreamError.new("Invalid dynamic table reference in Duplicate: #{rel_index}")
      end
      abs_index = @dynamic_table.insertion_count - rel_index - 1_u64
      entry = @dynamic_table.get(abs_index)
      raise EncoderStreamError.new("Invalid or evicted dynamic table reference in Duplicate: #{abs_index}") if entry.nil?

      @dynamic_table.insert(entry.name, entry.value)
    rescue ex : IO::EOFError | DecompressionError
      raise EncoderStreamError.new("Invalid Duplicate instruction: #{ex.message}", cause: ex)
    end

    private def decode_integer(io : IO, first_byte : UInt8, prefix_bits : Int32) : UInt64
      max_prefix = (1_u64 << prefix_bits) - 1
      value = (first_byte & max_prefix).to_u64
      return value if value < max_prefix

      multiplier = 0_u64
      bytes_read = 0
      loop do
        byte = io.read_byte
        raise IO::EOFError.new("Unexpected EOF decoding integer") if byte.nil?

        bytes_read += 1
        if bytes_read > 9 || multiplier >= 63
          raise DecompressionError.new("Integer encoding too long (exceeds 62 bits)")
        end

        low = (byte & 0x7F).to_u64
        if low > ((MAX_INTEGER_VALUE - value) >> multiplier)
          raise LimitError.new("Integer value exceeds maximum (#{MAX_INTEGER_VALUE})")
        end
        value += low << multiplier
        multiplier += 7

        break if (byte & 0x80) == 0
      end

      value
    end

    private def encode_integer(io : IO, value : UInt64, prefix_bits : Int32, prefix_byte : UInt8 = 0_u8) : Nil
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
  end
end
