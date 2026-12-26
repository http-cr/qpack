require "../spec_helper"

# Sets the capacity to 4096.
private CAPACITY_4096 = Bytes[0x3f, 0xe1, 0x1f]

# Inserts a: b (34 bytes).
private INSERT_AB = Bytes[0x41, 0x61, 0x01, 0x62]

private def decoder_with_entries(count : Int32, blocked : UInt64 = 100_u64) : QPACK::Decoder
  decoder = new_decoder(blocked: blocked)
  decoder.process_encoder_instructions(CAPACITY_4096)
  count.times { decoder.process_encoder_instructions(INSERT_AB) }
  decoder
end

private def expect_decompression_error(decoder : QPACK::Decoder, section : Bytes, message : String | Regex) : Nil
  error = expect_raises(QPACK::DecompressionError, message) { decoder.decode(0, section) }
  error.code.should eq 0x0200
end

private def expect_encoder_stream_error(decoder : QPACK::Decoder, data : Bytes, message : String | Regex) : Nil
  error = expect_raises(QPACK::EncoderStreamError, message) { decoder.process_encoder_instructions(data) }
  error.code.should eq 0x0201
end

describe QPACK::Decoder do
  describe "#initialize" do
    it "disables the dynamic table by default" do
      expect_encoder_stream_error(QPACK::Decoder.new, Bytes[0x21], "exceeds the maximum")
      expect_decompression_error(QPACK::Decoder.new, Bytes[0x02, 0x00, 0x80], "Encoded Insert Count")
    end

    it "rejects an absurd table capacity" do
      expect_raises(ArgumentError, "Maximum table capacity") { QPACK::Decoder.new((1_u64 << 30) + 1) }
    end
  end

  describe "#decode" do
    it "decodes every representation, including the never-indexed flag" do
      decoder = decoder_with_entries(2)
      cases = {
        # Required Insert Count 0
        "0000d1"               => {":method", "GET", false},
        "0000500178"           => {":authority", "x", false},
        "0000700178"           => {":authority", "x", true},
        "0000216e0176"         => {"n", "v", false},
        "0000316e0176"         => {"n", "v", true},
        "00002900" + "00"      => nil, # invalid Huffman padding
        "000050" + "82" + "ff" => nil, # truncated
        # Required Insert Count 2, base 2
        "030080"     => {"a", "b", false},
        "0300400178" => {"a", "x", false},
        "0300600178" => {"a", "x", true},
        # Required Insert Count 2, base 0
        "038111"     => {"a", "b", false},
        "0381010178" => {"a", "x", false},
        "0381090178" => {"a", "x", true},
      }
      cases.each do |hex, expected|
        if expected
          name, value, never_index = expected
          decoder.decode(0, hex.hexbytes).should eq QPACK::Headers.new.add(name, value, never_index: never_index)
        else
          expect_raises(QPACK::DecompressionError) { decoder_with_entries(2).decode(0, hex.hexbytes) }
        end
      end
    end

    it "decodes Huffman-coded names and values" do
      # RFC 7541 Appendix C.4.3: custom-key: custom-value
      section = "00002f01" + "25a849e95ba97d7f" + "89" + "25a849e95bb8e8b4bf"
      new_decoder.decode(0, section.hexbytes).should eq headers({"custom-key", "custom-value"})
    end

    it "decodes an empty section" do
      new_decoder.decode(0, Bytes[0, 0]).should eq QPACK::Headers.new
    end

    it "raises DecompressionError for any malformed prefix" do
      expect_decompression_error(new_decoder, Bytes.empty, "end of input")
      expect_decompression_error(new_decoder, Bytes[0x00], "Delta Base")
      expect_decompression_error(new_decoder, Bytes[0xff], "end of input")
      expect_decompression_error(new_decoder, Bytes[0x00, 0xff], "end of input")
      expect_decompression_error(new_decoder, Bytes[0xff] + Bytes.new(8, 0xff) + Bytes[0x7f, 0], "62 bits")
      expect_decompression_error(new_decoder, Bytes[0x00, 0x80], "Base is negative")
      expect_decompression_error(decoder_with_entries(1), Bytes[0x02, 0x81, 0x10], "Base is negative")
    end

    it "raises DecompressionError for every truncation of a section" do
      section = Bytes[0x00, 0x00, 0x21, 0x6e, 0x03, 0x61, 0x62, 0x63]
      (3...section.size).each do |size|
        expect_decompression_error(new_decoder, section[0, size], "end of input")
      end
    end

    it "rejects invalid static table indices" do
      expect_decompression_error(new_decoder, Bytes[0, 0, 0xff, 0x24], "static table index 99")
      expect_decompression_error(new_decoder, Bytes[0, 0, 0x5f, 0x54, 0x00], "static table index 99")
    end

    it "rejects references at or above the Required Insert Count" do
      # Required Insert Count 1; in each case the entry with index 1 exists.
      expect_decompression_error(decoder_with_entries(3), Bytes[0x02, 0x01, 0x80], "not below Required Insert Count 1")
      expect_decompression_error(decoder_with_entries(3), Bytes[0x02, 0x01, 0x40, 0x00], "not below Required Insert Count 1")
      expect_decompression_error(decoder_with_entries(3), Bytes[0x02, 0x00, 0x10], "not below Required Insert Count 1")
      expect_decompression_error(decoder_with_entries(3), Bytes[0x02, 0x00, 0x00, 0x00], "not below Required Insert Count 1")
    end

    it "rejects relative indices beyond the base" do
      expect_decompression_error(decoder_with_entries(3), Bytes[0x02, 0x00, 0x81], "not below base 1")
      expect_decompression_error(decoder_with_entries(3), Bytes[0x02, 0x00, 0x41, 0x00], "not below base 1")
    end

    it "rejects a Required Insert Count larger than necessary" do
      expect_decompression_error(decoder_with_entries(3), Bytes[0x03, 0x00, 0x81], "Required Insert Count is 2 but 1 would do")
      expect_decompression_error(decoder_with_entries(3), Bytes[0x03, 0x00, 0xd1], "Required Insert Count is 2 but 0 would do")
    end

    it "reconstructs the Required Insert Count across wraparounds" do
      # Capacity 64: at most 2 entries, values are encoded modulo 4.
      decoder = new_decoder(64)
      decoder.process_encoder_instructions(Bytes[0x3f, 0x21])
      (1_u64..20).each do |count|
        decoder.process_encoder_instructions(Bytes[0x41, 0x61, 0x01, 0x40_u8 + count.to_u8])
        section = Bytes[(count % 4 + 1).to_u8, 0x00, 0x80]
        decoder.decode(0, section).should eq headers({"a", (0x40 + count).chr.to_s})
      end
    end

    it "rejects impossible Encoded Insert Counts" do
      expect_decompression_error(new_decoder(64), Bytes[0x05, 0x00, 0x80], "exceeds 4")
      expect_decompression_error(new_decoder(64), Bytes[0x04, 0x00, 0x80], "is invalid")
      expect_decompression_error(new_decoder(64), Bytes[0x01, 0x00, 0x80], "not encoded as zero")
    end

    it "fails permanently after a DecompressionError" do
      decoder = new_decoder
      blocked = decoder.decode(4, Bytes[0x02, 0x00, 0x80]).should be_a(QPACK::BlockedSection)
      expect_decompression_error(decoder, Bytes[0, 0, 0xff, 0x24], "static table index 99")
      expect_decompression_error(decoder, Bytes[0, 0, 0xd1], "static table index 99")
      expect_raises(QPACK::DecompressionError, "static table index 99") { decoder.process_encoder_instructions(CAPACITY_4096) }
      expect_raises(QPACK::DecompressionError, "static table index 99") { blocked.wait(DEADLINE) }
      decoder.blocked_stream_count.should eq 0
    end

    it "stops decoding on the first unblocked DecompressionError and fails remaining blocked sections" do
      decoder = new_decoder
      good_first = decoder.decode(0, Bytes[0x02, 0x00, 0x80]).should be_a(QPACK::BlockedSection)
      bad_first = decoder.decode(4, Bytes[0x02, 0x00, 0xff, 0x24]).should be_a(QPACK::BlockedSection)
      good_after = decoder.decode(8, Bytes[0x02, 0x00, 0x80]).should be_a(QPACK::BlockedSection)
      still_blocked = decoder.decode(12, Bytes[0x03, 0x00, 0x80]).should be_a(QPACK::BlockedSection)

      ready = decoder.process_encoder_instructions(CAPACITY_4096 + Bytes[0x41, 0x61, 0x01, 0x31])
      ready.map(&.stream_id).should eq [0_u64, 4_u64, 8_u64, 12_u64]
      good_first.wait(DEADLINE).should eq headers({"a", "1"})
      expect_raises(QPACK::DecompressionError, "static table index 99") { bad_first.wait(DEADLINE) }
      expect_raises(QPACK::DecompressionError, "static table index 99") { good_after.wait(DEADLINE) }
      expect_raises(QPACK::DecompressionError, "static table index 99") { still_blocked.wait(DEADLINE) }
      # Only stream 0 was acknowledged; stream 8 was never decoded or acknowledged.
      decoder.take_instructions.should eq Bytes[0x80]
      decoder.blocked_stream_count.should eq 0
      expect_decompression_error(decoder, Bytes[0, 0, 0xd1], "static table index 99")
    end

    it "enforces the maximum size exactly" do
      decoder = QPACK::Decoder.new(max_field_section_size: 84)
      # :method: GET counts 42 bytes.
      decoder.decode(0, Bytes[0, 0, 0xd1, 0xd1]).should be_a(QPACK::Headers)
      expect_raises(QPACK::FieldSectionTooLargeError, "84 bytes") { decoder.decode(0, Bytes[0, 0, 0xd1, 0xd1, 0xc0]) }
    end

    it "stops at the limit instead of expanding a small section into a huge one" do
      decoder = new_decoder
      decoder.process_encoder_instructions(CAPACITY_4096)
      decoder.process_encoder_instructions(Bytes[0x41, 0x61, 0x7f, 0xa1, 0x1e] + Bytes.new(4000, 0x62))
      # 65,534 references to an entry of 4 KB. The invalid last one is not reached.
      section = Bytes.new(65_537, 0x80)
      section[0], section[1], section[-1] = 0x02_u8, 0x00_u8, 0xff_u8
      before = GC.stats.total_bytes
      expect_raises(QPACK::FieldSectionTooLargeError) { decoder.decode(0, section) }
      (GC.stats.total_bytes - before).should be < 65_536
    end

    it "keeps the connection usable after a section that is too large" do
      encoder = new_encoder
      decoder = QPACK::Decoder.new(4096, 100, max_field_section_size: 100)
      big = encoder.encode(0, headers({"x-big", "v" * 100}))
      trailers = encoder.encode(0, headers({"x-ok", "1"}))
      decoder.process_encoder_instructions(encoder.take_instructions)
      expect_raises(QPACK::FieldSectionTooLargeError) { decoder.decode(0, big) }
      decoder.decode(0, trailers).should eq headers({"x-ok", "1"})
      encoder.process_decoder_instructions(decoder.take_instructions)
      encoder.outstanding_section_count.should eq 0
      encoder.known_received_count.should eq 2
    end
  end

  describe "blocked sections" do
    it "copies the section" do
      encoder, decoder = new_encoder, new_decoder
      list = headers({"x-a", "1"}, {":path", "/secret"})
      buffer = encoder.encode(0, list).dup
      blocked = decoder.decode(0, buffer).should be_a(QPACK::BlockedSection)
      buffer.fill(0xd1)
      decoder.process_encoder_instructions(encoder.take_instructions).should eq [blocked]
      blocked.wait.should eq list
    end

    it "reports progress" do
      encoder, decoder = new_encoder, new_decoder
      blocked = decoder.decode(4, encoder.encode(4, headers({"x-a", "1"}))).should be_a(QPACK::BlockedSection)
      blocked.stream_id.should eq 4
      blocked.required_insert_count.should eq 1
      blocked.ready?.should be_false
      blocked.error.should be_nil
      decoder.blocked_stream_count.should eq 1
      expect_raises(IO::TimeoutError, "stream 4") { blocked.wait(1.millisecond) }

      decoder.process_encoder_instructions(encoder.take_instructions)
      blocked.ready?.should be_true
      blocked.error.should be_nil
      2.times { blocked.wait(DEADLINE).should eq headers({"x-a", "1"}) }
      decoder.blocked_stream_count.should eq 0
    end

    it "delivers only what became decodable" do
      encoder, decoder = new_encoder, new_decoder
      first = decoder.decode(0, encoder.encode(0, headers({"x-a", "1"}))).should be_a(QPACK::BlockedSection)
      first_instructions = encoder.take_instructions
      second = decoder.decode(4, encoder.encode(4, headers({"x-b", "2"}))).should be_a(QPACK::BlockedSection)
      decoder.process_encoder_instructions(first_instructions).should eq [first]
      second.ready?.should be_false
      decoder.process_encoder_instructions(encoder.take_instructions).should eq [second]
    end

    it "wakes up waiting fibers" do
      encoder, decoder = new_encoder, new_decoder
      blocked = decoder.decode(0, encoder.encode(0, headers({"x-a", "1"}))).should be_a(QPACK::BlockedSection)
      waiting, results = Channel(Nil).new, Channel(QPACK::Headers).new(2)
      2.times do
        spawn do
          waiting.send(nil)
          results.send(blocked.wait(DEADLINE))
        end
      end
      2.times { receive_from(waiting) }
      Fiber.yield
      decoder.process_encoder_instructions(encoder.take_instructions)
      2.times { receive_from(results).should eq headers({"x-a", "1"}) }
    end

    it "decodes several sections of one stream in order" do
      encoder, decoder = new_encoder, new_decoder
      sections = {encoder.encode(0, headers({"x-a", "1"})), encoder.encode(0, headers({"x-b", "2"})),
                  encoder.encode(0, headers({":method", "GET"}))}
      blocked = sections.map { |section| decoder.decode(0, section).should be_a(QPACK::BlockedSection) }
      decoder.blocked_stream_count.should eq 1
      decoder.process_encoder_instructions(encoder.take_instructions).should eq blocked.to_a
      blocked.map(&.wait).should eq({headers({"x-a", "1"}), headers({"x-b", "2"}), headers({":method", "GET"})})
      decoder.take_instructions.should eq Bytes[0x80, 0x80]
    end

    it "reports a malformed unblocked section and fails the decoder permanently" do
      decoder = new_decoder
      # Required Insert Count 1, static index 99.
      bad = decoder.decode(0, Bytes[0x02, 0x00, 0xff, 0x24]).should be_a(QPACK::BlockedSection)
      still_blocked = decoder.decode(8, Bytes[0x03, 0x00, 0x80]).should be_a(QPACK::BlockedSection)
      decoder.process_encoder_instructions(CAPACITY_4096).should be_empty
      decoder.process_encoder_instructions(INSERT_AB).should eq [bad, still_blocked]
      bad.error.should be_a(QPACK::DecompressionError)
      expect_raises(QPACK::DecompressionError, "static table index 99") { bad.wait }
      expect_raises(QPACK::DecompressionError, "static table index 99") { still_blocked.wait(DEADLINE) }
      decoder.blocked_stream_count.should eq 0
      expect_raises(QPACK::DecompressionError, "static table index 99") { decoder.process_encoder_instructions(INSERT_AB) }
      expect_raises(QPACK::DecompressionError, "static table index 99") { decoder.decode(12, Bytes[0, 0, 0xd1]) }
    end

    it "reports and acknowledges an unblocked section that is too large" do
      decoder = QPACK::Decoder.new(4096, 1, max_field_section_size: 33)
      blocked = decoder.decode(0, Bytes[0x02, 0x00, 0x80]).should be_a(QPACK::BlockedSection)
      decoder.process_encoder_instructions(CAPACITY_4096 + INSERT_AB).should eq [blocked]
      expect_raises(QPACK::FieldSectionTooLargeError) { blocked.wait }
      decoder.take_instructions.should eq Bytes[0x80]
    end

    it "allows exactly the announced number of blocked streams" do
      decoder = new_decoder(blocked: 2)
      section = Bytes[0x02, 0x00, 0x80]
      2.times { decoder.decode(0, section).should be_a(QPACK::BlockedSection) }
      decoder.decode(4, section).should be_a(QPACK::BlockedSection)
      decoder.blocked_stream_count.should eq 2
      expect_raises(QPACK::DecompressionError, "More than 2") { decoder.decode(8, section) }

      expect_raises(QPACK::DecompressionError, "More than 0") { new_decoder(blocked: 0).decode(0, section) }
    end
  end

  describe "#take_instructions" do
    it "never confirms an insertion twice" do
      # Like Chrome, our encoder treats an excessive increment as fatal.
      encoder, decoder = new_encoder, new_decoder
      first = encoder.encode(0, headers({"x-a", "1"}))
      second = encoder.encode(4, headers({"x-b", "2"}, {"x-c", "3"}))
      decoder.process_encoder_instructions(encoder.take_instructions)
      decoder.decode(0, first)
      # Acknowledges the first insertion, then the other two.
      decoder.take_instructions.should eq Bytes[0x80, 0x02]
      decoder.decode(4, second)
      decoder.take_instructions.should eq Bytes[0x84]
      decoder.take_instructions.should be_empty
    end

    it "omits increments that acknowledgments make redundant" do
      decoder = decoder_with_entries(2)
      decoder.decode(0, Bytes[0x03, 0x00, 0x80])
      decoder.decode(4, Bytes[0x02, 0x00, 0x80])
      decoder.take_instructions.should eq Bytes[0x80, 0x84]
      decoder.process_encoder_instructions(INSERT_AB)
      decoder.take_instructions.should eq Bytes[0x01]
    end

    it "generates nothing for sections without dynamic references" do
      decoder = new_decoder
      decoder.decode(0, Bytes[0, 0, 0xd1])
      decoder.take_instructions.should be_empty
    end
  end

  describe "#cancel_stream" do
    it "fails blocked sections and frees their slot" do
      decoder = new_decoder(blocked: 1)
      section = Bytes[0x02, 0x00, 0x80]
      blocked = Array.new(2) { decoder.decode(100, section).should be_a(QPACK::BlockedSection) }
      decoder.cancel_stream(100)
      blocked.each do |cancelled|
        cancelled.ready?.should be_true
        expect_raises(QPACK::StreamCancelledError, "Stream 100") { cancelled.wait }
      end
      decoder.take_instructions.should eq Bytes[0x7f, 0x25]
      decoder.decode(4, section).should be_a(QPACK::BlockedSection)
      decoder.process_encoder_instructions(CAPACITY_4096 + INSERT_AB).map(&.stream_id).should eq [4]
    end

    it "generates nothing without a dynamic table" do
      decoder = QPACK::Decoder.new
      decoder.cancel_stream(0)
      decoder.take_instructions.should be_empty
    end
  end

  describe "#close" do
    it "still decodes what needs no more instructions" do
      decoder = decoder_with_entries(1)
      decoder.take_instructions
      decoder.close
      decoder.decode(0, Bytes[0x02, 0x00, 0x80]).should eq headers({"a", "b"})
      decoder.decode(4, Bytes[0, 0, 0xd1]).should eq headers({":method", "GET"})
      # Nobody will read it.
      decoder.take_instructions.should be_empty
      expect_raises(QPACK::StreamCancelledError, "closed") { decoder.decode(8, Bytes[0x03, 0x00, 0x80]) }
    end

    it "wakes up waiting fibers and accepts no more instructions" do
      decoder = new_decoder
      blocked = decoder.decode(0, Bytes[0x02, 0x00, 0x80]).should be_a(QPACK::BlockedSection)
      result = Channel(Exception?).new
      spawn do
        blocked.wait(DEADLINE)
        result.send(nil)
      rescue error
        result.send(error)
      end
      Fiber.yield
      2.times { decoder.close }
      receive_from(result).should be_a(QPACK::StreamCancelledError)
      expect_raises(QPACK::StreamCancelledError, "closed") { decoder.decode(4, Bytes[0x02, 0x00, 0x80]) }
      decoder.blocked_stream_count.should eq 0
      expect_raises(QPACK::StreamCancelledError, "closed") { decoder.process_encoder_instructions(INSERT_AB) }
      decoder.cancel_stream(4)
      decoder.take_instructions.should be_empty
    end
  end

  describe "#process_encoder_instructions" do
    it "accepts instructions split anywhere" do
      encoder = new_encoder
      list = headers({"x-custom-name", "some value"}, {"user-agent", "zzz"}, {"x-custom-name", "other"})
      section = encoder.encode(0, list)
      instructions = encoder.take_instructions + Bytes[0x00]
      (0..instructions.size).each do |split|
        decoder = new_decoder
        decoder.process_encoder_instructions(instructions[0, split])
        decoder.process_encoder_instructions(instructions[split..])
        decoder.insert_count.should eq 4
        decoder.decode(0, section).should eq list
      end

      decoder = new_decoder
      instructions.each { |byte| decoder.process_encoder_instructions(Bytes[byte]) }
      decoder.decode(0, section).should eq list
    end

    it "rejects insertions while the capacity is zero" do
      expect_encoder_stream_error(new_decoder, INSERT_AB, "too long")
      expect_encoder_stream_error(new_decoder, Bytes[0xc0, 0x00], "exceeds the table capacity of 0")
    end

    it "accepts entries as large as the table but no larger" do
      decoder = new_decoder(64)
      decoder.process_encoder_instructions(Bytes[0x3f, 0x21])
      decoder.process_encoder_instructions(Bytes[0x41, 0x61, 0x1f] + Bytes.new(31, 0x62))
      decoder.insert_count.should eq 1
      expect_encoder_stream_error(decoder, Bytes[0x42, 0x61, 0x61, 0x1f] + Bytes.new(31, 0x62), "table capacity of 64")
    end

    it "rejects strings that cannot fit without waiting for them" do
      raw = new_decoder(64)
      raw.process_encoder_instructions(Bytes[0x3f, 0x21])
      expect_encoder_stream_error(raw, Bytes[0xc0, 0x21], "too long")
      huffman = new_decoder(64)
      huffman.process_encoder_instructions(Bytes[0x3f, 0x21])
      # 32 characters of up to 30 bits take at most 120 bytes.
      huffman.process_encoder_instructions(Bytes[0xc0, 0xf8])
      name = new_decoder(64)
      name.process_encoder_instructions(Bytes[0x3f, 0x21])
      expect_encoder_stream_error(name, Bytes[0x5f, 0x02], "too long")
    end

    it "buffers no more than one instruction" do
      decoder = new_decoder
      decoder.process_encoder_instructions(CAPACITY_4096)
      instruction = Bytes[0x41, 0x61, 0x7f, 0xe0, 0x1e] + Bytes.new(4063, 0x62)
      instruction.each { |byte| decoder.process_encoder_instructions(Bytes[byte]) }
      decoder.insert_count.should eq 1
      decoder.@encoder_stream.size.should eq 0
    end

    it "rejects invalid instructions" do
      {
        Bytes[0x3f, 0xe2, 0x1f]          => "exceeds the maximum of 4096",
        Bytes[0xff, 0x24, 0x00]          => "missing entry 99",
        Bytes[0x82, 0x00]                => "missing entry 2",
        Bytes[0x02]                      => "missing entry 2",
        Bytes[0xc0, 0x81, 0x00]          => "Huffman",
        Bytes[0x3f] + Bytes.new(9, 0xff) => "62 bits",
        Bytes[0x1f] + Bytes.new(9, 0x80) => "too long",
      }.each do |data, message|
        expect_encoder_stream_error(decoder_with_entries(2), data, message)
      end
    end

    it "rejects references to evicted entries" do
      decoder = new_decoder(68)
      decoder.process_encoder_instructions(Bytes[0x3f, 0x25])
      3.times { decoder.process_encoder_instructions(INSERT_AB) }
      expect_encoder_stream_error(decoder, Bytes[0x02], "missing entry 2")
    end

    it "accepts an entry derived from the one it evicts" do
      decoder = new_decoder(40)
      decoder.process_encoder_instructions(Bytes[0x3f, 0x09])
      decoder.process_encoder_instructions(INSERT_AB)
      decoder.process_encoder_instructions(Bytes[0x00])
      decoder.process_encoder_instructions(Bytes[0x80, 0x01, 0x63])
      decoder.decode(0, Bytes[0x02, 0x00, 0x80]).should eq headers({"a", "c"})
    end

    it "fails for good after an error" do
      decoder = new_decoder
      blocked = decoder.decode(0, Bytes[0x02, 0x00, 0x80]).should be_a(QPACK::BlockedSection)
      expect_encoder_stream_error(decoder, Bytes[0x02], "missing entry")
      expect_encoder_stream_error(decoder, CAPACITY_4096, "missing entry")
      expect_raises(QPACK::EncoderStreamError) { decoder.decode(4, Bytes[0, 0]) }
      expect_raises(QPACK::EncoderStreamError) { blocked.wait(DEADLINE) }
    end

    it "keeps no state for completed streams" do
      decoder = decoder_with_entries(1)
      1000_u64.times { |id| decoder.decode(id * 4, Bytes[0x02, 0x00, 0x80]) }
      decoder.@blocked.should be_empty
      decoder.blocked_stream_count.should eq 0
    end
  end
end
