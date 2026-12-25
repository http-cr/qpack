require "./connection_error"

module QPACK
  # `QPACK_DECOMPRESSION_FAILED`: a field section could not be interpreted, or it
  # would have blocked more streams than we allowed.
  #
  # ```
  # decoder = QPACK::Decoder.new
  # begin
  #   decoder.decode(0, Bytes.empty)
  # rescue error : QPACK::DecompressionError
  #   error.code # => 0x0200
  # end
  # ```
  class DecompressionError < ConnectionError
    # Always `0x0200`.
    def code : UInt64
      0x0200_u64
    end
  end
end
