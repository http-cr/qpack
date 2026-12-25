require "./error"

module QPACK
  # An error after which the HTTP/3 connection cannot continue.
  #
  # Close the connection with `#code` as the application error code.
  abstract class ConnectionError < Error
    # The HTTP/3 application error code (RFC 9204 Section 6).
    abstract def code : UInt64
  end
end
