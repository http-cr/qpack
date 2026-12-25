# Decodes the QPACK offline interop corpus, which six other implementations
# encoded, and checks that invalid files are rejected.
#
# usage: qifs_interop DIRECTORY (a checkout of https://github.com/qpackers/qifs)
require "../src/qpack"
require "./qif"

DRAFTS          = %w[qpack-05 qpack-06]
IMPLEMENTATIONS = {"f5" => 72, "ls-qpack" => 96, "nghttp3" => 96, "proxygen" => 72, "qthingey" => 96, "quinn" => 96}

# Written for a draft in which these static table indices were invalid.
VALID_ERROR_FILES = {"err9", "err10"}
ERROR_FILES       = 12

directory = ARGV[0]? || abort "usage: qifs_interop DIRECTORY"
abort "No such directory: #{directory}" unless Dir.exists?(directory)

# Yields the stream ID and payload of each block.
def each_block(path : String, & : UInt64, Bytes ->) : Nil
  File.open(path) do |file|
    until file.pos == file.size
      stream_id = file.read_bytes(UInt64, IO::ByteFormat::BigEndian)
      payload = Bytes.new(file.read_bytes(UInt32, IO::ByteFormat::BigEndian))
      file.read_fully(payload)
      yield stream_id, payload
    end
  end
end

def set_capacity(capacity : UInt64) : Bytes
  io = IO::Memory.new
  QPACK::Wire.write_integer(io, capacity, 5, 0x20)
  io.to_slice
end

def decode(path : String, decoder : QPACK::Decoder) : Hash(UInt64, Array({String, String}))
  sections = {} of UInt64 => Array({String, String})
  each_block(path) do |stream_id, payload|
    if stream_id == 0
      decoder.process_encoder_instructions(payload).each { |section| sections[section.stream_id] = section.wait.to_a }
    else
      result = decoder.decode(stream_id, payload)
      sections[stream_id] = result.to_a if result.is_a?(QPACK::Headers)
    end
  end
  raise "#{decoder.blocked_stream_count} streams remain blocked" if decoder.blocked_stream_count > 0
  sections
end

originals = Hash(String, Array(Array({String, String}))).new do |hash, name|
  hash[name] = QIF.read(File.join(directory, "qifs", "#{name}.qif"))
end
failures = 0
total_files = total_sections = 0

DRAFTS.each do |draft|
  IMPLEMENTATIONS.each do |implementation, expected_files|
    paths = Dir.glob(File.join(directory, "encoded", draft, implementation, "*.out.*")).sort!
    if paths.size != expected_files
      STDERR.puts "#{draft}/#{implementation}: found #{paths.size} files instead of #{expected_files}"
      failures += 1
    end

    paths.each do |path|
      name, _, capacity, blocked, _ = File.basename(path).split('.')
      # Exactly the limits the encoder was given.
      decoder = QPACK::Decoder.new(capacity.to_u64, blocked.to_u64)
      # Some encoders of the time took the capacity for granted, which the final
      # RFC does not allow.
      decoder.process_encoder_instructions(set_capacity(capacity.to_u64))
      sections = decode(path, decoder)
      expected = originals[name].map_with_index(1) { |section, index| {index.to_u64, section} }.to_h
      raise "headers differ" unless sections == expected
      total_files += 1
      total_sections += sections.size
    rescue error
      STDERR.puts "#{path}: #{error.message} (#{error.class})"
      failures += 1
    end
  end
end

error_paths = Dir.glob(File.join(directory, "encoded", "errors", "err*"))
if error_paths.size != ERROR_FILES
  STDERR.puts "Found #{error_paths.size} invalid files instead of #{ERROR_FILES}"
  failures += 1
end
error_paths.each do |path|
  rejected = begin
    decode(path, QPACK::Decoder.new(4096, 100))
    false
  rescue QPACK::ConnectionError
    true
  end
  next if rejected != File.basename(path).in?(VALID_ERROR_FILES)
  STDERR.puts "#{path}: #{rejected ? "rejected" : "accepted"}"
  failures += 1
end

puts "#{total_files} files with #{total_sections} sections decoded, #{error_paths.size} error files checked, #{failures} failures"
exit 1 if failures > 0
