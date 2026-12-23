require "./qpack/errors"
require "./qpack/headers"
require "./qpack/static_table"
require "./qpack/dynamic_table"
require "./qpack/encoder"
require "./qpack/decoder"

# QPACK: Header Compression for HTTP/3 ([RFC 9204](https://www.rfc-editor.org/rfc/rfc9204.html)).
#
# QPACK is a header compression format for HTTP/3 designed to operate over
# out-of-order QUIC streams without head-of-line blocking. It builds on HPACK
# (RFC 7541) with a 99-entry static table, a FIFO dynamic table indexed by
# permanent absolute indices, Huffman string coding, and unidirectional
# encoder/decoder control streams for synchronizing dynamic table state.
#
# ### Basic Usage
#
# ```
# require "qpack"
#
# encoder = QPACK::Encoder.new(max_table_size: 4096, max_blocked_streams: 100)
# decoder = QPACK::Decoder.new(max_table_size: 4096, max_blocked_streams: 100)
#
# headers = QPACK::Headers.new
# headers.add(":method", "GET")
# headers.add(":scheme", "https")
# headers.add(":authority", "example.com")
# headers.add(":path", "/index.html")
# headers.add("x-custom", "value")
#
# # Encode the header block for QUIC stream 0
# field_section, enc_instructions, ric, _blocks = encoder.encode(headers, stream_id: 0_u64)
#
# # Deliver encoder stream instructions, then decode the field section
# decoder.process_encoder_instructions(enc_instructions) unless enc_instructions.empty?
# result = decoder.decode(field_section, stream_id: 0_u64)
#
# if result.success? && (decoded = result.headers)
#   decoded[":method"]  # => "GET"
#   decoded["x-custom"] # => "value"
# end
#
# # Acknowledge the decoded section back to the encoder when dynamic entries were used
# if ric > 0
#   ack = decoder.section_acknowledgment(0_u64)
#   encoder.process_decoder_instructions(ack)
# end
# ```
module QPACK
  # Current semantic version of the `qpack` shard.
  VERSION = "1.0.0"

  # Maximum integer value that can be encoded or decoded (62-bit unsigned, `2^62 - 1`).
  #
  # Defined by RFC 9204 Section 7.4 implementation limits. Integers exceeding this
  # value raise `LimitError` or `DecoderStreamError`.
  MAX_INTEGER_VALUE = (1_u64 << 62) - 1

  # Maximum permitted byte length of a single decoded string literal (1 MiB).
  #
  # Enforced during decoding to guard against unbounded memory allocation.
  # Strings exceeding this limit raise `LimitError` (wrapped as an error in
  # `Decoder::DecodeResult` or `EncoderStreamError` on the encoder stream).
  MAX_STRING_LENGTH = 1_048_576 # 1 MB

  # Default maximum dynamic table capacity in bytes (`4096`), matching
  # `SETTINGS_QPACK_MAX_TABLE_CAPACITY`.
  DEFAULT_MAX_TABLE_CAPACITY = 4096

  # Default maximum number of concurrently blocked streams (`100`), matching
  # `SETTINGS_QPACK_BLOCKED_STREAMS`.
  DEFAULT_MAX_BLOCKED_STREAMS = 100
end
