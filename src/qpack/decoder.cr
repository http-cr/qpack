require "./decoder/blocked_section"
require "./decoder/section_decoder"
require "./errors/decompression_error"
require "./errors/encoder_stream_error"
require "./errors/stream_cancelled_error"
require "./headers"
require "./instruction_output"
require "./tables/dynamic_table"
require "./tables/static_table"
require "./wire/instruction_buffer"
require "./wire/writer"

module QPACK
  # Decompresses the field sections one endpoint receives (RFC 9204 Section 2.2).
  #
  # ```
  # # The values we announce in our SETTINGS frame.
  # decoder = QPACK::Decoder.new(max_table_capacity: 4096, max_blocked_streams: 100, max_field_section_size: 16_384)
  #
  # section = Bytes[0x00, 0x00, 0xd1] # payload of a HEADERS frame
  # headers =
  #   case result = decoder.decode(0, section)
  #   in QPACK::Headers        then result
  #   in QPACK::BlockedSection then result.wait
  #   end
  # headers[":method"] # => "GET"
  #
  # decoder_stream = IO::Memory.new
  # decoder.write_instructions(decoder_stream)
  # ```
  #
  # ### Decoder stream
  #
  # The decoder generates all acknowledgments and cancellations itself. Call
  # `#write_instructions` after each call to `#decode`,
  # `#process_encoder_instructions` or `#cancel_stream`, including when a field
  # section turned out to be too large. Section Acknowledgments accumulate until
  # then, a few bytes per section, so an application that cannot write them
  # should stop reading requests.
  #
  # ### Thread safety
  #
  # All methods may be called concurrently from any fiber or thread, provided
  # that the bytes of the encoder stream, and the field sections of each stream,
  # are passed in the order they were received.
  class Decoder
    include InstructionOutput

    # Largest accepted maximum table capacity.
    MAX_TABLE_CAPACITY = 1_u64 << 30

    # Default limit for the size of a decoded field section.
    DEFAULT_MAX_FIELD_SECTION_SIZE = 65_536_u64

    # Largest table capacity the peer may choose.
    getter max_table_capacity : UInt64

    # Number of streams the peer may block at once.
    getter max_blocked_streams : UInt64

    # Largest accepted `Headers#field_section_size`.
    getter max_field_section_size : UInt64

    # Creates a decoder.
    #
    # *max_table_capacity*, *max_blocked_streams* and *max_field_section_size*
    # are what our SETTINGS frame announces as
    # `SETTINGS_QPACK_MAX_TABLE_CAPACITY`, `SETTINGS_QPACK_BLOCKED_STREAMS` and
    # `SETTINGS_MAX_FIELD_SECTION_SIZE`. By default the dynamic table is
    # disabled, as it is in HTTP/3.
    #
    # Raises `ArgumentError` if *max_table_capacity* exceeds
    # `MAX_TABLE_CAPACITY`.
    def initialize(@max_table_capacity : UInt64 = 0_u64, @max_blocked_streams : UInt64 = 0_u64, *,
                   @max_field_section_size : UInt64 = DEFAULT_MAX_FIELD_SECTION_SIZE)
      raise ArgumentError.new("Maximum table capacity exceeds #{MAX_TABLE_CAPACITY}") if @max_table_capacity > MAX_TABLE_CAPACITY

      @table = DynamicTable.new
      @encoder_stream = Wire::InstructionBuffer(EncoderStreamError).new
      # Undecoded sections of each blocked stream, oldest first.
      @blocked = {} of UInt64 => Deque(BlockedSection)
      # Insertions the peer knows we received, or will once it has read the
      # instructions generated so far.
      @reported_insert_count = 0_u64
    end

    # Decodes a field section received on stream *stream_id*.
    #
    # Returns the headers, or a `BlockedSection` if the section refers to table
    # entries that have not arrived yet. *section* is not referenced after this
    # method returns. A blocked section is copied, so the caller should limit the
    # size of what it passes, and should not read on in a blocked stream.
    #
    # Raises `DecompressionError` if the section is invalid or one stream too
    # many is blocked; the connection must then be closed, all blocked sections
    # fail with that error, and every later call raises again. Raises
    # `FieldSectionTooLargeError` if the headers exceed
    # `#max_field_section_size`; the connection remains usable. Raises
    # `StreamCancelledError` if the section refers to entries that have not
    # arrived before `#close`.
    def decode(stream_id : UInt64, section : Bytes) : Headers | BlockedSection
      @lock.synchronize do
        @failure.try { |error| raise error }
        begin
          reader = Wire::Reader(DecompressionError).new(section)
          required_insert_count, base = read_prefix(reader)
          lines = section[reader.position..]

          # Sections of one stream are decoded, and acknowledged, in order.
          blocked = @blocked[stream_id]?
          if blocked.nil? && required_insert_count <= @table.insert_count
            return decode_lines(stream_id, lines, required_insert_count, base)
          end

          raise closed_error if @closed
          unless blocked
            raise DecompressionError.new("More than #{@max_blocked_streams} blocked streams") if @blocked.size >= @max_blocked_streams
            blocked = @blocked[stream_id] = Deque(BlockedSection).new
          end
          result = BlockedSection.new(stream_id, required_insert_count, base, lines.dup)
          blocked << result
          result
        rescue error : DecompressionError
          fail(error)
          raise error
        end
      end
    end

    # Processes the next bytes of the peer's encoder stream, which may be split
    # anywhere.
    #
    # Returns the field sections that ceased to be blocked, for applications
    # that do not use `BlockedSection#wait`. All of them are ready, but some may
    # have failed. If an unblocked section fails with `DecompressionError`,
    # decoding stops immediately, every remaining blocked section fails with
    # that error and is included in the returned array, and the connection must
    # be closed.
    #
    # Raises `EncoderStreamError` if the bytes are invalid. The connection must
    # then be closed; all blocked sections fail with that error, and so does
    # every further call. Raises `StreamCancelledError` after `#close`.
    def process_encoder_instructions(data : Bytes) : Array(BlockedSection)
      @lock.synchronize do
        @failure.try { |error| raise error }
        raise closed_error if @closed
        insert_count = @table.insert_count
        begin
          @encoder_stream.feed(data) { |reader| process_instruction(reader) }
        rescue error : EncoderStreamError
          fail(error)
          raise error
        end
        @table.insert_count > insert_count ? decode_unblocked : [] of BlockedSection
      end
    end

    # Must be called when a stream is reset by the peer, or no longer read,
    # before all its field sections were decoded.
    #
    # Blocked sections of the stream fail with `StreamCancelledError`. Do not
    # decode any further section of this stream.
    def cancel_stream(stream_id : UInt64) : Nil
      @lock.synchronize do
        return if @failure || @closed
        # Without a table the peer has nothing to release (RFC 9204 Section
        # 2.2.2.2).
        Wire.write_integer(@instructions, stream_id, 6, 0x40) if @max_table_capacity > 0
        fail_sections(@blocked.delete(stream_id), StreamCancelledError.new("Stream #{stream_id} was cancelled"))
      end
    end

    # Must be called when the connection ends, after all instructions that arrived
    # were processed. Wakes up every fiber waiting for a blocked section with a
    # `StreamCancelledError`. Field sections that depend on nothing else can still
    # be decoded.
    def close : Nil
      @lock.synchronize do
        next if @closed
        @closed = true
        fail_blocked(closed_error)
      end
    end

    # Number of entries inserted into the dynamic table so far.
    def insert_count : UInt64
      @lock.synchronize { @table.insert_count }
    end

    # Number of streams that are blocked.
    def blocked_stream_count : Int32
      @lock.synchronize { @blocked.size }
    end

    @failure : Error?
    @closed = false

    private def closed_error : StreamCancelledError
      StreamCancelledError.new("Decoder is closed")
    end

    private def fail(error : Error) : Nil
      @failure = error
      fail_blocked(error)
    end

    private def fail_blocked(error : Error) : Nil
      @blocked.each_value { |sections| fail_sections(sections, error) }
      @blocked.clear
    end

    private def fail_sections(sections : Enumerable(BlockedSection)?, error : Error) : Nil
      sections.try &.each(&.complete(error))
    end

    # Section Acknowledgments also confirm insertions. Only what they leave is
    # reported with an Insert Count Increment, and only when somebody is about
    # to send it, which avoids superfluous ones.
    private def prepare_instructions : Nil
      return unless @table.insert_count > @reported_insert_count
      Wire.write_integer(@instructions, @table.insert_count - @reported_insert_count, 6, 0x00)
      @reported_insert_count = @table.insert_count
    end

    private def decode_unblocked : Array(BlockedSection)
      ready = [] of BlockedSection
      @blocked.reject! do |_, sections|
        while !@failure && (section = sections.first?) && section.required_insert_count <= @table.insert_count
          outcome = decode_blocked(section)
          section.complete(outcome)
          ready << sections.shift
          if outcome.is_a?(DecompressionError)
            # A DecompressionError is a fatal connection error (RFC 9204 §2.2.2).
            @failure = outcome
          end
        end
        sections.empty?
      end
      if error = @failure
        @blocked.each_value do |sections|
          sections.each do |section|
            section.complete(error)
            ready << section
          end
        end
        @blocked.clear
      end
      ready
    end

    private def decode_blocked(section : BlockedSection) : Headers | Error
      decode_lines(section.stream_id, section.lines, section.required_insert_count, section.base)
    rescue error : Error
      error
    end

    private def decode_lines(stream_id : UInt64, lines : Bytes, required_insert_count : UInt64, base : UInt64) : Headers
      headers = SectionDecoder.new(lines, @table, required_insert_count, base, @max_field_section_size).decode
      acknowledge(stream_id, required_insert_count)
      headers
    rescue error : FieldSectionTooLargeError
      # We are done with the section, so the peer may reuse its entries.
      acknowledge(stream_id, required_insert_count)
      raise error
    end

    private def acknowledge(stream_id : UInt64, required_insert_count : UInt64) : Nil
      return if required_insert_count == 0 || @closed
      Wire.write_integer(@instructions, stream_id, 7, 0x80)
      @reported_insert_count = Math.max(@reported_insert_count, required_insert_count)
    end

    # RFC 9204 Section 4.5.1.
    private def read_prefix(reader : Wire::Reader(DecompressionError)) : {UInt64, UInt64}
      required_insert_count = reconstruct_insert_count(reader.integer(8))
      raise DecompressionError.new("Field section without Delta Base") if reader.finished?
      negative = reader.peek.bit(7) == 1
      delta = reader.integer(7)
      return {required_insert_count, required_insert_count + delta} unless negative

      raise DecompressionError.new("Base is negative") if delta >= required_insert_count
      {required_insert_count, required_insert_count - delta - 1}
    end

    # RFC 9204 Section 4.5.1.1.
    private def reconstruct_insert_count(encoded : UInt64) : UInt64
      return 0_u64 if encoded == 0

      max_entries = @max_table_capacity // 32
      full_range = max_entries * 2
      raise DecompressionError.new("Encoded Insert Count #{encoded} exceeds #{full_range}") if encoded > full_range

      max_value = @table.insert_count + max_entries
      value = max_value // full_range * full_range + encoded - 1
      if value > max_value
        raise DecompressionError.new("Encoded Insert Count #{encoded} is invalid") if value <= full_range
        value -= full_range
      end
      raise DecompressionError.new("Required Insert Count of zero is not encoded as zero") if value == 0
      value
    end

    # RFC 9204 Section 4.3.
    private def process_instruction(reader : Wire::Reader(EncoderStreamError)) : Bool
      first = reader.peek
      if first.bit(7) == 1
        insert_with_name_reference(reader, static: first.bit(6) == 1)
      elsif first.bit(6) == 1
        insert_with_literal_name(reader)
      elsif first.bit(5) == 1
        set_capacity(reader)
      else
        duplicate(reader)
      end
    end

    private def insert_with_name_reference(reader, *, static : Bool) : Bool
      return false unless index = reader.integer?(6)
      entry = static ? StaticTable[index]? : relative_entry(index)
      raise EncoderStreamError.new("Insertion refers to missing entry #{index}") unless entry
      return false unless value = reader.string?(7, max_string_size)
      insert(entry[0], reader.decode(value))
    end

    private def insert_with_literal_name(reader) : Bool
      return false unless name = reader.string?(5, max_string_size)
      return false unless value = reader.string?(7, max_string_size)
      insert(reader.decode(name), reader.decode(value))
    end

    private def set_capacity(reader) : Bool
      return false unless capacity = reader.integer?(5)
      if capacity > @max_table_capacity
        raise EncoderStreamError.new("Table capacity #{capacity} exceeds the maximum of #{@max_table_capacity}")
      end
      @table.capacity = capacity
      true
    end

    private def duplicate(reader) : Bool
      return false unless index = reader.integer?(5)
      entry = relative_entry(index) || raise EncoderStreamError.new("Duplicate refers to missing entry #{index}")
      insert(*entry)
    end

    private def insert(name : String, value : String) : Bool
      raise EncoderStreamError.new("Entry exceeds the table capacity of #{@table.capacity}") unless @table.fits?(name, value)
      @table.insert(name, value)
      true
    end

    private def relative_entry(index : UInt64) : {String, String}?
      @table[@table.insert_count - index - 1]? if index < @table.insert_count
    end

    # A longer string cannot be part of an entry that fits.
    private def max_string_size : UInt64
      @table.capacity > Field::OVERHEAD ? @table.capacity - Field::OVERHEAD : 0_u64
    end
  end
end
