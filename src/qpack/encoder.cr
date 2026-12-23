require "http/headers"
require "./errors"
require "./headers"
require "./static_table"
require "./dynamic_table"
require "hpack/huffman"

module QPACK
  # Stateful QPACK header encoder (RFC 9204 Section 2.1).
  #
  # Encodes HTTP/3 header lists into QPACK field sections and emits any
  # corresponding dynamic table updates as encoder stream instructions. Tracks
  # `known_received_count`, unacknowledged stream references, and blocked stream
  # limits to prevent evicting entries still needed by the peer decoder and to
  # respect `SETTINGS_QPACK_BLOCKED_STREAMS`.
  #
  # ```
  # encoder = QPACK::Encoder.new(max_table_size: 4096, max_blocked_streams: 100)
  # headers = QPACK::Headers.new([{":method", "GET"}, {":path", "/"}, {"x-foo", "bar"}])
  #
  # field_section, instructions, ric, blocks = encoder.encode(headers, stream_id: 0_u64)
  # ```
  class Encoder
    # Sensitive header names that are never inserted into the dynamic table and
    # are always encoded with the Never-Indexed (`N=1`) flag set (RFC 9204 Section 2.1.3).
    #
    # Includes `"authorization"`, `"cookie"`, and `"set-cookie"`.
    NEVER_INDEXED_HEADERS = Set{
      "authorization",
      "cookie",
      "set-cookie",
    }

    # Dynamic table maintained by this encoder.
    getter dynamic_table : DynamicTable

    # Maximum number of streams allowed to be blocked awaiting dynamic table updates.
    getter max_blocked_streams : Int32

    # Maximum byte capacity permitted for the dynamic table (`SETTINGS_QPACK_MAX_TABLE_CAPACITY`).
    getter max_table_capacity : Int32

    # Highest dynamic table insertion count known to have been received by the peer decoder.
    getter known_received_count : UInt64

    # Whether Huffman coding is enabled for literal names and values (used only
    # when the Huffman-encoded representation is strictly shorter than raw bytes).
    property? use_huffman : Bool

    # Whether dynamic table insertions and dynamic references are enabled.
    property? use_dynamic_table : Bool

    @blocked_streams : Set(UInt64)
    # Per-stream list of unacknowledged sections: each section records {required_insert_count, min_referenced_index?}
    @unacked_sections : Hash(UInt64, Array(Tuple(UInt64, UInt64?)))

    # Creates a new `Encoder`.
    #
    # - `max_table_size`: maximum dynamic table capacity in bytes (default `4096`).
    # - `max_blocked_streams`: maximum concurrently blocked streams (default `100`).
    # - `use_huffman`: whether to apply Huffman coding when beneficial (default `true`).
    # - `use_dynamic_table`: whether to use the dynamic table (default `true`).
    #
    # Raises `EncoderStreamError` if `max_table_size` is negative.
    #
    # ```
    # encoder = QPACK::Encoder.new(max_table_size: 4096, max_blocked_streams: 50)
    # encoder.use_huffman?       # => true
    # encoder.use_dynamic_table? # => true
    # ```
    def initialize(max_table_size : Int32 = 4096, @max_blocked_streams : Int32 = 100, @use_huffman : Bool = true, @use_dynamic_table : Bool = true)
      @max_table_capacity = max_table_size
      @dynamic_table = DynamicTable.new(max_table_size)
      @blocked_streams = Set(UInt64).new
      @known_received_count = 0_u64
      @unacked_sections = Hash(UInt64, Array(Tuple(UInt64, UInt64?))).new
    end

    # Returns the number of streams currently tracked as potentially blocked on
    # unacknowledged dynamic table insertions.
    #
    # ```
    # encoder = QPACK::Encoder.new
    # encoder.blocked_stream_count # => 0
    # ```
    def blocked_stream_count : Int32
      @blocked_streams.size
    end

    # Advances `known_received_count` to `count` if `count` is greater than the
    # current value.
    #
    # ```
    # encoder = QPACK::Encoder.new
    # encoder.update_known_received_count(5_u64)
    # encoder.known_received_count # => 5_u64
    # ```
    def update_known_received_count(count : UInt64) : Nil
      @known_received_count = count if count > @known_received_count
    end

    # Acknowledges the oldest unacknowledged encoded field section for
    # `stream_id`, advancing `known_received_count` if applicable and clearing
    # the stream from the blocked set.
    #
    # Typically called automatically by `#process_decoder_instructions` when a
    # Section Acknowledgment is received.
    #
    # ```
    # encoder = QPACK::Encoder.new
    # headers = QPACK::Headers.new([{"x-custom", "val"}])
    # encoder.encode(headers, stream_id: 4_u64)
    # encoder.acknowledge_stream(4_u64)
    # encoder.blocked_stream_count # => 0
    # ```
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

    # Releases all unacknowledged dynamic table references and blocked state
    # associated with `stream_id` (RFC 9204 Section 2.1.1 / Section 4.4.2).
    #
    # ```
    # encoder = QPACK::Encoder.new
    # encoder.cancel_stream(4_u64)
    # ```
    def cancel_stream(stream_id : UInt64) : Nil
      @unacked_sections.delete(stream_id)
      @blocked_streams.delete(stream_id)
    end

    # Processes one or more QPACK decoder stream instructions (RFC 9204 Section 4.4):
    # - Section Acknowledgment (`1 StreamID(7+)`)
    # - Stream Cancellation (`01 StreamID(6+)`)
    # - Insert Count Increment (`00 Increment(6+)`)
    #
    # Raises `DecoderStreamError` if a Section Acknowledgment targets a stream
    # with no unacknowledged sections, if an Insert Count Increment is zero or
    # would exceed `dynamic_table.insertion_count`, or if an integer is malformed.
    #
    # ```
    # encoder = QPACK::Encoder.new
    # decoder = QPACK::Decoder.new
    # headers = QPACK::Headers.new([{"x-key", "val"}])
    # field_section, enc_inst, ric, _ = encoder.encode(headers, stream_id: 0_u64)
    # decoder.process_encoder_instructions(enc_inst)
    # decoder.decode(field_section, stream_id: 0_u64)
    #
    # ack = decoder.section_acknowledgment(0_u64)
    # encoder.process_decoder_instructions(ack)
    # encoder.known_received_count # => ric
    # ```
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

    # Encodes an ordered `Enumerable` of `{name, value}` header pairs into a
    # QPACK field section (RFC 9204 Section 4.5).
    #
    # Supports HTTP/3 pseudo-headers (`:method`, `:scheme`, `:authority`,
    # `:path`, `:status`) and duplicate header names. Header names are
    # lowercased to ASCII before encoding, and sensitive headers listed in
    # `NEVER_INDEXED_HEADERS` are never inserted into the dynamic table.
    #
    # Returns a 4-tuple `{field_section, encoder_instructions, required_insert_count, blocks}`:
    # - `field_section`: encoded bytes to place in an HTTP/3 `HEADERS` frame.
    # - `encoder_instructions`: dynamic table instructions to send on the QPACK encoder stream (may be empty).
    # - `required_insert_count`: Required Insert Count for this field section (`0` if only static/literal fields were used).
    # - `blocks`: `true` if `required_insert_count > known_received_count` (the decoder may block on this section).
    #
    # ```
    # encoder = QPACK::Encoder.new
    # headers = QPACK::Headers.new([{":method", "GET"}, {":path", "/"}, {"x-id", "42"}])
    # field_section, instructions, ric, blocks = encoder.encode(headers, stream_id: 0_u64)
    # field_section.empty? # => false
    # ```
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

    # Encodes a standard library `HTTP::Headers` instance into a QPACK field section.
    #
    # Converts `headers` into ordered `{name, value}` pairs (expanding multi-value
    # headers) and delegates to `#encode(Enumerable(Tuple(String, String)), UInt64?)`.
    # For HTTP/3 requests or responses containing pseudo-headers, pass `QPACK::Headers`
    # instead.
    #
    # ```
    # encoder = QPACK::Encoder.new
    # http_headers = HTTP::Headers{"content-type" => "application/json"}
    # field_section, instructions, ric, blocks = encoder.encode(http_headers, stream_id: 0_u64)
    # field_section.empty? # => false
    # ```
    def encode(headers : HTTP::Headers, stream_id : UInt64? = nil) : {Bytes, Bytes, UInt64, Bool}
      pairs = Headers.new(headers.size)
      headers.each do |name, values|
        values.each do |value|
          pairs.add(name, value)
        end
      end
      encode(pairs, stream_id)
    end

    # Updates the dynamic table capacity to `new_size` bytes and returns the
    # encoded Set Dynamic Table Capacity instruction (`001 Capacity(5+)`,
    # RFC 9204 Section 4.3.1).
    #
    # Raises `EncoderStreamError` if `new_size` is negative or exceeds
    # `max_table_capacity`.
    #
    # ```
    # encoder = QPACK::Encoder.new(max_table_size: 4096)
    # instruction = encoder.update_dynamic_table_size(1024)
    # encoder.dynamic_table.max_size # => 1024
    # ```
    def update_dynamic_table_size(new_size : Int32) : Bytes
      raise EncoderStreamError.new("Capacity (#{new_size}) exceeds max_table_capacity (#{@max_table_capacity})") if new_size > @max_table_capacity
      io = IO::Memory.new(4)
      encode_integer(io, new_size.to_u64, 5, 0x20_u8)
      @dynamic_table.update_max_size(new_size)
      io.to_slice
    end

    # Inserts an entry into the dynamic table referencing an existing header
    # name from the static or dynamic table, and returns the encoded Insert With
    # Name Reference instruction (`1T NameIndex(6+)`, RFC 9204 Section 4.3.2).
    #
    # - When `static` is `true`, `name_index` is a 0-based `StaticTable` index.
    # - When `static` is `false`, `name_index` is a permanent absolute index in
    #   `dynamic_table`, which is encoded on the wire as the encoder-stream
    #   relative index `insertion_count - abs_index - 1`.
    #
    # Raises `EncoderStreamError` if `name_index` is invalid/evicted or if the
    # resulting entry exceeds the dynamic table capacity.
    #
    # ```
    # encoder = QPACK::Encoder.new(max_table_size: 4096)
    # # Static index 1 is {":path", "/"}
    # instruction = encoder.insert_with_name_reference(1, "/api/v1", static: true)
    # encoder.dynamic_table.insertion_count # => 1_u64
    # ```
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

    # Duplicates an existing dynamic table entry at permanent absolute `index`
    # and returns the encoded Duplicate instruction (`000 Index(5+)`,
    # RFC 9204 Section 4.3.4).
    #
    # Raises `EncoderStreamError` if `index` is invalid/evicted or if the
    # duplicated entry cannot fit in the dynamic table.
    #
    # ```
    # encoder = QPACK::Encoder.new(max_table_size: 4096)
    # encoder.insert_with_literal_name("x-custom", "value")
    # dup_instruction = encoder.duplicate(0_u64)
    # encoder.dynamic_table.insertion_count # => 2_u64
    # ```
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

    # Inserts a header with a literal `name` and `value` into the dynamic table
    # and returns the encoded Insert With Literal Name instruction
    # (`01 H NameLen(5+)`, RFC 9204 Section 4.3.3).
    #
    # Raises `EncoderStreamError` if the entry exceeds the dynamic table capacity.
    #
    # ```
    # encoder = QPACK::Encoder.new(max_table_size: 4096)
    # instruction = encoder.insert_with_literal_name("x-region", "us-east")
    # encoder.dynamic_table.insertion_count # => 1_u64
    # ```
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

    # :nodoc:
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

    # :nodoc:
    protected def encode_required_insert_count(required_insert_count : UInt64) : UInt64
      return 0_u64 if required_insert_count == 0

      max_entries = (@dynamic_table.max_size // 32).to_u64
      return 0_u64 if max_entries == 0

      ((required_insert_count % (2_u64 * max_entries)) + 1_u64)
    end

    # :nodoc:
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

    # :nodoc:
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

    # :nodoc:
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

    # :nodoc:
    protected def should_use_huffman?(str : String) : Bool
      @use_huffman && !str.empty?
    end

    # :nodoc:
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
