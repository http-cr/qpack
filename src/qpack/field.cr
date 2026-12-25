module QPACK
  # One field line: a name, a value, and whether it must never be indexed.
  struct Field
    # Bytes that RFC 9114 and RFC 9204 add to the length of every field when
    # computing sizes.
    OVERHEAD = 32_u64

    # Field name.
    getter name : String

    # Field value.
    getter value : String

    # Whether the field must be sent as a literal on every hop (the `N` bit of
    # RFC 9204 Section 4.5.4). An intermediary must preserve this flag.
    getter? never_index : Bool

    # Creates a field.
    def initialize(@name : String, @value : String, @never_index : Bool = false)
    end

    # Size of the field as RFC 9114 Section 4.2.2 counts it.
    #
    # ```
    # QPACK::Field.new("host", "a.example").size # => 45
    # ```
    def size : UInt64
      Field.size(@name, @value)
    end

    # :nodoc:
    def self.size(name : String, value : String) : UInt64
      name.bytesize.to_u64 + value.bytesize.to_u64 + OVERHEAD
    end

    # Returns the name and value without the flag.
    def to_tuple : {String, String}
      {@name, @value}
    end
  end
end
