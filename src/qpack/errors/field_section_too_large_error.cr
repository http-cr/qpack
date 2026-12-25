require "./error"

module QPACK
  # A decoded field section exceeded `Decoder#max_field_section_size`.
  #
  # Only the message is unacceptable; the connection and even the stream remain
  # usable. A server would typically respond with status 431.
  class FieldSectionTooLargeError < Error
  end
end
