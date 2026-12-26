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

# Holds the first write until told to go on.
private class HeldIO < IO
  getter writing = Channel(Nil).new
  getter go_on = Channel(Nil).new
  getter written = IO::Memory.new
  @held = false

  def read(slice : Bytes) : NoReturn
    raise IO::Error.new("Not readable")
  end

  def write(slice : Bytes) : Nil
    unless @held
      @held = true
      @writing.send(nil)
      @go_on.receive
    end
    @written.write(slice)
  end
end

describe "concurrent use" do
  it "does not let instructions overtake others whose write is in progress" do
    encoder, decoder = new_encoder(1024), new_decoder(1024)
    io = HeldIO.new
    finished = Channel(Nil).new(2)
    write = -> do
      spawn do
        encoder.write_instructions(io)
        finished.send(nil)
      end
    end

    lists = {headers({"x-first", "1"}), headers({"x-second", "2"})}
    first = encoder.encode(0, lists[0])
    write.call
    receive_from(io.writing)
    second = encoder.encode(4, lists[1])
    write.call
    # The other fiber gets as far as it can.
    10.times { Fiber.yield }
    sleep 10.milliseconds
    io.written.should be_empty
    io.go_on.send(nil)
    2.times { receive_from(finished) }

    decoder.process_encoder_instructions(io.written.to_slice)
    decoder.decode(0, first).should eq lists[0]
    decoder.decode(4, second).should eq lists[1]
  end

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

  it "handles cancel_stream and close racing against decode and wait in parallel" do
    context = Fiber::ExecutionContext::Parallel.new("qpack-cancel", 4)
    50.times do |round|
      encoder, decoder = new_encoder(4096, 16), new_decoder(4096, 16)
      sections = Array.new(8) { |i| encoder.encode(i.to_u64 * 4, headers({"x-race-#{i}", "v#{round}"})) }
      instructions = encoder.take_instructions
      results = Channel(Exception?).new(10)

      8.times do |i|
        context.spawn do
          begin
            res = decoder.decode(i.to_u64 * 4, sections[i])
            res.wait(DEADLINE) if res.is_a?(QPACK::BlockedSection)
            results.send(nil)
          rescue QPACK::StreamCancelledError
            results.send(nil)
          rescue error
            results.send(error)
          end
        end
      end

      context.spawn do
        begin
          if round.even?
            4.times { |i| decoder.cancel_stream(i.to_u64 * 4) }
            decoder.process_encoder_instructions(instructions)
          else
            decoder.close
          end
          results.send(nil)
        rescue QPACK::StreamCancelledError
          results.send(nil)
        rescue error
          results.send(error)
        end
      end

      9.times { receive_from(results).should be_nil }
      decoder.blocked_stream_count.should eq 0
    end
  end
end
