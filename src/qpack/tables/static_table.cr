module QPACK
  # :nodoc:
  #
  # The 99 predefined entries of RFC 9204 Appendix A, indexed from 0.
  module StaticTable
    ENTRIES = [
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

    # Lowest index of each entry and of each name.
    private EXACT = ENTRIES.each_with_index.to_a.reverse.to_h
    private NAMES = ENTRIES.each_with_index.map { |entry, index| {entry[0], index} }.to_a.reverse.to_h

    # Returns the entry at *index*, or `nil` if it does not exist.
    def self.[]?(index : UInt64) : {String, String}?
      ENTRIES[index]? if index < ENTRIES.size
    end

    # Returns the index of the entry with this *name* and *value*.
    def self.find(name : String, value : String) : UInt64?
      EXACT[{name, value}]?.try(&.to_u64)
    end

    # Returns the lowest index of an entry with this *name*.
    def self.find_name(name : String) : UInt64?
      NAMES[name]?.try(&.to_u64)
    end
  end
end
