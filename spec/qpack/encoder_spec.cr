require "../spec_helper"

private def expect_decoder_stream_error(message : String, & : ->) : Nil
  error = expect_raises(QPACK::DecoderStreamError, message) { yield }
  error.code.should eq 0x0202
end

describe QPACK::Encoder do
  describe "settings" do
    it "uses only the static table until SETTINGS arrive" do
      encoder = QPACK::Encoder.new
      dynamic?(encoder.encode(0, headers({":method", "GET"}, {"x-a", "1"}))).should be_false
      encoder.take_instructions.should be_empty

      encoder.apply_settings(4096, 100)
      dynamic?(encoder.encode(4, headers({"x-a", "1"}))).should be_true
      encoder.take_instructions.should_not be_empty
    end

    it "announces the capacity once, before the first insertion" do
      encoder = new_encoder
      encoder.encode(0, headers({":method", "GET"}))
      encoder.take_instructions.should be_empty
      encoder.encode(0, headers({"x-a", "1"}))
      # Set Dynamic Table Capacity 4096, Insert with Literal Name.
      encoder.take_instructions.should eq Bytes[0x3f, 0xe1, 0x1f, 0x43, 0x78, 0x2d, 0x61, 0x01, 0x31]
      encoder.encode(0, headers({"x-b", "1"}))
      encoder.take_instructions.should eq Bytes[0x43, 0x78, 0x2d, 0x62, 0x01, 0x31]
    end

    it "limits the table to its own capacity" do
      encoder = QPACK::Encoder.new(1_u64 << 40, 100, capacity: 100)
      encoder.encode(0, headers({"x-a", "1"}))
      encoder.take_instructions[0, 2].should eq Bytes[0x3f, 100 - 31]
      expect_raises(ArgumentError, "Capacity exceeds") { QPACK::Encoder.new(capacity: (1_u64 << 30) + 1) }
    end

    it "encodes the Required Insert Count relative to the peer's maximum capacity" do
      {4096_u64, 65_536_u64}.each do |maximum|
        encoder = QPACK::Encoder.new(maximum, 100, capacity: 256)
        decoder = QPACK::Decoder.new(maximum, 100)
        5000_u64.times do |index|
          list = headers({"x-k#{index}", "v"}, {"x-k#{index}", "v"})
          exchange(encoder, decoder, index * 4, list).should eq list
        end
        encoder.insert_count.should be > 2 * maximum // 32
      end
    end

    it "accepts the same settings again and rejects forbidden changes" do
      encoder = QPACK::Encoder.new(4096, 10)
      encoder.apply_settings(4096, 10)
      encoder.apply_settings(4096, 11)
      expect_decoder_stream_error("changed from 4096 to 0") { encoder.apply_settings(0, 11) }
      expect_decoder_stream_error("changed from 4096 to 8192") { encoder.apply_settings(8192, 11) }
      expect_decoder_stream_error("lowered from 11 to 10") { encoder.apply_settings(4096, 10) }
    end
  end

  describe "#encode" do
    it "uses the most compact static representation" do
      QPACK::Encoder.new.encode(0, headers({":method", "GET"}, {":path", "/index.html"}))
        .should eq "0000d15188".hexbytes + "60d5485f2bce9a68".hexbytes
      QPACK::Encoder.new(huffman: false).encode(0, headers({":path", "/index.html"}))
        .should eq "0000510b2f696e6465782e68746d6c".hexbytes
    end

    it "accepts any kind of header collection" do
      expected = "0000d1".hexbytes
      encoder = QPACK::Encoder.new
      encoder.encode(0, headers({":method", "GET"})).should eq expected
      encoder.encode(0, [{":method", "GET"}]).should eq expected
      encoder.encode(0, {":method" => "GET"}).should eq expected
      encoder.encode(0, HTTP::Headers{"Accept" => "*/*"}).should eq "0000dd".hexbytes
      encoder.encode(0, QPACK::Headers.new).should eq "0000".hexbytes
    end

    it "converts ASCII letters in names to lowercase and nothing else" do
      name = String.new(Bytes[0x58, 0xff, 0x5a, 0x40, 0x5b])
      section = QPACK::Encoder.new(huffman: false).encode(0, headers({name, "ABC"}))
      new_decoder.decode(0, section).should eq headers({String.new(Bytes[0x78, 0xff, 0x7a, 0x40, 0x5b]), "ABC"})
    end

    it "refers to an entry instead of repeating a field" do
      encoder, decoder = new_encoder, new_decoder
      list = headers({"x-long-header-name", "with a rather long value"})
      exchange(encoder, decoder, 0, list).should eq list
      section = encoder.encode(4, list)
      section.should eq Bytes[0x02, 0x00, 0x80]
      encoder.take_instructions.should be_empty
      decoder.decode(4, section).should eq list
    end

    it "inserts just the name if values keep changing" do
      encoder, decoder = new_encoder(128), new_decoder(128)
      20_u64.times do |index|
        list = headers({"x-request-id", "#{index}" * 30})
        exchange(encoder, decoder, index * 4, list).should eq list
      end
      # Literal with a reference to the name; the value has 60 digits of 5 bits.
      encoder.encode(80, headers({"x-request-id", "21" * 30})).size.should eq 2 + 1 + 1 + 38
    end
  end

  describe "sensitive fields" do
    it "never indexes flagged fields, and sets the N bit" do
      encoder, decoder = new_encoder, new_decoder
      list = QPACK::Headers.new
        .add("x-key", "secret", never_index: true)
        .add(":path", "/", never_index: true)
        .add(":method", "GET")
      3_u64.times do |index|
        section = encoder.encode(index * 4, list)
        decoder.process_encoder_instructions(encoder.take_instructions)
        decoder.decode(index * 4, section).should eq list
        String.new(encoder.take_instructions).should_not contain "secret"
      end
      # At most the name may have been inserted.
      decoder.@table.@entries.each(&.should(eq({"x-key", ""})))
    end

    it "keeps the flag when a proxy re-encodes a field" do
      received = new_decoder.decode(0, "0000316101".hexbytes + "62".hexbytes).should be_a(QPACK::Headers)
      QPACK::Encoder.new.encode(0, received).should eq "0000316101".hexbytes + "62".hexbytes
    end

    it "treats credentials and short cookies as sensitive" do
      encoder = new_encoder
      {"authorization", "Proxy-Authorization"}.each do |name|
        encoder.encode(0, headers({name, "Basic " + "x" * 50}))
      end
      encoder.encode(0, headers({"cookie", "1" * 19}, {"set-cookie", "1" * 19}))
      encoder.insert_count.should eq 0
      decoded = new_decoder.decode(0, encoder.encode(0, headers({"cookie", "a"}))).should be_a(QPACK::Headers)
      decoded.each_field(&.never_index?.should(be_true))

      encoder.encode(0, headers({"cookie", "1" * 20}))
      encoder.insert_count.should eq 1
    end

    it "accepts other names regardless of case or collection type" do
      [Set{"X-Api-Key"}, ["X-Api-Key"], {"X-Api-Key"}, ["X-Api-Key"].each].each do |names|
        encoder = QPACK::Encoder.new(4096, 100, never_index: names)
        encoder.encode(0, headers({"X-Api-Key", "secret"}))
        encoder.insert_count.should eq 0
        encoder.encode(4, headers({"x-api-key", "secret"}))
        String.new(encoder.take_instructions).should_not contain "secret"
        encoder.encode(8, headers({"authorization", "k"}))
        encoder.insert_count.should be >= 1
      end
    end
  end

  describe "blocked streams" do
    it "puts no more streams at risk than allowed" do
      encoder = new_encoder(blocked: 2)
      dynamic?(encoder.encode(0, headers({"x-a", "1"}))).should be_true
      dynamic?(encoder.encode(4, headers({"x-a", "1"}))).should be_true
      encoder.blocked_stream_count.should eq 2
      dynamic?(encoder.encode(8, headers({"x-a", "1"}))).should be_false
      # A stream that is at risk anyway may use more entries.
      dynamic?(encoder.encode(4, headers({"x-b", "1"}))).should be_true
      encoder.blocked_stream_count.should eq 2
    end

    it "uses only acknowledged entries if blocking is not allowed" do
      encoder, decoder = new_encoder(blocked: 0), new_decoder(blocked: 0)
      list = headers({"x-a", "1"})
      # Inserting costs extra here, so the encoder waits for a repetition.
      encoder.encode(0, list)
      encoder.take_instructions.should be_empty
      section = encoder.encode(4, list)
      dynamic?(section).should be_false
      # The decoder accepts it before the insertion arrives.
      decoder.decode(4, section).should eq list

      decoder.process_encoder_instructions(encoder.take_instructions)
      dynamic?(encoder.encode(8, list)).should be_false
      encoder.process_decoder_instructions(decoder.take_instructions)
      section = encoder.encode(12, list)
      dynamic?(section).should be_true
      decoder.decode(12, section).should eq list
    end

    it "keeps using an old entry until its duplicate is acknowledged" do
      encoder, decoder = new_encoder(544, 0), new_decoder(544, 0) # room for 16 entries of 34 bytes
      ("a".."m").each do |name|
        2.times { encoder.encode(0, headers({name, "v"})) }
      end
      deliver = -> do
        decoder.process_encoder_instructions(encoder.take_instructions)
        encoder.process_decoder_instructions(decoder.take_instructions)
      end
      deliver.call
      section = encoder.encode(0, headers({"a", "v"}))
      encoder.insert_count.should eq 14
      dynamic?(section).should be_true
      # The duplicate is found first, but still cannot be used.
      dynamic?(encoder.encode(4, headers({"a", "v"}))).should be_true
      encoder.insert_count.should eq 14
      decoder.decode(0, section).should eq headers({"a", "v"})
      deliver.call
      encoder.known_received_count.should eq 14
    end

    it "considers a stream at risk until all its sections are acknowledged" do
      encoder = new_encoder(blocked: 1)
      encoder.encode(0, headers({"x-a", "1"}))
      encoder.encode(0, headers({"x-b", "2"}))
      encoder.process_decoder_instructions(Bytes[0x80])
      encoder.blocked_stream_count.should eq 1
      dynamic?(encoder.encode(4, headers({"x-b", "2"}))).should be_false
      encoder.process_decoder_instructions(Bytes[0x80])
      encoder.blocked_stream_count.should eq 0
      encoder.outstanding_section_count.should eq 0
    end

    it "releases streams once their insertions are confirmed" do
      encoder = new_encoder(blocked: 1)
      encoder.encode(0, headers({"x-a", "1"}, {"x-b", "2"}))
      encoder.process_decoder_instructions(Bytes[0x01])
      encoder.blocked_stream_count.should eq 1
      encoder.process_decoder_instructions(Bytes[0x01])
      encoder.known_received_count.should eq 2
      encoder.blocked_stream_count.should eq 0
      encoder.outstanding_section_count.should eq 1
      dynamic?(encoder.encode(4, headers({"x-c", "3"}))).should be_true
    end

    it "considers a stream at risk until its most demanding section can be decoded" do
      encoder = new_encoder(blocked: 1)
      encoder.encode(0, headers({"x-a", "1"}, {"x-b", "2"}))
      encoder.encode(0, headers({"x-a", "1"}))
      encoder.process_decoder_instructions(Bytes[0x01])
      encoder.blocked_stream_count.should eq 1
      encoder.process_decoder_instructions(Bytes[0x01])
      encoder.blocked_stream_count.should eq 0
    end

    it "releases streams that the peer cancelled" do
      encoder = new_encoder(blocked: 1)
      2.times { encoder.encode(0, headers({"x-a", "1"})) }
      encoder.process_decoder_instructions(Bytes[0x40])
      encoder.blocked_stream_count.should eq 0
      encoder.outstanding_section_count.should eq 0
      # Cancelling a stream confirms no insertion.
      encoder.known_received_count.should eq 0
    end
  end

  describe "eviction" do
    # Entries have 36 bytes, so three of them fit.
    it "waits for insertions to be acknowledged even if nothing refers to them" do
      encoder, decoder = new_encoder(128), new_decoder(128)
      instructions = [] of Bytes
      9_u64.times do |index|
        2.times { encoder.encode(index * 4, headers({"x-u", "#{index}"})) }
        instructions << encoder.take_instructions
        encoder.process_decoder_instructions(Bytes[0x40_u8 + index.to_u8 * 4]) # reset by the client
      end
      encoder.insert_count.should eq 3
      section = encoder.encode(36, headers({"x-u", "9"}))
      instructions.each { |data| decoder.process_encoder_instructions(data) }
      decoder.decode(36, section).should eq headers({"x-u", "9"})
    end

    it "waits for sections that refer to an entry" do
      encoder, decoder = new_encoder(128), new_decoder(128)
      section = encoder.encode(0, headers({"x-u", "0"}))
      8_u64.times do |index|
        2.times { encoder.encode(index * 4 + 4, headers({"x-u", "#{index}"})) }
        decoder.process_encoder_instructions(encoder.take_instructions)
        encoder.process_decoder_instructions(decoder.take_instructions)
      end
      encoder.insert_count.should eq 3
      decoder.decode(0, section).should eq headers({"x-u", "0"})
    end

    it "resumes after a cancellation" do
      encoder, decoder = new_encoder(128), new_decoder(128)
      3_u64.times { |index| encoder.encode(0, headers({"x-u", "#{index}"})) }
      decoder.process_encoder_instructions(encoder.take_instructions)
      encoder.process_decoder_instructions(decoder.take_instructions)
      2.times { encoder.encode(4, headers({"x-u", "3"})) }
      encoder.insert_count.should eq 3
      encoder.process_decoder_instructions(Bytes[0x40])
      encoder.encode(4, headers({"x-u", "3"}))
      encoder.insert_count.should eq 4
    end

    it "does not evict what the same section refers to" do
      encoder, decoder = new_encoder(128), new_decoder(128)
      list = headers(*{ {"x-u", "0"}, {"x-u", "1"}, {"x-u", "2"} })
      exchange(encoder, decoder, 0, list)
      list.add("x-u", "3").add("x-u", "4").add("x-u", "3").add("x-u", "4")
      exchange(encoder, decoder, 4, list).should eq list
      exchange(encoder, decoder, 8, list).should eq list
    end

    it "does not evict an acknowledged entry that the same section refers to" do
      encoder, decoder = new_encoder(128), new_decoder(128)
      small = {"x-u", "0"}
      large = {"user-agent", "v" * 58} # 100 bytes, so it only fits alone
      exchange(encoder, decoder, 0, headers(small))
      exchange(encoder, decoder, 4, headers(large)) # is worth an insertion next time
      exchange(encoder, decoder, 8, headers(small, large)).should eq headers(small, large)
      encoder.insert_count.should eq 1
      exchange(encoder, decoder, 12, headers(large)).should eq headers(large)
      encoder.insert_count.should eq 2
    end

    it "keeps replacing entries while requests overlap and share a header" do
      # Without draining, the shared header would pin the table forever.
      encoder, decoder = new_encoder, new_decoder
      acknowledgments = Deque(Bytes).new
      last_size = 0
      5000_u64.times do |index|
        list = headers({"x-const", "constant-value"}, {"x-session", "session-#{index // 500}-#{"a" * 32}"}, {"x-req", "r#{index // 2}"})
        section = encoder.encode(index * 4, list)
        instructions = encoder.take_instructions
        last_size = section.size + instructions.size
        decoder.process_encoder_instructions(instructions)
        decoder.decode(index * 4, section).should eq list
        acknowledgments << decoder.take_instructions
        encoder.process_decoder_instructions(acknowledgments.shift) if acknowledgments.size > 2
      end
      encoder.insert_count.should be > 1000
      last_size.should be < 20
    end
  end

  describe "a peer that never acknowledges sections" do
    it "gets literals after a fixed number of sections" do
      encoder = new_encoder
      list = headers({"x-a", "1"})
      encoder.encode(0, list)
      encoder.process_decoder_instructions(Bytes[0x01])
      5000_u64.times { |index| encoder.encode(index * 4, list) }
      encoder.outstanding_section_count.should eq QPACK::SectionTracker::MAX_OUTSTANDING_SECTIONS
      dynamic?(encoder.encode(0, list)).should be_false
      encoder.process_decoder_instructions(Bytes[0x40])
      dynamic?(encoder.encode(0, list)).should be_true
    end
  end

  describe "#process_decoder_instructions" do
    it "accepts instructions split anywhere" do
      # Section Acknowledgment 1000, Insert Count Increment 70, Stream Cancellation 1000
      data = Bytes[0xff, 0xe9, 0x06, 0x3f, 0x07, 0x7f, 0xa9, 0x07]
      (0..data.size).each do |split|
        encoder = new_encoder
        2.times { encoder.encode(1000, headers({"x-a", "1"})) }
        70.times { |index| encoder.encode(0, headers({"x-#{index}", "1"})) }
        encoder.process_decoder_instructions(data[0, split])
        encoder.process_decoder_instructions(data[split..])
        encoder.known_received_count.should eq 71
        encoder.outstanding_section_count.should eq 70
      end
    end

    it "rejects acknowledgments of sections that do not exist" do
      encoder = new_encoder
      expect_decoder_stream_error("stream 4, which has no outstanding section") do
        encoder.process_decoder_instructions(Bytes[0x84])
      end

      encoder = new_encoder
      encoder.encode(4, headers({"x-a", "1"}))
      encoder.encode(4, headers({":method", "GET"}))
      expect_decoder_stream_error("no outstanding section") { encoder.process_decoder_instructions(Bytes[0x84, 0x84]) }
    end

    it "rejects increments of zero or beyond what was sent" do
      expect_decoder_stream_error("of zero") { new_encoder.process_decoder_instructions(Bytes[0x00]) }

      encoder = new_encoder
      encoder.encode(0, headers({"x-a", "1"}, {"x-b", "2"}))
      encoder.process_decoder_instructions(Bytes[0x01])
      expect_decoder_stream_error("exceeds the number of insertions") { encoder.process_decoder_instructions(Bytes[0x02]) }
    end

    it "ignores cancellations of unknown streams" do
      encoder = new_encoder
      encoder.process_decoder_instructions(Bytes[0x44])
      encoder.outstanding_section_count.should eq 0
    end

    it "rejects oversized integers, and everything after an error" do
      encoder = new_encoder
      expect_decoder_stream_error("62 bits") { encoder.process_decoder_instructions(Bytes.new(10, 0xff)) }
      expect_decoder_stream_error("62 bits") { encoder.process_decoder_instructions(Bytes[0x44]) }
    end
  end

  describe "#cancel_stream" do
    it "releases sections only if they were never sent" do
      encoder = new_encoder
      encoder.encode(0, headers({"x-a", "1"}))
      encoder.cancel_stream(0, sent: true)
      encoder.outstanding_section_count.should eq 1
      # The peer had processed the section before it learned of the reset.
      encoder.process_decoder_instructions(Bytes[0x80])

      encoder.encode(4, headers({"x-b", "1"}))
      encoder.cancel_stream(4, sent: false)
      encoder.outstanding_section_count.should eq 0
      encoder.blocked_stream_count.should eq 0
    end
  end
end
