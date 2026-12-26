require "./headers"
require "./instruction_output"
require "./encoder/field_history"
require "./encoder/field_line"
require "./encoder/section_tracker"
require "./errors/decoder_stream_error"
require "./tables/encoder_table"
require "./tables/static_table"
require "./wire/instruction_buffer"

module QPACK
  # Compresses the field sections one endpoint sends (RFC 9204 Section 2.1).
  #
  # The encoder manages its dynamic table by itself: it decides what to insert,
  # never evicts what the peer may still need, never puts more streams at risk
  # of blocking than the peer allows, and falls back to literals whenever the
  # table cannot be used.
  #
  # ```
  # # Values from the peer's SETTINGS frame, unmodified.
  # encoder = QPACK::Encoder.new(max_table_capacity: 65_536, max_blocked_streams: 100, capacity: 4096)
  #
  # section = encoder.encode(0, QPACK::Headers.new([{":status", "200"}, {"x-region", "eu"}]))
  #
  # encoder_stream, request_stream = IO::Memory.new, IO::Memory.new
  # encoder.write_instructions(encoder_stream)
  # request_stream.write(section) # as the payload of a HEADERS frame
  # ```
  #
  # ### Ordering
  #
  # Instructions must reach the peer in the order they were generated, which
  # `#write_instructions` guarantees. Nothing else is ordered: a field section
  # may be sent before or after the instructions it depends on. Sending the
  # instructions first merely avoids that the peer has to wait for them. Field
  # sections of the *same* stream must be sent in the order they were encoded.
  #
  # Every section returned by `#encode` must be sent, or its stream reset; see
  # `#cancel_stream`.
  #
  # Unsent instructions take up a small multiple of the table capacity at most,
  # because an entry has to be acknowledged before it can be replaced.
  #
  # ### Thread safety
  #
  # All methods may be called concurrently from any fiber or thread.
  class Encoder
    include InstructionOutput

    # Default for the memory we spend on the dynamic table.
    DEFAULT_CAPACITY = 4096_u64

    # Largest accepted value for the memory we spend on the dynamic table.
    MAX_CAPACITY = 1_u64 << 30

    # Names whose fields are never indexed by default.
    NEVER_INDEX = Set{"authorization", "proxy-authorization"}

    # Cookies with a shorter value are never indexed: they could be guessed by
    # someone who can observe the size of requests (RFC 9204 Section 7.1).
    MIN_INDEXED_COOKIE_SIZE = 20

    # Creates an encoder.
    #
    # *max_table_capacity* and *max_blocked_streams* are the exact values of
    # `SETTINGS_QPACK_MAX_TABLE_CAPACITY` and `SETTINGS_QPACK_BLOCKED_STREAMS`
    # received from the peer. Do not reduce them: the former is part of the
    # encoding. If SETTINGS have not arrived yet, omit them, which disables the
    # dynamic table, and call `#apply_settings` later.
    #
    # *capacity* limits the size of the dynamic table to what we are willing to
    # store, whatever the peer allows.
    #
    # Fields named in *never_index* (case-insensitive) are treated as if they
    # were marked individually with `Headers#add`.
    #
    # Raises `ArgumentError` if *capacity* exceeds `MAX_CAPACITY`.
    def initialize(max_table_capacity : UInt64 = 0_u64, max_blocked_streams : UInt64 = 0_u64, *,
                   @capacity : UInt64 = DEFAULT_CAPACITY, @huffman : Bool = true,
                   never_index : Enumerable(String) = NEVER_INDEX)
      raise ArgumentError.new("Capacity exceeds #{MAX_CAPACITY}") if @capacity > MAX_CAPACITY

      @never_index = never_index.same?(NEVER_INDEX) ? NEVER_INDEX : never_index.map { |name| lowercase(name) }.to_set
      @max_table_capacity = 0_u64
      @table = EncoderTable.new(0_u64)
      @tracker = SectionTracker.new(@table)
      @capacity_sent = false
      @seen_fields = FieldHistory.new(@capacity)
      @seen_names = FieldHistory.new(@capacity)
      @decoder_stream = Wire::InstructionBuffer(DecoderStreamError).new
      apply_settings(max_table_capacity, max_blocked_streams)
    end

    # Applies the peer's SETTINGS once they arrive.
    #
    # An encoder may have been created without them, or for 0-RTT with
    # remembered ones. Raises `DecoderStreamError` if the peer changed a
    # non-zero table capacity or lowered the number of blocked streams, which is
    # forbidden after 0-RTT. Callers that need a distinct HTTP/3 settings error
    # (RFC 9114 Section 7.2.4.2) for a lowered blocked-stream limit should check
    # that before calling this method.
    #
    # ```
    # encoder = QPACK::Encoder.new
    # encoder.encode(0, QPACK::Headers.new([{":method", "GET"}])) # static table only
    # encoder.apply_settings(max_table_capacity: 4096, max_blocked_streams: 100)
    # ```
    def apply_settings(max_table_capacity : UInt64, max_blocked_streams : UInt64) : Nil
      @lock.synchronize do
        if @max_table_capacity != 0 && max_table_capacity != @max_table_capacity
          raise DecoderStreamError.new("Maximum table capacity changed from #{@max_table_capacity} to #{max_table_capacity}")
        end
        if max_blocked_streams < @tracker.max_blocked_streams
          raise DecoderStreamError.new("Maximum of blocked streams lowered from #{@tracker.max_blocked_streams} to #{max_blocked_streams}")
        end
        @max_table_capacity = max_table_capacity
        @table.capacity = Math.min(max_table_capacity, @capacity)
        @tracker.max_blocked_streams = max_blocked_streams
      end
    end

    # Encodes *headers* as a field section to be sent on stream *stream_id*.
    #
    # Uppercase ASCII letters in names are converted to lowercase, as HTTP/3
    # requires. This may generate instructions; see `#write_instructions`.
    def encode(stream_id : UInt64, headers : Headers) : Bytes
      fields = Array(Field).new(headers.size)
      headers.each_field { |field| fields << normalize(field) }
      @lock.synchronize { encode_fields(stream_id, fields) }
    end

    # :ditto:
    def encode(stream_id : UInt64, headers : HTTP::Headers | Enumerable({String, String})) : Bytes
      encode(stream_id, Headers.new(headers))
    end

    # Processes the next bytes of the peer's decoder stream.
    #
    # They may be split anywhere. Raises `DecoderStreamError` if they are
    # invalid; the connection must then be closed, and any further call raises
    # again.
    def process_decoder_instructions(data : Bytes) : Nil
      @lock.synchronize do
        @failure.try { |error| raise error }
        begin
          @decoder_stream.feed(data) { |reader| process_instruction(reader) }
        rescue error : DecoderStreamError
          @failure = error
          raise error
        end
      end
    end

    @failure : DecoderStreamError?

    # Must be called when a stream is reset by us, stating whether the peer can
    # have received any field section of it.
    #
    # If anything was *sent*, this changes nothing: a section may already be on
    # its way through the peer's decoder, so its table entries stay reserved
    # until the peer acknowledges the section or cancels the stream. If nothing
    # was sent, not even in part, they are released immediately.
    #
    # Do not call this because the *peer* reset a stream. That concerns
    # `Decoder#cancel_stream`.
    def cancel_stream(stream_id : UInt64, *, sent : Bool) : Nil
      @lock.synchronize { @tracker.cancel(stream_id) } unless sent
    end

    # Number of entries inserted into the dynamic table so far.
    def insert_count : UInt64
      @lock.synchronize { @table.insert_count }
    end

    # Number of insertions the peer is known to have received.
    def known_received_count : UInt64
      @lock.synchronize { @tracker.known_received_count }
    end

    # Number of streams that might be blocked at the peer right now.
    def blocked_stream_count : Int32
      @lock.synchronize { @tracker.blocked_stream_count }
    end

    # Number of field sections the peer has yet to acknowledge.
    def outstanding_section_count : Int32
      @lock.synchronize { @tracker.outstanding_count }
    end

    private def normalize(field : Field) : Field
      name = field.name
      name = lowercase(name) if name.to_slice.any? { |byte| 0x41 <= byte <= 0x5a }
      Field.new(name, field.value, field.never_index? || sensitive?(name, field.value))
    end

    # `String#downcase` would replace invalid UTF-8.
    private def lowercase(name : String) : String
      String.build(name.bytesize) do |io|
        name.each_byte { |byte| io.write_byte(0x41 <= byte <= 0x5a ? byte | 0x20 : byte) }
      end
    end

    private def sensitive?(name : String, value : String) : Bool
      return true if @never_index.includes?(name)
      name.in?("cookie", "set-cookie") && value.bytesize < MIN_INDEXED_COOKIE_SIZE
    end

    private def process_instruction(reader : Wire::Reader(DecoderStreamError)) : Bool
      first = reader.peek
      if first.bit(7) == 1
        return false unless stream_id = reader.integer?(7)
        @tracker.acknowledge(stream_id)
      elsif first.bit(6) == 1
        return false unless stream_id = reader.integer?(6)
        @tracker.cancel(stream_id)
      else
        return false unless increment = reader.integer?(6)
        @tracker.increment(increment)
      end
      true
    end

    # References made by the field section being encoded.
    private struct References
      getter required_insert_count = 0_u64
      getter oldest = UInt64::MAX

      # Entries at or above this index must not be referred to.
      getter limit : UInt64

      def initialize(allowed : Bool, @may_block : Bool, @known_received_count : UInt64)
        @limit = !allowed ? 0_u64 : @may_block ? UInt64::MAX : @known_received_count
      end

      # Whether an entry can be used in the section that inserts it.
      def immediate? : Bool
        @limit == UInt64::MAX
      end

      # Entries below this index may be evicted without harming this section.
      def evictable_end : UInt64
        Math.min(@known_received_count, @oldest)
      end

      def add(index : UInt64) : Nil
        @required_insert_count = Math.max(@required_insert_count, index + 1)
        @oldest = Math.min(@oldest, index)
      end
    end

    private def encode_fields(stream_id : UInt64, fields : Array(Field)) : Bytes
      references = References.new(@tracker.room?, @tracker.may_block?(stream_id), @tracker.known_received_count)
      lines = fields.map { |field| choose_line(field, pointerof(references)) }

      required_insert_count = references.required_insert_count
      io = IO::Memory.new
      write_prefix(io, required_insert_count)
      lines.each(&.write(io, required_insert_count, @huffman))

      @tracker.track(stream_id, required_insert_count, references.oldest) if required_insert_count > 0
      io.to_slice
    end

    # The base always equals the Required Insert Count, so every reference is
    # relative to it and Delta Base is zero.
    private def write_prefix(io : IO, required_insert_count : UInt64) : Nil
      encoded = required_insert_count
      # RFC 9204 Section 4.5.1.1. Depends on the peer's setting, not on the
      # capacity in use.
      encoded = encoded % (@max_table_capacity // 32 * 2) + 1 if encoded > 0
      Wire.write_integer(io, encoded, 8, 0x00)
      Wire.write_integer(io, 0_u64, 7, 0x00)
    end

    private def choose_line(field : Field, references : References*) : FieldLine
      unless field.never_index?
        if index = StaticTable.find(field.name, field.value)
          return FieldLine.new(:static_indexed, field, index)
        end
        if index = find_or_insert(field, references)
          references.value.add(index)
          return FieldLine.new(:dynamic_indexed, field, index)
        end
      end

      if index = StaticTable.find_name(field.name)
        return FieldLine.new(:static_name, field, index)
      end
      if index = find_or_insert_name(field, references)
        references.value.add(index)
        return FieldLine.new(:dynamic_name, field, index)
      end
      FieldLine.new(:literal, field)
    end

    # Returns the index of an entry equal to *field* that this section may refer
    # to. Creates one if that looks worthwhile, even if only later sections can
    # benefit. Returns `nil` if the field should be sent as a literal.
    private def find_or_insert(field : Field, references : References*) : UInt64?
      return unless @table.fits?(field.name, field.value)

      if index = @table.find(field.name, field.value)
        # This fails while unacknowledged entries take up the space.
        index = duplicate(index, field, references) || index if @table.draining?(index)
        return @table.older(index, references.value.limit)
      end

      # The first occurrence of a field is not worth evicting others, nor
      # sending it twice.
      seen = @seen_fields.seen?(field.name, field.value)
      return unless seen || (references.value.immediate? && @table.room?(field.size))
      index = insert(field.name, field.value, references)
      index if index && index < references.value.limit
    end

    # Returns the index of an entry called like *field* that this section may
    # refer to. Creates one without a value if the name recurs with changing
    # values.
    private def find_or_insert_name(field : Field, references : References*) : UInt64?
      return unless @table.fits?(field.name, "")

      index = @table.find_name(field.name)
      if index.nil? || @table.draining?(index)
        index = insert(field.name, "", references) || index if @seen_names.seen?(field.name)
      end
      @table.older_name(index, references.value.limit) if index
    end

    # Renews an entry that is about to be evicted.
    private def duplicate(index : UInt64, field : Field, references : References*) : UInt64?
      return unless @table.can_insert?(field.size, references.value.evictable_end)
      Wire.write_integer(@instructions, @table.insert_count - index - 1, 5, 0x00)
      @table.insert(field.name, field.value)
    end

    private def insert(name : String, value : String, references : References*) : UInt64?
      return unless @table.can_insert?(Field.size(name, value), references.value.evictable_end)
      send_capacity unless @capacity_sent

      if index = StaticTable.find_name(name)
        Wire.write_integer(@instructions, index, 6, 0xc0)
      elsif index = @table.find_name(name)
        Wire.write_integer(@instructions, @table.insert_count - index - 1, 6, 0x80)
      else
        Wire.write_string(@instructions, name, 5, 0x40, @huffman)
      end
      Wire.write_string(@instructions, value, 7, 0x00, @huffman)
      @table.insert(name, value)
    end

    # The capacity is zero until the first instruction (RFC 9204 Section 3.2.2).
    private def send_capacity : Nil
      Wire.write_integer(@instructions, @table.capacity, 5, 0x20)
      @capacity_sent = true
    end
  end
end
