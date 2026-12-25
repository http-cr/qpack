require "sync/mutex"

module QPACK
  module Wire
    # :nodoc:
    #
    # Instructions waiting to be written, in the order they were generated.
    #
    # Includers must call `#prepare_instructions` only with their lock held.
    module InstructionOutput
      @lock = Sync::Mutex.new
      @write_lock = Sync::Mutex.new
      @instructions = IO::Memory.new

      # Returns the instructions generated since the last call and forgets them.
      # Empty if there are none.
      #
      # The peer has to receive these bytes in the order in which they were
      # taken. If several fibers may take them, that includes writing them:
      # leave it to one fiber, or use `#write_instructions`, which cannot get
      # this wrong.
      def take_instructions : Bytes
        @lock.synchronize do
          prepare_instructions
          bytes = @instructions.to_slice.dup
          @instructions.clear
          bytes
        end
      end

      # Writes the instructions generated since the last call to *io*.
      #
      # Any number of fibers may call this concurrently: bytes reach *io* in the
      # right order. While a write blocks, other calls to this method wait for
      # it, but all other methods stay available. *io* is not flushed. If it
      # raises, instructions are lost and the connection must be closed.
      def write_instructions(io : IO) : Nil
        @write_lock.synchronize do
          bytes = take_instructions
          io.write(bytes) unless bytes.empty?
        end
      end

      # Hook to append instructions that are generated on demand.
      private def prepare_instructions : Nil
      end
    end
  end
end
