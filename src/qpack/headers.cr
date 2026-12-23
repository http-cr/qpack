require "http/headers"

module QPACK
  # Ordered collection of HTTP/3 header `{name, value}` pairs.
  #
  # Unlike Crystal 1.22+'s `HTTP::Headers` (which validates RFC 9110 tokens and rejects
  # HTTP/2 & HTTP/3 pseudo-headers like `:method` and `:status`), `QPACK::Headers`
  # preserves exact wire ordering, allows pseudo-headers, and retains duplicate header
  # names (such as multiple `set-cookie` fields).
  struct Headers
    include Enumerable(Tuple(String, String))

    getter pairs : Array(Tuple(String, String))

    def initialize(initial_capacity : Int32 = 8)
      @pairs = Array(Tuple(String, String)).new(initial_capacity)
    end

    def initialize(@pairs : Array(Tuple(String, String)))
    end

    def add(name : String, value : String) : self
      @pairs << {name, value}
      self
    end

    def []=(name : String, value : String) : String
      @pairs << {name, value}
      value
    end

    def [](name : String) : String
      self[name]? || raise KeyError.new("Missing header: #{name.inspect}")
    end

    def []?(name : String) : String?
      @pairs.each do |k, v|
        return v if k == name
      end
      nil
    end

    def get_all(name : String) : Array(String)
      values = Array(String).new
      @pairs.each do |k, v|
        values << v if k == name
      end
      values
    end

    def get(name : String) : Array(String)
      values = get_all(name)
      raise KeyError.new("Missing header: #{name.inspect}") if values.empty?
      values
    end

    def get?(name : String) : Array(String)?
      values = get_all(name)
      values.empty? ? nil : values
    end

    def has_key?(name : String) : Bool
      !self[name]?.nil?
    end

    def each(& : Tuple(String, String) ->) : Nil
      @pairs.each { |pair| yield pair }
    end

    def size : Int32
      @pairs.size
    end

    def empty? : Bool
      @pairs.empty?
    end

    def to_a : Array(Tuple(String, String))
      @pairs.dup
    end

    # Convert non-pseudo headers to stdlib `HTTP::Headers`.
    def to_http_headers : HTTP::Headers
      http_headers = HTTP::Headers.new
      @pairs.each do |name, value|
        next if name.starts_with?(':')
        http_headers.add(name, value)
      end
      http_headers
    end

    def ==(other : Headers) : Bool
      @pairs == other.pairs
    end

    def ==(other : Array(Tuple(String, String))) : Bool
      @pairs == other
    end
  end

  alias HeaderList = Headers
end
