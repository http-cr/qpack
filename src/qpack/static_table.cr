# QPACK static table as defined in RFC 9204 Appendix A
#
# The static table consists of 99 entries that are predefined
# and available to both encoder and decoder.
#
# Each entry consists of a name and optional value.
# Indices are 0-based in the array but 1-based in the protocol.

module QPACK
  STATIC_TABLE = [
    # Index 0 (protocol index 1)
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

  # Helper class to work with the static table
  module StaticTable
    # Get entry by index (both array index and protocol index are 0-based in QPACK)
    def self.[](index : Int) : {String, String}
      STATIC_TABLE[index]
    end

    # Get entry by protocol index (0-based in QPACK, unlike HPACK which is 1-based)
    def self.get(index : Int) : {String, String}?
      return nil if index < 0 || index >= STATIC_TABLE.size
      STATIC_TABLE[index]
    end

    # Find index of an entry (returns protocol index 0-based, or nil if not found)
    def self.find(name : String, value : String) : Int32?
      STATIC_TABLE.each_with_index do |(n, v), i|
        return i if n == name && v == value
      end
      nil
    end

    # Find index by name only (returns protocol index 0-based, or nil if not found)
    # If multiple entries exist with the same name, returns the first one
    def self.find_name(name : String) : Int32?
      STATIC_TABLE.each_with_index do |(n, v), i|
        return i if n == name
      end
      nil
    end

    # Find all indices with a given name (returns protocol indices 0-based)
    def self.find_all_by_name(name : String) : Array(Int32)
      indices = [] of Int32
      STATIC_TABLE.each_with_index do |(n, v), i|
        indices << i if n == name
      end
      indices
    end

    # Total number of entries
    def self.size : Int32
      STATIC_TABLE.size
    end
  end
end
