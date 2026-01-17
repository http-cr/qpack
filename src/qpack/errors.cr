# QPACK error types as defined in RFC 9204 Section 5
module QPACK
  # Base class for all QPACK errors
  class Error < Exception
  end

  # QPACK_DECOMPRESSION_FAILED (0x0200)
  # Used when decoder fails to interpret an encoded field section
  class DecompressionError < Error
  end

  # QPACK_ENCODER_STREAM_ERROR (0x0201)
  # Used when encoder stream has malformed or invalid instructions
  class EncoderStreamError < Error
  end

  # QPACK_DECODER_STREAM_ERROR (0x0202)
  # Used when decoder stream has malformed or invalid instructions
  class DecoderStreamError < Error
  end

  # Settings-related errors
  class SettingsError < Error
  end

  # Limit exceeded errors
  class LimitError < Error
  end
end
