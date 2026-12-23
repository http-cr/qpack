require "./qpack/errors"
require "./qpack/headers"
require "./qpack/static_table"
require "./qpack/dynamic_table"
require "./qpack/encoder"
require "./qpack/decoder"

# QPACK: Header Compression for HTTP/3
#
# QPACK is a header compression format for HTTP/3, designed to work
# with the out-of-order delivery of QUIC streams. It is based on HPACK
# but includes modifications to allow encoding and decoding of headers
# on out-of-order streams.
#
# RFC 9204: https://www.rfc-editor.org/rfc/rfc9204.html
module QPACK
  VERSION = "0.1.0"

  # RFC 9204 Section 7.4: Implementation limits
  # Maximum integer value that can be decoded (62 bits)
  MAX_INTEGER_VALUE = (1_u64 << 62) - 1

  # Maximum string length (conservative limit for security)
  MAX_STRING_LENGTH = 1_048_576 # 1 MB

  # Default maximum dynamic table capacity
  DEFAULT_MAX_TABLE_CAPACITY = 4096

  # Default maximum blocked streams
  DEFAULT_MAX_BLOCKED_STREAMS = 100
end
