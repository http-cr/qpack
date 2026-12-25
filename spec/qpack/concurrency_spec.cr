require "../spec_helper"

# Switches fibers in the middle of every write.
private class SlowIO < IO
  getter written = IO::Memory.new

  def read(slice : Bytes) : NoReturn
    raise IO::Error.new("Not readable")
  end

  def write(slice : Bytes) : Nil
    slice.each do |byte|
      @written.write_byte(byte)
      Fiber.yield
    end
  end
end

describe "concurrent use" do
  it "writes instructions in order, whichever fiber writes them" do
    encoder = new_encoder(1024)
    decoder = new_decoder(1024)
    encoder_stream = SlowIO.new
    sections = Channel({UInt64, Bytes, QPACK::Headers}).new(100)
    100_u64.times do |index|
      spawn do
        list = headers({"x-stream", "#{index}"}, {"x-shared", "#{index % 5}"})
        section = encoder.encode(index * 4, list)
        Fiber.yield
        encoder.write_instructions(encoder_stream)
        sections.send({index * 4, section, list})
      end
    end
    received = Array.new(100) { receive_from(sections) }

    decoder.process_encoder_instructions(encoder_stream.written.to_slice)
    decoder.insert_count.should eq encoder.insert_count
    received.each { |stream_id, section, list| decoder.decode(stream_id, section).should eq list }

    decoder_stream = SlowIO.new
    decoder.write_instructions(decoder_stream)
    encoder.process_decoder_instructions(decoder_stream.written.to_slice)
    encoder.outstanding_section_count.should eq 0
  end

  it "works from fibers that run in parallel" do
    encoder, decoder = new_encoder(512, 8), new_decoder(512, 8)
    context = Fiber::ExecutionContext::Parallel.new("qpack", 4)
    encoder_stream, decoder_stream = Channel(Bytes).new(10_000), Channel(Bytes).new(10_000)
    encoder_order, decoder_order = Sync::Mutex.new, Sync::Mutex.new
    # One result per fiber: `nil`, or why it failed.
    results = Channel(Exception?).new(10)
    start = ->(work : Proc(Nil)) do
      context.spawn do
        work.call
        results.send(nil)
      rescue error
        results.send(error)
      end
    end

    8_u64.times do |worker|
      start.call(-> do
        500_u64.times do |round|
          stream_id = (round * 8 + worker) * 4
          list = headers({":path", "/#{round % 7}"}, {"x-worker", "#{worker}"}, {"x-round", "#{round}"})
          section = encoder.encode(stream_id, list)
          encoder_order.synchronize { encoder_stream.send(encoder.take_instructions) }
          result = decoder.decode(stream_id, section)
          result = result.wait(DEADLINE) if result.is_a?(QPACK::BlockedSection)
          raise "Got #{result} instead of #{list}" unless result == list
          decoder_order.synchronize { decoder_stream.send(decoder.take_instructions) }
        end
      end)
    end
    start.call(-> do
      while data = encoder_stream.receive?
        decoder.process_encoder_instructions(data)
        decoder_order.synchronize { decoder_stream.send(decoder.take_instructions) }
      end
    end)
    start.call(-> do
      while data = decoder_stream.receive?
        encoder.process_decoder_instructions(data)
      end
    end)

    # If one of the readers fails, its error arrives among these.
    8.times { receive_from(results).should be_nil }
    encoder_stream.close
    receive_from(results).should be_nil
    decoder_stream.close
    receive_from(results).should be_nil

    encoder.outstanding_section_count.should eq 0
    encoder.known_received_count.should eq encoder.insert_count
    encoder.blocked_stream_count.should eq 0
    # How much was inserted depends on scheduling. But no reference may have been
    # leaked, which would keep the table from being replaced now.
    inserted = encoder.insert_count
    inserted.should be > 0
    20_u64.times do |index|
      list = headers({"x-later", "#{index}"})
      2.times { |time| exchange(encoder, decoder, 20_000_u64 + index * 8 + time * 4, list).should eq list }
    end
    encoder.insert_count.should be >= inserted + 20
  end
end
