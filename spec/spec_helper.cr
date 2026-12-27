require "spec"
require "../src/qpack"

# Specs also have to pass when everything runs in parallel.
{% if Fiber.has_constant?(:ExecutionContext) %}
  {% if Fiber::ExecutionContext.has_constant?(:Parallel) && (flag?(:execution_context) || (compare_versions(Crystal::VERSION, "1.21.0") >= 0 && !flag?(:preview_mt) && !flag?(:without_mt))) %}
    if threads = ENV["SPEC_THREADS"]?.try(&.to_i)
      Fiber::ExecutionContext.default.as(Fiber::ExecutionContext::Parallel).resize(threads)
    end
  {% end %}
{% end %}

# Long enough for any machine; only reached when something is broken.
DEADLINE = 10.seconds

def headers(*pairs : {String, String}) : QPACK::Headers
  QPACK::Headers.new(pairs)
end

def new_encoder(capacity : UInt64 = 4096_u64, blocked : UInt64 = 100_u64) : QPACK::Encoder
  QPACK::Encoder.new(capacity, blocked, capacity: capacity)
end

def new_decoder(capacity : UInt64 = 4096_u64, blocked : UInt64 = 100_u64) : QPACK::Decoder
  QPACK::Decoder.new(capacity, blocked)
end

# Encodes on one side and decodes on the other, delivering everything at once
# and in order.
def exchange(encoder : QPACK::Encoder, decoder : QPACK::Decoder, stream_id : UInt64, headers : QPACK::Headers) : QPACK::Headers
  section = encoder.encode(stream_id, headers)
  decoder.process_encoder_instructions(encoder.take_instructions)
  result = decoder.decode(stream_id, section).should be_a(QPACK::Headers)
  encoder.process_decoder_instructions(decoder.take_instructions)
  result
end

# Whether a field section refers to the dynamic table.
def dynamic?(section : Bytes) : Bool
  section[0] != 0
end

# Receives from *channel*, failing instead of waiting forever.
def receive_from(channel : Channel(T)) : T forall T
  select
  when value = channel.receive
    value
  when timeout(DEADLINE)
    fail("nothing received")
  end
end
