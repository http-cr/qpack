# Lets lsqpack_diff.py control an encoder and a decoder: one command per line,
# one reply per line, binary data in hexadecimal, "-" for nothing.
require "../src/qpack"

def dump(bytes : Bytes) : String
  bytes.empty? ? "-" : bytes.hexstring
end

def dump(headers : QPACK::Headers) : String
  headers.empty? ? "-" : headers.join(',') { |name, value| "#{name.to_slice.hexstring}:#{value.to_slice.hexstring}" }
end

def parse(word : String) : Bytes
  word == "-" ? Bytes.empty : word.hexbytes
end

def parse_headers(word : String) : QPACK::Headers
  headers = QPACK::Headers.new
  return headers if word == "-"
  word.split(',') do |field|
    name, value = field.split(':')
    headers.add(String.new(name.hexbytes), String.new(value.hexbytes))
  end
  headers
end

encoder = QPACK::Encoder.new
decoder = QPACK::Decoder.new

while line = gets
  words = line.split(' ')
  begin
    reply =
      case words[0]
      when "NEW" # maximum capacity, own capacity, blocked streams
        encoder = QPACK::Encoder.new(words[1].to_u64, words[3].to_u64, capacity: words[2].to_u64)
        decoder = QPACK::Decoder.new(words[1].to_u64, words[3].to_u64, max_field_section_size: 1_u64 << 30)
        ""
      when "ENCODE" # stream ID, headers -> instructions, section
        section = encoder.encode(words[1].to_u64, parse_headers(words[2]))
        "#{dump(encoder.take_instructions)} #{dump(section)}"
      when "DECODER_STREAM"
        encoder.process_decoder_instructions(parse(words[1]))
        ""
      when "ENCODER_STREAM" # -> instructions, then stream ID=headers ...
        sections = decoder.process_encoder_instructions(parse(words[1]))
        ([dump(decoder.take_instructions)] + sections.map { |ready| "#{ready.stream_id}=#{dump(ready.wait)}" }).join(' ')
      when "DECODE" # stream ID, section -> instructions, headers
        result = decoder.decode(words[1].to_u64, parse(words[2]))
        result.is_a?(QPACK::Headers) ? "#{dump(decoder.take_instructions)} #{dump(result)}" : "BLOCKED"
      when "CANCEL" # stream ID -> instructions
        decoder.cancel_stream(words[1].to_u64)
        dump(decoder.take_instructions)
      else
        raise "Unknown command #{words[0]}"
      end
    puts "OK #{reply}"
  rescue error
    puts "ERROR #{error.class}: #{error.message}"
  end
  STDOUT.flush
end
