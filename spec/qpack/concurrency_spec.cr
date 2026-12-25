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
    received = Array.new(100) { sections.receive }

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
    failures = Channel(Exception?).new(16)
    encoder_stream, decoder_stream = Channel(Bytes).new(1024), Channel(Bytes).new(1024)
    encoder_order, decoder_order = Sync::Mutex.new, Sync::Mutex.new
    done = Channel(Nil).new(2)

    context.spawn do
      while data = encoder_stream.receive?
        decoder.process_encoder_instructions(data)
        decoder_order.synchronize { decoder_stream.send(decoder.take_instructions) }
      end
      done.send(nil)
    end
    context.spawn do
      while data = decoder_stream.receive?
        encoder.process_decoder_instructions(data)
      end
      done.send(nil)
    end

    8_u64.times do |worker|
      context.spawn do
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
        failures.send(nil)
      rescue error
        failures.send(error)
      end
    end

    8.times { failures.receive.should be_nil }
    encoder_stream.close
    done.receive
    decoder_stream.close
    done.receive
    encoder.outstanding_section_count.should eq 0
    encoder.known_received_count.should eq encoder.insert_count
    encoder.insert_count.should be > 100
  end
end
