require "../errors/error"
require "../headers"

module QPACK
  # A field section that arrived before the table entries it refers to.
  #
  # Returned by `Decoder#decode`. It completes, with headers or an error, while
  # `Decoder#process_encoder_instructions` runs in another fiber, or when its
  # stream is cancelled or the decoder closed.
  #
  # ```
  # encoder = QPACK::Encoder.new(max_table_capacity: 4096, max_blocked_streams: 16)
  # decoder = QPACK::Decoder.new(max_table_capacity: 4096, max_blocked_streams: 16)
  # section = encoder.encode(0, QPACK::Headers.new([{"x-custom", "value"}]))
  #
  # result = decoder.decode(0, section)
  # if result.is_a?(QPACK::BlockedSection)
  #   spawn { decoder.process_encoder_instructions(encoder.take_instructions) }
  #   result.wait["x-custom"] # => "value"
  # end
  # ```
  class BlockedSection
    # The stream the section belongs to.
    getter stream_id : UInt64

    # Number of insertions needed to decode the section.
    getter required_insert_count : UInt64

    # :nodoc:
    getter base : UInt64

    # :nodoc:
    getter lines : Bytes

    @result : Headers | Error | Nil

    # :nodoc:
    def initialize(@stream_id, @required_insert_count, @base, @lines)
      @done = Channel(Nil).new
    end

    # Returns whether `#wait` returns, or raises, without blocking.
    def ready? : Bool
      @done.closed?
    end

    # Returns why the section failed, or `nil` if it did not or is not `#ready?`.
    def error : Error?
      @result.as?(Error) if ready?
    end

    # Blocks the current fiber until the section is decoded and returns the
    # headers.
    #
    # Raises whatever `Decoder#decode` would have raised, `StreamCancelledError`
    # if the stream was cancelled or the decoder closed, or `IO::TimeoutError`
    # after *timeout*. A timeout does not cancel anything: wait again, or call
    # `Decoder#cancel_stream`.
    def wait(timeout : Time::Span? = nil) : Headers
      if timeout
        select
        when @done.receive?
        when timeout(timeout)
          raise IO::TimeoutError.new("Field section of stream #{@stream_id} is still blocked")
        end
      else
        @done.receive?
      end

      case result = @result
      in Headers then result
      in Error   then raise result
      in Nil     then raise "BUG: field section completed without a result"
      end
    end

    # :nodoc:
    def complete(@result : Headers | Error) : Nil
      @done.close
    end
  end
end
