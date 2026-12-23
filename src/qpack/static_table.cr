# QPACK static table as defined in RFC 9204 Appendix A.
#
# The static table consists of 99 predefined `{name, value}` entries
# (0-based indices `0..98`) available to both encoder and decoder.
module QPACK
  # Predefined 99-entry QPACK static table (RFC 9204 Appendix A).
  #
  # Entries are 0-indexed (`0..98`) and immutable. Prefer `StaticTable` helper
  # methods for O(1) exact and name-only lookups.
  #
  # ```
  # QPACK::STATIC_TABLE[17]  # => {":method", "GET"}
  # QPACK::STATIC_TABLE.size # => 99
  # ```
  STATIC_TABLE = [
    # Index 0
    {":authority", ""},
    {":path", "/"},
    {"age", "0"},
    {"content-disposition", ""},
    {"content-length", "0"},
    # Index 5
    {"cookie", ""},
    {"date", ""},
    {"etag", ""},
    {"if-modified-since", ""},
    {"if-none-match", ""},
    # Index 10
    {"last-modified", ""},
    {"link", ""},
    {"location", ""},
    {"referer", ""},
    {"set-cookie", ""},
    # Index 15
    {":method", "CONNECT"},
    {":method", "DELETE"},
    {":method", "GET"},
    {":method", "HEAD"},
    {":method", "OPTIONS"},
    # Index 20
    {":method", "POST"},
    {":method", "PUT"},
    {":scheme", "http"},
    {":scheme", "https"},
    {":status", "103"},
    # Index 25
    {":status", "200"},
    {":status", "304"},
    {":status", "404"},
    {":status", "503"},
    {"accept", "*/*"},
    # Index 30
    {"accept", "application/dns-message"},
    {"accept-encoding", "gzip, deflate, br"},
    {"accept-ranges", "bytes"},
    {"access-control-allow-headers", "cache-control"},
    {"access-control-allow-headers", "content-type"},
    # Index 35
    {"access-control-allow-origin", "*"},
    {"cache-control", "max-age=0"},
    {"cache-control", "max-age=2592000"},
    {"cache-control", "max-age=604800"},
    {"cache-control", "no-cache"},
    # Index 40
    {"cache-control", "no-store"},
    {"cache-control", "public, max-age=31536000"},
    {"content-encoding", "br"},
    {"content-encoding", "gzip"},
    {"content-type", "application/dns-message"},
    # Index 45
    {"content-type", "application/javascript"},
    {"content-type", "application/json"},
    {"content-type", "application/x-www-form-urlencoded"},
    {"content-type", "image/gif"},
    {"content-type", "image/jpeg"},
    # Index 50
    {"content-type", "image/png"},
    {"content-type", "text/css"},
    {"content-type", "text/html; charset=utf-8"},
    {"content-type", "text/plain"},
    {"content-type", "text/plain;charset=utf-8"},
    # Index 55
    {"range", "bytes=0-"},
    {"strict-transport-security", "max-age=31536000"},
    {"strict-transport-security", "max-age=31536000; includesubdomains"},
    {"strict-transport-security", "max-age=31536000; includesubdomains; preload"},
    {"vary", "accept-encoding"},
    # Index 60
    {"vary", "origin"},
    {"x-content-type-options", "nosniff"},
    {"x-xss-protection", "1; mode=block"},
    {":status", "100"},
    {":status", "204"},
    # Index 65
    {":status", "206"},
    {":status", "302"},
    {":status", "400"},
    {":status", "403"},
    {":status", "421"},
    # Index 70
    {":status", "425"},
    {":status", "500"},
    {"accept-language", ""},
    {"access-control-allow-credentials", "FALSE"},
    {"access-control-allow-credentials", "TRUE"},
    # Index 75
    {"access-control-allow-headers", "*"},
    {"access-control-allow-methods", "get"},
    {"access-control-allow-methods", "get, post, options"},
    {"access-control-allow-methods", "options"},
    {"access-control-expose-headers", "content-length"},
    # Index 80
    {"access-control-request-headers", "content-type"},
    {"access-control-request-method", "get"},
    {"access-control-request-method", "post"},
    {"alt-svc", "clear"},
    {"authorization", ""},
    # Index 85
    {"content-security-policy", "script-src 'none'; object-src 'none'; base-uri 'none'"},
    {"early-data", "1"},
    {"expect-ct", ""},
    {"forwarded", ""},
    {"if-range", ""},
    # Index 90
    {"origin", ""},
    {"purpose", "prefetch"},
    {"server", ""},
    {"timing-allow-origin", "*"},
    {"upgrade-insecure-requests", "1"},
    # Index 95
    {"user-agent", ""},
    {"x-forwarded-for", ""},
    {"x-frame-options", "deny"},
    {"x-frame-options", "sameorigin"},
  ]

  # Lookup utilities for the RFC 9204 Appendix A QPACK static table.
  #
  # Provides O(1) index lookup (`[]`, `get`), O(1) exact `{name, value}` match
  # (`find`), O(1) name-only lookup (`find_name`), and full name scan
  # (`find_all_by_name`) over the 99 predefined static entries.
  #
  # ```
  # QPACK::StaticTable[17]                       # => {":method", "GET"}
  # QPACK::StaticTable.find(":status", "200")    # => 25
  # QPACK::StaticTable.find_name("content-type") # => 44
  # QPACK::StaticTable.size                      # => 99
  # ```
  module StaticTable
    private EXACT_INDEX = begin
      map = Hash(Tuple(String, String), Int32).new(initial_capacity: STATIC_TABLE.size)
      STATIC_TABLE.each_with_index do |entry, i|
        map[entry] = i unless map.has_key?(entry)
      end
      map
    end

    private NAME_INDEX = begin
      map = Hash(String, Int32).new(initial_capacity: STATIC_TABLE.size)
      STATIC_TABLE.each_with_index do |entry, i|
        map[entry[0]] = i unless map.has_key?(entry[0])
      end
      map
    end

    # Returns the `{name, value}` tuple at 0-based `index` (`0..98`).
    #
    # Raises `IndexError` if `index` is out of bounds.
    #
    # ```
    # QPACK::StaticTable[17] # => {":method", "GET"}
    # QPACK::StaticTable[25] # => {":status", "200"}
    # ```
    def self.[](index : Int) : {String, String}
      STATIC_TABLE[index]
    end

    # Returns the `{name, value}` tuple at 0-based `index`, or `nil` if `index`
    # is out of range (`< 0` or `>= 99`).
    #
    # ```
    # QPACK::StaticTable.get(1)  # => {":path", "/"}
    # QPACK::StaticTable.get(99) # => nil
    # QPACK::StaticTable.get(-1) # => nil
    # ```
    def self.get(index : Int) : {String, String}?
      return if index < 0 || index >= STATIC_TABLE.size
      STATIC_TABLE.unsafe_fetch(index)
    end

    # Returns the 0-based static table index matching both `name` and `value`
    # in O(1) time, or `nil` if no exact match exists.
    #
    # ```
    # QPACK::StaticTable.find(":method", "POST")  # => 20
    # QPACK::StaticTable.find(":method", "PATCH") # => nil
    # ```
    def self.find(name : String, value : String) : Int32?
      EXACT_INDEX[{name, value}]?
    end

    # Returns the lowest 0-based static table index with the given `name` in
    # O(1) time, or `nil` if `name` is not in the static table.
    #
    # ```
    # QPACK::StaticTable.find_name(":status")   # => 24
    # QPACK::StaticTable.find_name("x-unknown") # => nil
    # ```
    def self.find_name(name : String) : Int32?
      NAME_INDEX[name]?
    end

    # Returns all 0-based static table indices whose header name equals `name`.
    #
    # Returns an empty array if `name` is not present in the static table.
    #
    # ```
    # QPACK::StaticTable.find_all_by_name(":scheme") # => [22, 23]
    # QPACK::StaticTable.find_all_by_name("x-none")  # => []
    # ```
    def self.find_all_by_name(name : String) : Array(Int32)
      indices = [] of Int32
      STATIC_TABLE.each_with_index do |(entry_name, _), index|
        indices << index if entry_name == name
      end
      indices
    end

    # Returns the total number of entries in the QPACK static table (`99`).
    #
    # ```
    # QPACK::StaticTable.size # => 99
    # ```
    def self.size : Int32
      STATIC_TABLE.size
    end
  end
end
