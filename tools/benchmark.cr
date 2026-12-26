# Measures throughput, and how costs grow with table size, completed streams and
# missing acknowledgments. Build with --release.
require "benchmark"
require "../src/qpack"

REQUEST = QPACK::Headers.new([
  {":method", "GET"},
  {":scheme", "https"},
  {":authority", "www.example.com"},
  {":path", "/api/v1/users/12345/profile?include=roles,permissions"},
  {"user-agent", "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36"},
  {"accept", "*/*"},
  {"accept-encoding", "gzip, deflate, br"},
  {"accept-language", "en-US,en;q=0.9"},
  {"cache-control", "no-cache"},
  {"x-request-id", "550e8400-e29b-41d4-a716-446655440000"},
])

def microseconds(count : Int32, &) : Float64
  (Benchmark.realtime { count.times { |index| yield index } }.total_microseconds / count).round(2)
end

def memory : Int64
  GC.collect
  (GC.stats.heap_size - GC.stats.free_bytes).to_i64
end

def pair(capacity : UInt64) : {QPACK::Encoder, QPACK::Decoder}
  {QPACK::Encoder.new(capacity, 100, capacity: capacity), QPACK::Decoder.new(capacity, 100)}
end

def exchange(encoder, decoder, stream_id : UInt64, headers : QPACK::Headers) : Bytes
  section = encoder.encode(stream_id, headers)
  decoder.process_encoder_instructions(encoder.take_instructions)
  decoder.decode(stream_id, section)
  encoder.process_decoder_instructions(decoder.take_instructions)
  section
end

puts "Throughput, 10 fields"
encoder, decoder = pair(4096)
section = exchange(encoder, decoder, 0, REQUEST)
static_encoder, static_decoder = pair(0)
static_section = static_encoder.encode(0, REQUEST)
Benchmark.ips(warmup: 0.5.seconds, calculation: 2.seconds) do |bench|
  bench.report("encode + acknowledge, dynamic") do
    encoder.encode(0, REQUEST)
    encoder.process_decoder_instructions(Bytes[0x80])
  end
  bench.report("encode, literals") { static_encoder.encode(0, REQUEST) }
  bench.report("decode, dynamic") do
    decoder.decode(0, section)
    decoder.take_instructions
  end
  bench.report("decode, literals") { static_decoder.decode(0, static_section) }
end

puts "\nEncoding 20 fields that change every time"
{0_u64, 4096_u64, 16_384_u64, 65_536_u64}.each do |capacity|
  encoder, decoder = pair(capacity)
  counter = 0
  lists = Array.new(1000) { QPACK::Headers.new(Array.new(20) { |index| {"x-h#{index}", (counter += 1).to_s} }) }
  # Encode each twice, so that all of them are inserted.
  lists.each_with_index { |list, index| 2.times { exchange(encoder, decoder, index.to_u64, list) } }
  cost = 0.0
  lists.each_with_index do |list, index|
    cost += microseconds(1) { encoder.encode(index.to_u64, list) }
    decoder.process_encoder_instructions(encoder.take_instructions)
    encoder.process_decoder_instructions(decoder.take_instructions)
    encoder.cancel_stream(index.to_u64, sent: false)
  end
  puts "  capacity #{capacity.to_s.rjust(6)}: #{(cost / lists.size).round(2)} µs, #{encoder.insert_count} insertions"
end

puts "\nDecoder after many completed streams"
encoder, decoder = pair(4096)
exchange(encoder, decoder, 0, QPACK::Headers.new([{"x-a", "b"}]))
before = memory
completed = 0_u64
{0_u64, 100_000_u64, 1_000_000_u64}.each do |streams|
  while completed < streams
    completed += 1
    decoder.decode(completed * 4, Bytes[0x00, 0x00, 0xd1])
    decoder.take_instructions
  end
  cost = microseconds(1000) { decoder.process_encoder_instructions(Bytes[0x00]) }
  puts "  #{streams.to_s.rjust(8)} streams: one insertion #{cost} µs, memory +#{(memory - before) // 1024} KiB"
end

puts "\nEncoder whose peer never acknowledges sections"
encoder, _ = pair(4096)
list = QPACK::Headers.new([{":status", "200"}, {"x-a", "b"}])
encoder.encode(0, list)
encoder.process_decoder_instructions(Bytes[0x01])
before = memory
encoded = 0_u64
{1000_u64, 10_000_u64, 100_000_u64, 400_000_u64}.each do |sections|
  while encoded < sections
    encoded += 1
    encoder.encode(encoded * 4, list)
  end
  cost = microseconds(1000) { encoder.encode(encoded * 4, list) }
  puts "  #{sections.to_s.rjust(8)} sections: encode #{cost} µs, memory +#{(memory - before) // 1024} KiB"
end

puts "\nEncoder with repeated name and no acknowledgments (blocked: 0)"
{4096_u64, 65_536_u64}.each do |capacity|
  encoder = QPACK::Encoder.new(capacity, 0_u64, capacity: capacity)
  1000.times do |i|
    headers = QPACK::Headers.new([{"x-same", "val-#{i}"}])
    2.times { encoder.encode(i.to_u64 * 4, headers) }
  end
  section_headers = QPACK::Headers.new(Array.new(100) { |i| {"x-same", "probe-#{i}"} })
  cost = microseconds(100) { encoder.encode(999_996_u64, section_headers) }
  puts "  capacity #{capacity.to_s.rjust(6)} (#{encoder.insert_count} entries): 100 fields #{cost} µs"
end
