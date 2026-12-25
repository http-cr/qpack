require "./error"

module QPACK
  # A blocked field section will never be decoded, because its stream was
  # cancelled with `Decoder#cancel_stream` or the decoder was closed.
  class StreamCancelledError < Error
  end
end
