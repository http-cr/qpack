require "./connection_error"

module QPACK
  # `QPACK_ENCODER_STREAM_ERROR`: the peer sent an invalid instruction on its
  # encoder stream.
  #
  # Raised by `Decoder#process_encoder_instructions`.
  class EncoderStreamError < ConnectionError
    # Always `0x0201`.
    def code : UInt64
      0x0201_u64
    end
  end
end
