require "../errors/decoder_stream_error"
require "../tables/encoder_table"

module QPACK
  # :nodoc:
  #
  # What the encoder knows about the state of the peer's decoder: how many
  # insertions it has received, and which field sections it may still have to
  # decode.
  class SectionTracker
    # Field sections with dynamic references that may be unacknowledged at once.
    # A peer that never acknowledges any gets literals from then on, instead of
    # growing our memory.
    MAX_OUTSTANDING_SECTIONS = 4096

    private record Section, required_insert_count : UInt64, oldest_reference : UInt64

    # Insertions the peer has confirmed (RFC 9204 Section 2.1.4).
    getter known_received_count = 0_u64

    # Field sections awaiting an acknowledgment.
    getter outstanding_count = 0

    # Limit on streams at risk of blocking, set by the peer.
    property max_blocked_streams = 0_u64

    def initialize(@table : EncoderTable)
      @sections = {} of UInt64 => Deque(Section)
      # Largest Required Insert Count of each stream that may be blocked.
      @at_risk = {} of UInt64 => UInt64
    end

    # Number of streams that could currently be blocked at the peer.
    def blocked_stream_count : Int32
      @at_risk.size
    end

    # Returns whether *stream_id* may refer to unconfirmed insertions.
    def may_block?(stream_id : UInt64) : Bool
      @at_risk.size < @max_blocked_streams || @at_risk.has_key?(stream_id)
    end

    # Returns whether another field section with references can be tracked.
    def room? : Bool
      @outstanding_count < MAX_OUTSTANDING_SECTIONS
    end

    # Records a field section with dynamic references.
    def track(stream_id : UInt64, required_insert_count : UInt64, oldest_reference : UInt64) : Nil
      @table.pin(oldest_reference)
      sections = @sections[stream_id] ||= Deque(Section).new
      sections << Section.new(required_insert_count, oldest_reference)
      @outstanding_count += 1
      return unless required_insert_count > @known_received_count
      @at_risk[stream_id] = Math.max(required_insert_count, @at_risk.fetch(stream_id, 0_u64))
    end

    # Handles a Section Acknowledgment.
    def acknowledge(stream_id : UInt64) : Nil
      sections = @sections[stream_id]?
      raise DecoderStreamError.new("Section Acknowledgment for stream #{stream_id}, which has no outstanding section") unless sections

      section = sections.shift
      @sections.delete(stream_id) if sections.empty?
      release(section)
      confirm(section.required_insert_count)
    end

    # Handles a Stream Cancellation. Streams without outstanding sections are
    # legitimate: the decoder cannot know whether there are any.
    def cancel(stream_id : UInt64) : Nil
      @sections.delete(stream_id).try &.each { |section| release(section) }
      @at_risk.delete(stream_id)
    end

    # Handles an Insert Count Increment.
    def increment(increment : UInt64) : Nil
      raise DecoderStreamError.new("Insert Count Increment of zero") if increment == 0
      if increment > @table.insert_count - @known_received_count
        raise DecoderStreamError.new("Insert Count Increment exceeds the number of insertions sent")
      end
      confirm(@known_received_count + increment)
    end

    private def release(section : Section) : Nil
      @table.unpin(section.oldest_reference)
      @outstanding_count -= 1
    end

    private def confirm(insert_count : UInt64) : Nil
      return unless insert_count > @known_received_count
      @known_received_count = insert_count
      @at_risk.reject! { |_, required_insert_count| required_insert_count <= insert_count }
    end
  end
end
