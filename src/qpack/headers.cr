require "http/headers"
require "./field"

module QPACK
  # Ordered list of field lines, as they appear in a field section.
  #
  # Unlike `HTTP::Headers` this preserves order and duplicates, accepts
  # pseudo-headers such as `:method`, and records which fields must never be
  # indexed. Names are compared exactly; HTTP/3 field names are lowercase.
  #
  # Enumerating yields `{name, value}` tuples. Use `#each_field` to see the
  # never-indexed flag as well.
  #
  # ```
  # headers = QPACK::Headers.new
  # headers.add(":method", "GET").add("accept", "text/html").add("accept", "*/*")
  # headers.add("x-api-key", "secret", never_index: true)
  #
  # headers[":method"]        # => "GET"
  # headers.get_all("accept") # => ["text/html", "*/*"]
  # headers.size              # => 4
  # ```
  class Headers
    include Enumerable({String, String})

    @fields = [] of Field

    # Creates an empty list.
    def initialize
    end

    # Creates a copy of *headers*, never-indexed flags included.
    def initialize(headers : Headers)
      headers.each_field { |field| self << field }
    end

    # Creates a list from `{name, value}` pairs.
    #
    # ```
    # QPACK::Headers.new({":status" => "204"}).to_a # => [{":status", "204"}]
    # ```
    def initialize(pairs : Enumerable({String, String}))
      pairs.each { |name, value| add(name, value) }
    end

    # Creates a list from standard library headers, one field per value.
    #
    # ```
    # QPACK::Headers.new(HTTP::Headers{"accept" => ["a", "b"]}).to_a # => [{"accept", "a"}, {"accept", "b"}]
    # ```
    def initialize(headers : HTTP::Headers)
      headers.each do |name, values|
        values.each { |value| add(name, value) }
      end
    end

    # Appends a field and returns `self`.
    #
    # With *never_index*, the encoder sends the field as a literal carrying the
    # `N` bit, so that no hop stores it in a compression context.
    def add(name : String, value : String, *, never_index : Bool = false) : self
      self << Field.new(name, value, never_index)
    end

    # Appends *field* and returns `self`.
    def <<(field : Field) : self
      @fields << field
      self
    end

    # Returns the first value of *name*. Raises `KeyError` if there is none.
    def [](name : String) : String
      self[name]? || raise KeyError.new("Missing header: #{name.inspect}")
    end

    # Returns the first value of *name*, or `nil`.
    def []?(name : String) : String?
      @fields.find { |field| field.name == name }.try(&.value)
    end

    # Returns every value of *name*, in order.
    def get_all(name : String) : Array(String)
      @fields.compact_map { |field| field.value if field.name == name }
    end

    # Returns whether a field called *name* exists.
    def has_key?(name : String) : Bool
      @fields.any? { |field| field.name == name }
    end

    # Yields the name and value of each field, in order.
    def each(& : {String, String} ->) : Nil
      @fields.each { |field| yield field.to_tuple }
    end

    # Yields each `Field`, in order.
    #
    # ```
    # headers = QPACK::Headers.new.add("x-token", "abc", never_index: true)
    # headers.each_field { |field| field.never_index? } # => nil
    # ```
    def each_field(& : Field ->) : Nil
      @fields.each { |field| yield field }
    end

    # Number of fields, including duplicates.
    def size : Int32
      @fields.size
    end

    # Returns whether there are no fields.
    def empty? : Bool
      @fields.empty?
    end

    # Size of the field section as defined by RFC 9114 Section 4.2.2, for
    # comparison with the peer's `SETTINGS_MAX_FIELD_SECTION_SIZE`.
    #
    # ```
    # QPACK::Headers.new([{":status", "200"}]).field_section_size # => 42
    # ```
    def field_section_size : UInt64
      @fields.sum(0_u64, &.size)
    end

    # Copies every field except pseudo-headers into an `HTTP::Headers`.
    #
    # Raises `ArgumentError` if `HTTP::Headers` rejects a name or value.
    #
    # ```
    # headers = QPACK::Headers.new([{":status", "200"}, {"server", "crystal"}])
    # headers.to_http_headers # => HTTP::Headers{"server" => "crystal"}
    # ```
    def to_http_headers : HTTP::Headers
      result = HTTP::Headers.new
      each { |name, value| result.add(name, value) unless name.starts_with?(':') }
      result
    end

    # Two lists are equal if they hold equal fields, never-indexed flags
    # included, in the same order.
    def_equals_and_hash @fields

    # Lists the fields, hiding the value of never-indexed ones.
    def inspect(io : IO) : Nil
      io << "QPACK::Headers{"
      @fields.join(io, ", ") do |field|
        field.name.inspect(io)
        io << ": "
        field.never_index? ? io << "[never indexed]" : field.value.inspect(io)
      end
      io << '}'
    end

    # Same as `#inspect`.
    def to_s(io : IO) : Nil
      inspect(io)
    end
  end
end
