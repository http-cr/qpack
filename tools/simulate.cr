# Connects an encoder and a decoder through queues that delay, split and reorder
# everything QUIC may delay, split and reorder, and checks the invariants of
# RFC 9204 after each step.
#
# usage: simulate RUNS [FIRST_SEED]
require "../src/qpack"

class Simulation
  class Failure < Exception
  end

  NAMES  = %w[x-a x-bb x-ccc user-agent :path content-length Cookie authorization x-long-name-here]
  VALUES = ["", "1", "abc", "\xff\x00z", "/", "0"]
  STEPS  = 250

  private record Sent, section : Bytes, headers : QPACK::Headers

  # Counts what happened, over all runs.
  class_getter statistics = Hash(String, Int64).new(0_i64)

  @maximum : UInt64
  @limit : UInt64
  @settings_applied = true
  @max_section_size : UInt64

  def initialize(seed : Int32)
    @random = Random.new(seed)
    @maximum = [0_u64, 64_u64, 100_u64, 128_u64, 256_u64, 512_u64, 4096_u64].sample(@random)
    capacity = @random.next_bool ? @maximum : @random.rand(@maximum + 1)
    @limit = [0_u64, 1_u64, 2_u64, 5_u64, 100_u64].sample(@random)
    @max_section_size = @random.rand(4) == 0 ? 180_u64 : QPACK::Decoder::DEFAULT_MAX_FIELD_SECTION_SIZE
    @settings_applied = @random.rand(3) != 0
    @encoder = if @settings_applied
                 QPACK::Encoder.new(@maximum, @limit, capacity: capacity, huffman: @random.next_bool)
               else
                 QPACK::Encoder.new(capacity: capacity, huffman: @random.next_bool)
               end
    @decoder = QPACK::Decoder.new(@maximum, @limit, max_field_section_size: @max_section_size)
    # Receives every instruction immediately, to know what the encoder's table
    # looks like.
    @mirror = QPACK::Decoder.new(@maximum, @limit)
    @encoder_stream = IO::Memory.new
    @decoder_stream = IO::Memory.new
    @streams = {} of UInt64 => Deque(Sent)
    @blocked = {} of UInt64 => Deque({QPACK::BlockedSection, QPACK::Headers})
    @cancelled = Set(UInt64).new
    @next_stream_id = 0_u64
  end

  def run : Nil
    STEPS.times do
      step
      check
    end
    drain
  end

  private def count(event : String) : Nil
    @@statistics[event] += 1
  end

  private def step : Nil
    if !@settings_applied && @random.rand(20) == 0
      @encoder.apply_settings(@maximum, @limit)
      @settings_applied = true
      count "late_settings"
      return
    end
    case @random.rand(100)
    when 0...30  then send_section
    when 30...55 then deliver_encoder_stream(@random.rand(1..40))
    when 55...80 then deliver_section
    when 80...95 then deliver_decoder_stream(@random.rand(1..6))
    when 95...98 then cancel
    else              discard
    end
  end

  private def random_headers : QPACK::Headers
    list = QPACK::Headers.new
    @random.rand(0..6).times do
      value = (VALUES + ["v#{@random.rand(12)}", "w" * @random.rand(60)]).sample(@random)
      list.add(NAMES.sample(@random), value, never_index: @random.rand(10) == 0)
    end
    list
  end

  # A new request, or another section of an existing stream.
  private def random_stream_id : UInt64
    return @random.rand(@next_stream_id // 4) * 4 if @next_stream_id > 0 && @random.rand(3) == 0
    @next_stream_id += 4
    @next_stream_id - 4
  end

  private def encode(stream_id : UInt64, list : QPACK::Headers) : Bytes
    section = @encoder.encode(stream_id, list)
    instructions = @encoder.take_instructions
    @mirror.process_encoder_instructions(instructions)
    @encoder_stream.write(instructions)
    section
  end

  private def send_section : Nil
    stream_id = random_stream_id
    return if @cancelled.includes?(stream_id)
    list = random_headers
    (@streams[stream_id] ||= Deque(Sent).new) << Sent.new(encode(stream_id, list), list)
  end

  # Encodes a section for a stream that is reset before anything is sent.
  private def discard : Nil
    @next_stream_id += 4
    stream_id = @next_stream_id - 4
    @cancelled << stream_id
    encode(stream_id, random_headers)
    @encoder.cancel_stream(stream_id, sent: false)
    count "discarded"
  end

  private def deliver_encoder_stream(size : Int32) : Nil
    @decoder.process_encoder_instructions(shift(@encoder_stream, size)).each do |result|
      expected_result, list = @blocked[result.stream_id].shift
      raise Failure.new("sections unblocked out of order") unless result == expected_result
      @blocked.delete(result.stream_id) if @blocked[result.stream_id].empty?
      count "unblocked"
      begin
        verify(result.wait, list)
      rescue QPACK::FieldSectionTooLargeError
        raise Failure.new("section should have fit") if list.field_section_size <= @max_section_size
        count "too_large"
      end
    end
  end

  private def deliver_decoder_stream(size : Int32) : Nil
    # Taking them rarely makes the decoder combine confirmations.
    @decoder_stream.write(@decoder.take_instructions) if @random.next_bool
    @encoder.process_decoder_instructions(shift(@decoder_stream, size))
  end

  private def deliver_section : Nil
    candidates = @streams.select { |_, sections| !sections.empty? }.keys
    return if candidates.empty?
    stream_id = candidates.sample(@random)
    sent = @streams[stream_id].shift

    buffer = sent.section.dup
    result = begin
      @decoder.decode(stream_id, buffer)
    rescue QPACK::FieldSectionTooLargeError
      raise Failure.new("section should have fit") if sent.headers.field_section_size <= @max_section_size
      count "too_large"
      return
    end
    buffer.fill(0xff)
    case result
    in QPACK::Headers
      raise Failure.new("section overtook an earlier one") if @blocked.has_key?(stream_id)
      count "dynamic" if sent.section[0] != 0
      verify(result, sent.headers)
    in QPACK::BlockedSection
      count "blocked"
      (@blocked[stream_id] ||= Deque({QPACK::BlockedSection, QPACK::Headers}).new) << {result, sent.headers}
    end
  end

  private def verify(actual : QPACK::Headers, sent : QPACK::Headers) : Nil
    count "sections"
    raise Failure.new("sent #{sent} but received #{actual}") unless actual.size == sent.size
    received = [] of QPACK::Field
    actual.each_field { |field| received << field }
    index = 0
    sent.each_field do |field|
      other = received[index]
      index += 1
      equal = other.name == field.name.downcase && other.value == field.value
      raise Failure.new("sent #{field} but received #{other}") unless equal
      raise Failure.new("lost the never-indexed flag") if field.never_index? && !other.never_index?
    end
  end

  private def cancel : Nil
    candidates = @streams.keys.reject { |stream_id| @cancelled.includes?(stream_id) }
    return if candidates.empty?
    stream_id = candidates.sample(@random)
    @cancelled << stream_id
    @streams.delete(stream_id)
    @decoder.cancel_stream(stream_id)
    @blocked.delete(stream_id).try &.each do |blocked, _|
      raise Failure.new("cancelled section did not fail") unless blocked.error.is_a?(QPACK::StreamCancelledError)
    end
    count "cancelled"
  end

  private def shift(stream : IO::Memory, size : Int32) : Bytes
    all = stream.to_slice.dup
    size = Math.min(size, all.size)
    stream.clear
    stream.write(all[size..])
    all[0, size]
  end

  # Recomputes from scratch what the encoder tracks incrementally.
  private def check : Nil
    received = @encoder.known_received_count
    table = @encoder.@table
    unless table.first_index == @mirror.@table.first_index && table.insert_count == @mirror.insert_count
      raise Failure.new("encoder table differs from what was sent")
    end
    raise Failure.new("evicted an unacknowledged entry") if table.first_index > received
    raise Failure.new("peer confirmed more than it has") if received > @decoder.insert_count

    at_risk = 0
    @encoder.@tracker.@sections.each_value do |sections|
      raise Failure.new("evicted an entry in use") if sections.any? { |section| section.oldest_reference < table.first_index }
      at_risk += 1 if sections.any? { |section| section.required_insert_count > received }
    end
    raise Failure.new("#{at_risk} streams may block, limit is #{@limit}") if at_risk > @limit
    raise Failure.new("wrong number of streams at risk") if at_risk != @encoder.blocked_stream_count
  end

  # Delivers the rest; nothing may be left over.
  private def drain : Nil
    deliver_encoder_stream(@encoder_stream.size)
    raise Failure.new("sections remain blocked") unless @blocked.empty? && @decoder.blocked_stream_count == 0
    until @streams.each_value.all?(&.empty?)
      deliver_section
    end
    @decoder_stream.write(@decoder.take_instructions)
    deliver_decoder_stream(@decoder_stream.size)
    unless @encoder.known_received_count == @encoder.insert_count == @decoder.insert_count
      raise Failure.new("insertions remain unconfirmed")
    end
    raise Failure.new("sections remain unacknowledged") unless @encoder.outstanding_section_count == 0
    raise Failure.new("entries remain pinned") unless @encoder.@table.@slots.all?(&.pins.zero?)
    @@statistics["insertions"] += @encoder.insert_count
  end
end

runs = ARGV[0]?.try(&.to_i?) || abort "usage: simulate RUNS [FIRST_SEED]"
first_seed = ARGV[1]?.try(&.to_i) || 0
abort "nothing to do" unless runs > 0

failures = Hash(String, Array(Int32)).new { |hash, key| hash[key] = [] of Int32 }
(first_seed...first_seed + runs).each do |seed|
  Simulation.new(seed).run
rescue error : QPACK::Error | Simulation::Failure | KeyError | IndexError | ArgumentError | OverflowError
  failures["#{error.class}: #{error.message.to_s.gsub(/\d+/, "N")}"] << seed
end

puts "#{runs} runs: #{Simulation.statistics}"
failures.each { |message, seeds| puts "#{seeds.size} failures, first with seed #{seeds.first}: #{message}" }
exit 1 unless failures.empty?

expected = %w[sections dynamic blocked unblocked cancelled discarded insertions late_settings too_large]
missing = expected.reject { |event| Simulation.statistics[event] > 0 }
abort "The simulation never covered: #{missing.join(", ")}" unless missing.empty?
