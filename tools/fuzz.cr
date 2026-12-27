# Feeds random and mutated input to the three parsers. Anything but the
# documented error of each is a bug.
#
# usage: fuzz ITERATIONS [SEED]
require "../src/qpack"

iterations = ARGV[0]?.try(&.to_i?) || abort "usage: fuzz ITERATIONS [SEED]"
abort "nothing to do" unless iterations > 0
random = Random.new(ARGV[1]?.try(&.to_i) || 0)
results = Hash(String, Int32).new(0)

# Biased towards prefix boundaries and small numbers.
noise = ->(size : Int32) do
  Bytes.new(size) do
    case random.rand(6)
    when 0 then 0xff_u8
    when 1 then random.rand(6).to_u8
    else        random.rand(256).to_u8
    end
  end
end

mutate = ->(bytes : Bytes) do
  bytes = bytes.dup
  random.rand(0..2).times { bytes[random.rand(bytes.size)] = random.rand(256).to_u8 } unless bytes.empty?
  bytes
end

iterations.times do |iteration|
  capacity = [0_u64, 64_u64, 4096_u64].sample(random)
  max_size = [32_u64, 128_u64, 1000_u64].sample(random)
  encoder = QPACK::Encoder.new(4096, 100, capacity: 4096)
  decoder = QPACK::Decoder.new(capacity, 2, max_field_section_size: max_size)
  stream_decoder = QPACK::Decoder.new(capacity, 2, max_field_section_size: max_size)
  sections = Array.new(3) do |index|
    encoder.encode(index.to_u64 * 4, [{"x-a", "#{random.rand(3)}"}, {"x-b", "value"}, {":path", "/x"}])
  end
  instructions = encoder.take_instructions
  decoder_failed = false
  stream_decoder_failed = false
  encoder_failed = false

  4.times do
    stream_id = random.rand(3).to_u64 * 4
    unless decoder_failed
      begin
        name = "decode"
        decoder.decode(stream_id, random.next_bool ? noise.call(random.rand(14)) : mutate.call(sections.sample(random)))
        results["decode: ok"] += 1
      rescue error : QPACK::FieldSectionTooLargeError
        results["decode: #{error.class}"] += 1
      rescue error : QPACK::DecompressionError
        decoder_failed = true
        results["decode: #{error.class}"] += 1
      rescue error
        STDERR.puts "iteration #{iteration}, #{name}:"
        raise error
      end
    end

    unless decoder_failed || iteration.even?
      begin
        name = "decode unblock"
        ready = decoder.process_encoder_instructions(instructions)
        ready.each do |section|
          if section.error.is_a?(QPACK::DecompressionError)
            decoder_failed = true
            results["decode unblock: DecompressionError"] += 1
          elsif section.error
            results["decode unblock: #{section.error.class}"] += 1
          else
            results["decode unblock: ok"] += 1
          end
        end
      rescue error : QPACK::EncoderStreamError
        decoder_failed = true
        results["decode unblock: #{error.class}"] += 1
      rescue error
        STDERR.puts "iteration #{iteration}, #{name}:"
        raise error
      end
    end

    unless stream_decoder_failed
      begin
        name = "encoder stream"
        stream_decoder.process_encoder_instructions(random.next_bool ? noise.call(random.rand(14)) : mutate.call(instructions))
        results["encoder stream: ok"] += 1
      rescue error : QPACK::EncoderStreamError
        stream_decoder_failed = true
        results["encoder stream: #{error.class}"] += 1
      rescue error
        STDERR.puts "iteration #{iteration}, #{name}:"
        raise error
      end
    end

    unless encoder_failed
      begin
        name = "decoder stream"
        encoder.process_decoder_instructions(random.next_bool ? noise.call(random.rand(4)) : Bytes[0x80_u8 | stream_id.to_u8])
        results["decoder stream: ok"] += 1
      rescue error : QPACK::DecoderStreamError
        encoder_failed = true
        results["decoder stream: #{error.class}"] += 1
      rescue error
        STDERR.puts "iteration #{iteration}, #{name}:"
        raise error
      end
    end
  end
end

EXPECTED_RESULTS = {
  "decode: ok",
  "decode: QPACK::FieldSectionTooLargeError",
  "decode: QPACK::DecompressionError",
  "decode unblock: ok",
  "decode unblock: DecompressionError",
  "decode unblock: QPACK::FieldSectionTooLargeError",
  "decode unblock: QPACK::EncoderStreamError",
  "encoder stream: ok",
  "encoder stream: QPACK::EncoderStreamError",
  "decoder stream: ok",
  "decoder stream: QPACK::DecoderStreamError",
}

results.to_a.sort!.each { |result, count| puts "#{count.to_s.rjust(9)} #{result}" }
missing = EXPECTED_RESULTS.reject { |key| results[key] > 0 }
abort "Missing fuzz categories: #{missing.join(", ")}" unless missing.empty?
