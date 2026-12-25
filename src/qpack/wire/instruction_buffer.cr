require "./reader"

module QPACK
  module Wire
    # :nodoc:
    #
    # Splits a stream into instructions, keeping an incomplete one until the
    # rest arrives.
    #
    # Memory is bounded because `Reader` rejects over-long integers, and strings
    # whose announced length exceeds the limit given by the caller.
    class InstructionBuffer(E)
      def initialize
        @buffer = IO::Memory.new
      end

      # Number of bytes of the incomplete instruction.
      def size : Int32
        @buffer.size
      end

      # Yields a reader positioned at each instruction. The block returns whether
      # the instruction was complete; it must have no effect if it was not.
      def feed(data : Bytes, & : Reader(E) -> Bool) : Nil
        if buffering = @buffer.size > 0
          @buffer.write(data)
          data = @buffer.to_slice
        end

        reader = Reader(E).new(data)
        consumed = 0
        until reader.finished?
          break unless yield reader
          consumed = reader.position
        end

        # While one instruction trickles in, nothing is copied again.
        return if buffering && consumed == 0
        rest = data[consumed..]
        rest = rest.dup if buffering
        @buffer.clear
        @buffer.write(rest)
      end
    end
  end
end
