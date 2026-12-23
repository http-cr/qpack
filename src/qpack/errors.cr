# QPACK error types as defined in RFC 9204 Section 5 and Section 6.
module QPACK
  # Base exception class for all QPACK errors.
  #
  # Rescue `QPACK::Error` to handle any protocol, stream, settings, or limit
  # error raised by `Encoder`, `Decoder`, or `DynamicTable`.
  #
  # ```
  # begin
  #   decoder.process_encoder_instructions(bytes)
  # rescue ex : QPACK::Error
  #   puts "QPACK failure: #{ex.message}"
  # end
  # ```
  class Error < Exception
  end

  # Raised when the decoder fails to interpret an encoded field section.
  #
  # Corresponds to the HTTP/3 connection error `QPACK_DECOMPRESSION_FAILED`
  # (`0x0200`) defined in RFC 9204 Section 6. Raised by `Decoder#decode` when
  # the field section prefix is malformed or the maximum blocked streams limit
  # is exceeded; field-line decompression errors are returned via
  # `Decoder::DecodeResult#error`.
  #
  # ```
  # begin
  #   decoder.decode(Bytes.empty)
  # rescue ex : QPACK::DecompressionError
  #   puts "Decompression failed: #{ex.message}"
  # end
  # ```
  class DecompressionError < Error
  end

  # Raised when the encoder stream contains malformed or invalid instructions.
  #
  # Corresponds to the HTTP/3 connection error `QPACK_ENCODER_STREAM_ERROR`
  # (`0x0201`) defined in RFC 9204 Section 6. Raised by `DynamicTable` when
  # inserting an entry larger than the table capacity or setting a negative
  # capacity, by `Encoder` when building invalid encoder instructions, and by
  # `Decoder#process_encoder_instructions` when decoding invalid encoder stream
  # bytes (including invalid table references, Huffman errors, or limit errors).
  #
  # ```
  # begin
  #   decoder.process_encoder_instructions(Bytes[0x3F, 0xFF, 0x7F])
  # rescue ex : QPACK::EncoderStreamError
  #   puts "Encoder stream error: #{ex.message}"
  # end
  # ```
  class EncoderStreamError < Error
  end

  # Raised when the decoder stream contains malformed or invalid instructions.
  #
  # Corresponds to the HTTP/3 connection error `QPACK_DECODER_STREAM_ERROR`
  # (`0x0202`) defined in RFC 9204 Section 6. Raised by
  # `Encoder#process_decoder_instructions` when a Section Acknowledgment
  # references a stream with no unacknowledged sections, an Insert Count
  # Increment is zero or exceeds the dynamic table insertion count, or an
  # integer encoding is malformed.
  #
  # ```
  # begin
  #   encoder.process_decoder_instructions(Bytes[0x00]) # zero increment
  # rescue ex : QPACK::DecoderStreamError
  #   puts "Decoder stream error: #{ex.message}"
  # end
  # ```
  class DecoderStreamError < Error
  end

  # Raised when a QPACK HTTP/3 configuration setting is invalid.
  #
  # ```
  # raise QPACK::SettingsError.new("Invalid SETTINGS_QPACK_MAX_TABLE_CAPACITY")
  # ```
  class SettingsError < Error
  end

  # Raised when an implementation safety limit is exceeded.
  #
  # Triggered when a decoded integer exceeds `MAX_INTEGER_VALUE` (RFC 9204
  # Section 7.4) or a decoded string literal exceeds `MAX_STRING_LENGTH`.
  #
  # ```
  # begin
  #   # Decoding a string longer than QPACK::MAX_STRING_LENGTH raises LimitError
  #   raise QPACK::LimitError.new("String literal length exceeds maximum")
  # rescue ex : QPACK::LimitError
  #   puts "Limit exceeded: #{ex.message}"
  # end
  # ```
  class LimitError < Error
  end
end
