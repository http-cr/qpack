require "./qpack/headers"
require "./qpack/encoder"
require "./qpack/decoder"

# QPACK field compression for HTTP/3
# ([RFC 9204](https://www.rfc-editor.org/rfc/rfc9204.html)).
#
# Each HTTP/3 endpoint owns one `Encoder` (for the field sections it sends) and
# one `Decoder` (for those it receives). Besides the field sections, each of
# them produces instructions for a dedicated unidirectional stream:
#
# * `Encoder#take_instructions` goes on our QPACK *encoder* stream; the peer
#   passes it to `Decoder#process_encoder_instructions`.
# * `Decoder#take_instructions` goes on our QPACK *decoder* stream; the peer
#   passes it to `Encoder#process_decoder_instructions`.
#
# ```
# require "qpack"
#
# encoder = QPACK::Encoder.new(max_table_capacity: 4096, max_blocked_streams: 16)
# decoder = QPACK::Decoder.new(max_table_capacity: 4096, max_blocked_streams: 16)
#
# headers = QPACK::Headers.new([{":method", "GET"}, {":path", "/"}, {"x-custom", "value"}])
# section = encoder.encode(0, headers)
#
# # Encoder stream, then the HEADERS frame of stream 0.
# decoder.process_encoder_instructions(encoder.take_instructions)
# decoder.decode(0, section) # => headers
#
# # Decoder stream: the acknowledgment lets the encoder reuse table space.
# encoder.process_decoder_instructions(decoder.take_instructions)
# encoder.known_received_count # => 1
# ```
module QPACK
  # Version of this shard.
  VERSION = "1.0.0"
end
