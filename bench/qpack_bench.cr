require "benchmark"
require "../src/qpack"

sample_headers = QPACK::Headers.new
sample_headers.add(":method", "GET")
sample_headers.add(":scheme", "https")
sample_headers.add(":authority", "www.example.com")
sample_headers.add(":path", "/api/v1/users/12345/profile?include=roles,permissions")
sample_headers.add("user-agent", "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36")
sample_headers.add("accept", "*/*")
sample_headers.add("accept-encoding", "gzip, deflate, br")
sample_headers.add("accept-language", "en-US,en;q=0.9")
sample_headers.add("cache-control", "no-cache")
sample_headers.add("x-request-id", "550e8400-e29b-41d4-a716-446655440000")

enc_warm = QPACK::Encoder.new
dec_warm = QPACK::Decoder.new
fs1, instr1, _, _ = enc_warm.encode(sample_headers, stream_id: 0_u64)
dec_warm.process_encoder_instructions(instr1)
dec_warm.decode(fs1, stream_id: 0_u64)
enc_warm.process_decoder_instructions(dec_warm.section_acknowledgment(0_u64))

fs_warm, _, _, _ = enc_warm.encode(sample_headers, stream_id: 4_u64)
dec_warm.decode(fs_warm, stream_id: 4_u64)
enc_warm.process_decoder_instructions(dec_warm.section_acknowledgment(4_u64))

enc_static = QPACK::Encoder.new(use_dynamic_table: false)
dec_static = QPACK::Decoder.new(max_table_size: 0)
fs_static, _, _, _ = enc_static.encode(sample_headers)

puts "=== QPACK Benchmarks (Crystal --release) ==="
Benchmark.ips do |x|
  x.report("Encoder#encode (warm dynamic, 10 headers)") do
    enc_warm.encode(sample_headers)
  end

  x.report("Decoder#decode (warm dynamic, 10 headers)") do
    dec_warm.decode(fs_warm)
  end

  x.report("Encoder#encode (static-only, 10 headers)") do
    enc_static.encode(sample_headers)
  end

  x.report("Decoder#decode (static-only, 10 headers)") do
    dec_static.decode(fs_static)
  end
end
