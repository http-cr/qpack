require "http/headers"

module QPACK
  # Ordered collection of HTTP/3 header `{name, value}` pairs.
  #
  # Unlike Crystal 1.22+'s `HTTP::Headers` (which validates RFC 9110 tokens and rejects
  # HTTP/2 & HTTP/3 pseudo-headers like `:method` and `:status`), `QPACK::Headers`
  # preserves exact wire ordering, allows pseudo-headers, and retains duplicate header
  # names (such as multiple `set-cookie` fields).
  #
  # Includes `Enumerable(Tuple(String, String))` so standard iteration and
  # collection methods work directly on header pairs.
  #
  # ```
  # headers = QPACK::Headers.new
  # headers.add(":method", "GET")
  # headers.add(":path", "/items")
  # headers.add("set-cookie", "a=1")
  # headers.add("set-cookie", "b=2")
  #
  # headers[":method"]            # => "GET"
  # headers.get_all("set-cookie") # => ["a=1", "b=2"]
  # headers.size                  # => 4
  # ```
  struct Headers
    include Enumerable(Tuple(String, String))

    # Underlying ordered array of `{name, value}` header tuples.
    #
    # ```
    # headers = QPACK::Headers.new([{":status", "200"}])
    # headers.pairs # => [{":status", "200"}]
    # ```
    getter pairs : Array(Tuple(String, String))

    # Creates an empty `Headers` collection with the given `initial_capacity`.
    #
    # ```
    # headers = QPACK::Headers.new(16)
    # headers.empty? # => true
    # ```
    def initialize(initial_capacity : Int32 = 8)
      @pairs = Array(Tuple(String, String)).new(initial_capacity)
    end

    # Creates a `Headers` collection backed by an existing array of `{name, value}` tuples.
    #
    # ```
    # headers = QPACK::Headers.new([{":method", "GET"}, {":path", "/"}])
    # headers.size # => 2
    # ```
    def initialize(@pairs : Array(Tuple(String, String)))
    end

    # Appends a `{name, value}` header pair and returns `self` for chaining.
    #
    # Duplicate header names are preserved in insertion order.
    #
    # ```
    # headers = QPACK::Headers.new
    # headers.add(":method", "POST").add("content-type", "application/json")
    # headers.size # => 2
    # ```
    def add(name : String, value : String) : self
      @pairs << {name, value}
      self
    end

    # Appends a `{name, value}` header pair and returns `value`.
    #
    # Note that unlike `Hash#[]=`, this appends a new entry rather than
    # replacing existing entries with the same `name`.
    #
    # ```
    # headers = QPACK::Headers.new
    # headers["x-tag"] = "one"
    # headers["x-tag"] = "two"
    # headers.get_all("x-tag") # => ["one", "two"]
    # ```
    def []=(name : String, value : String) : String
      @pairs << {name, value}
      value
    end

    # Returns the first value associated with `name`.
    #
    # Raises `KeyError` if no header with `name` is present.
    #
    # ```
    # headers = QPACK::Headers.new([{":status", "200"}])
    # headers[":status"] # => "200"
    # ```
    def [](name : String) : String
      self[name]? || raise KeyError.new("Missing header: #{name.inspect}")
    end

    # Returns the first value associated with `name`, or `nil` if not present.
    #
    # ```
    # headers = QPACK::Headers.new([{":status", "200"}])
    # headers[":status"]? # => "200"
    # headers["server"]?  # => nil
    # ```
    def []?(name : String) : String?
      @pairs.each do |k, v|
        return v if k == name
      end
      nil
    end

    # Returns an array of all values associated with `name` in wire order.
    #
    # Returns an empty array if `name` is not present.
    #
    # ```
    # headers = QPACK::Headers.new([{"set-cookie", "a=1"}, {"set-cookie", "b=2"}])
    # headers.get_all("set-cookie") # => ["a=1", "b=2"]
    # headers.get_all("missing")    # => []
    # ```
    def get_all(name : String) : Array(String)
      values = Array(String).new
      @pairs.each do |k, v|
        values << v if k == name
      end
      values
    end

    # Returns an array of all values associated with `name`.
    #
    # Raises `KeyError` if no header with `name` is present.
    #
    # ```
    # headers = QPACK::Headers.new([{"accept", "text/html"}, {"accept", "*/*"}])
    # headers.get("accept") # => ["text/html", "*/*"]
    # ```
    def get(name : String) : Array(String)
      values = get_all(name)
      raise KeyError.new("Missing header: #{name.inspect}") if values.empty?
      values
    end

    # Returns an array of all values associated with `name`, or `nil` if absent.
    #
    # ```
    # headers = QPACK::Headers.new([{"accept", "*/*"}])
    # headers.get?("accept")  # => ["*/*"]
    # headers.get?("missing") # => nil
    # ```
    def get?(name : String) : Array(String)?
      values = get_all(name)
      values.empty? ? nil : values
    end

    # Returns `true` if at least one header with `name` exists.
    #
    # ```
    # headers = QPACK::Headers.new([{":method", "GET"}])
    # headers.has_key?(":method") # => true
    # headers.has_key?("host")    # => false
    # ```
    def has_key?(name : String) : Bool
      !self[name]?.nil?
    end

    # Yields each `{name, value}` header pair in wire order.
    #
    # ```
    # headers = QPACK::Headers.new([{":method", "GET"}, {":path", "/"}])
    # headers.each do |name, value|
    #   puts "#{name}: #{value}"
    # end
    # ```
    def each(& : Tuple(String, String) ->) : Nil
      @pairs.each { |pair| yield pair }
    end

    # Returns the total number of header pairs (including duplicates).
    #
    # ```
    # headers = QPACK::Headers.new([{":status", "200"}, {"content-length", "0"}])
    # headers.size # => 2
    # ```
    def size : Int32
      @pairs.size
    end

    # Returns `true` if the collection contains no header pairs.
    #
    # ```
    # QPACK::Headers.new.empty? # => true
    # ```
    def empty? : Bool
      @pairs.empty?
    end

    # Returns a shallow copy of the underlying `{name, value}` pairs array.
    #
    # ```
    # headers = QPACK::Headers.new([{":path", "/"}])
    # headers.to_a # => [{":path", "/"}]
    # ```
    def to_a : Array(Tuple(String, String))
      @pairs.dup
    end

    # Converts all non-pseudo headers into a standard library `HTTP::Headers`.
    #
    # Pseudo-headers (names starting with `':'`, such as `:method` or `:status`)
    # are skipped because `HTTP::Headers` rejects them. Duplicate regular header
    # names are added via `HTTP::Headers#add`.
    #
    # ```
    # headers = QPACK::Headers.new([{":status", "200"}, {"content-type", "text/plain"}])
    # http_headers = headers.to_http_headers
    # http_headers["content-type"]     # => "text/plain"
    # http_headers.has_key?(":status") # => false
    # ```
    def to_http_headers : HTTP::Headers
      http_headers = HTTP::Headers.new
      @pairs.each do |name, value|
        next if name.starts_with?(':')
        http_headers.add(name, value)
      end
      http_headers
    end

    # Returns `true` if `other` contains the exact same `{name, value}` pairs in the same order.
    #
    # ```
    # a = QPACK::Headers.new([{":path", "/"}])
    # b = QPACK::Headers.new([{":path", "/"}])
    # a == b # => true
    # ```
    def ==(other : Headers) : Bool
      @pairs == other.pairs
    end

    # Returns `true` if the underlying pairs equal the given array of `{name, value}` tuples.
    #
    # ```
    # headers = QPACK::Headers.new([{":path", "/"}])
    # headers == [{":path", "/"}] # => true
    # ```
    def ==(other : Array(Tuple(String, String))) : Bool
      @pairs == other
    end
  end

  # Alias for `QPACK::Headers`, representing a decoded or encodable list of
  # ordered HTTP/3 header pairs.
  #
  # ```
  # list : QPACK::HeaderList = QPACK::Headers.new([{":method", "GET"}])
  # list[":method"] # => "GET"
  # ```
  alias HeaderList = Headers
end
