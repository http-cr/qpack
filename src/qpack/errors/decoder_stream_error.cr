require "./connection_error"

module QPACK
  # `QPACK_DECODER_STREAM_ERROR`: the peer sent an invalid instruction on its
  # decoder stream, or changed a setting it was not allowed to change.
  #
  # Raised by `Encoder#process_decoder_instructions` and
  # `Encoder#apply_settings`.
  class DecoderStreamError < ConnectionError
    # Always `0x0202`.
    def code : UInt64
      0x0202_u64
    end
  end
end
