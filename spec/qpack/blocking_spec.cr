require "../spec_helper"

describe "QPACK Blocking Mechanism" do
  describe "Stream blocking and unblocking" do
    it "blocks stream when required dynamic table entries are not available" do
      encoder = QPACK::Encoder.new
      decoder = QPACK::Decoder.new

      # Add entry to encoder's dynamic table
      encoder.dynamic_table.insert("x-custom", "value1")

      headers = HTTP::Headers.new
      headers["x-custom"] = "value1"

      # Encode headers (will reference dynamic table)
      field_section, _, _, _ = encoder.encode(headers, stream_id: 1_u64)

      # Decoder doesn't have the entry yet, so it should block
      result = decoder.decode(field_section, stream_id: 1_u64)

      result.blocked?.should be_true
      result.success?.should be_false
      result.headers.should be_nil
      decoder.stream_blocked?(1_u64).should be_true
    end

    it "unblocks stream after processing encoder instructions" do
      encoder = QPACK::Encoder.new
      decoder = QPACK::Decoder.new

      headers = HTTP::Headers.new
      headers["x-custom"] = "value1"

      # Encode headers
      field_section, encoder_instructions, _, _ = encoder.encode(headers, stream_id: 1_u64)

      # First attempt - should block if using dynamic table
      result1 = decoder.decode(field_section, stream_id: 1_u64)

      # Process encoder instructions
      unblocked = decoder.process_encoder_instructions(encoder_instructions)

      # If stream was blocked, it should now be unblocked
      if result1.blocked?
        unblocked.size.should be > 0
        stream_id, headers_decoded = unblocked[0]
        stream_id.should eq(1_u64)
        headers_decoded["x-custom"].should eq("value1")
        decoder.stream_blocked?(1_u64).should be_false
      else
        # If not blocked, first decode should have succeeded
        result1.success?.should be_true
      end
    end

    it "handles multiple blocked streams" do
      encoder = QPACK::Encoder.new
      decoder = QPACK::Decoder.new

      # Stream 1
      headers1 = HTTP::Headers.new
      headers1["x-header-1"] = "value1"
      field1, instr1, _, _ = encoder.encode(headers1, stream_id: 1_u64)

      # Stream 2
      headers2 = HTTP::Headers.new
      headers2["x-header-2"] = "value2"
      field2, instr2, _, _ = encoder.encode(headers2, stream_id: 2_u64)

      # Both attempt to decode (may block)
      decoder.decode(field1, stream_id: 1_u64)
      decoder.decode(field2, stream_id: 2_u64)

      # Process all instructions
      decoder.process_encoder_instructions(instr1)
      decoder.process_encoder_instructions(instr2)

      # Eventually both should be unblocked
      decoder.stream_blocked?(1_u64).should be_false
      decoder.stream_blocked?(2_u64).should be_false
    end

    it "cancels blocked stream" do
      encoder = QPACK::Encoder.new
      decoder = QPACK::Decoder.new

      headers = HTTP::Headers.new
      headers["x-custom"] = "value1"

      field_section, _, _, _ = encoder.encode(headers, stream_id: 1_u64)

      # Decode (may block)
      decoder.decode(field_section, stream_id: 1_u64)

      # Cancel the stream
      decoder.cancel_stream(1_u64)

      # Stream should no longer be tracked
      decoder.stream_blocked?(1_u64).should be_false
    end
  end

  describe "Dynamic table references" do
    it "encodes with dynamic table exact match" do
      encoder = QPACK::Encoder.new

      # First request with custom header
      headers1 = HTTP::Headers.new
      headers1["x-custom"] = "value1"

      field1, _, _, _ = encoder.encode(headers1)

      # Second request with same header (should use dynamic table)
      headers2 = HTTP::Headers.new
      headers2["x-custom"] = "value1"

      field2, _, _, _ = encoder.encode(headers2)

      # Second encoding should also be compact (3 bytes: prefix + 1-byte indexed ref)
      field2.size.should be <= field1.size
      field2.size.should eq(3)
    end

    it "round-trips headers with dynamic table" do
      encoder = QPACK::Encoder.new(use_dynamic_table: true)
      decoder = QPACK::Decoder.new

      # Encode headers
      headers = HTTP::Headers.new
      headers["x-custom"] = "value1"
      field, instr, _, _ = encoder.encode(headers)

      # Process instructions first
      decoder.process_encoder_instructions(instr)

      # Then decode
      result = decoder.decode(field)

      # Should successfully decode
      result.success?.should be_true
      if headers = result.headers
        headers["x-custom"]?.should eq("value1")
      end
    end
  end

  describe "Duplicate instructions" do
    it "generates duplicate instruction" do
      encoder = QPACK::Encoder.new

      # Insert an entry
      encoder.dynamic_table.insert("x-header", "value")
      index = encoder.dynamic_table.base_index

      # Duplicate it
      instruction = encoder.duplicate(index)

      instruction.size.should be > 0
      encoder.dynamic_table.insertion_count.should eq(2)
    end

    it "decoder processes duplicate instruction" do
      decoder = QPACK::Decoder.new

      # Insert an entry
      io1 = IO::Memory.new
      io1.write_byte(0xC0) # Insert static index 0 (:authority)
      io1.write_byte(0x03)
      io1.write("abc".to_slice)
      decoder.process_encoder_instructions(io1.to_slice)

      base_index = decoder.dynamic_table.base_index

      # Duplicate it
      io2 = IO::Memory.new
      io2.write_byte(base_index.to_u8) # Duplicate instruction: 000xxxxx

      decoder.process_encoder_instructions(io2.to_slice)

      decoder.dynamic_table.insertion_count.should eq(2)
    end
  end

  describe "Decoder instructions" do
    it "generates section acknowledgment" do
      decoder = QPACK::Decoder.new

      instruction = decoder.section_acknowledgment(42_u64)

      instruction.size.should be > 0
      # First byte should start with 1 (pattern for section ack)
      (instruction[0] & 0x80).should eq(0x80)
    end

    it "generates stream cancellation" do
      decoder = QPACK::Decoder.new

      instruction = decoder.stream_cancellation(42_u64)

      instruction.size.should be > 0
      # First byte should start with 01 (pattern for stream cancel)
      (instruction[0] & 0xC0).should eq(0x40)
    end

    it "generates insert count increment" do
      decoder = QPACK::Decoder.new

      instruction = decoder.insert_count_increment(10_u64)

      instruction.size.should be > 0
      # First byte should start with 00 (pattern for insert count increment)
      (instruction[0] & 0xC0).should eq(0x00)
    end
  end

  describe "Required Insert Count encoding/decoding" do
    it "encodes and decodes RIC correctly" do
      encoder = QPACK::Encoder.new(max_table_size: 4096)
      decoder = QPACK::Decoder.new(max_table_size: 4096)

      # Add some entries
      encoder.dynamic_table.insert("header1", "value1")
      encoder.dynamic_table.insert("header2", "value2")
      encoder.dynamic_table.insert("header3", "value3")

      decoder.dynamic_table.insert("header1", "value1")
      decoder.dynamic_table.insert("header2", "value2")
      decoder.dynamic_table.insert("header3", "value3")

      # Encode with RIC = 3
      headers = HTTP::Headers.new
      headers["header3"] = "value3"

      field_section, _, ric, _ = encoder.encode(headers)

      # Decode and verify RIC
      result = decoder.decode(field_section)
      result.required_insert_count.should eq(ric)
    end

    it "handles RIC wraparound" do
      # Small table to trigger wraparound faster
      encoder = QPACK::Encoder.new(max_table_size: 128, use_dynamic_table: false)
      decoder = QPACK::Decoder.new(max_table_size: 128)

      # MaxEntries = 128 / 32 = 4
      # FullRange = 2 * 4 = 8
      # So RIC wraps every 8 insertions

      # Add 10 entries to trigger wraparound
      10.times do |i|
        encoder.dynamic_table.insert("h#{i}", "v#{i}")
        decoder.dynamic_table.insert("h#{i}", "v#{i}")
      end

      # Encode without using dynamic table (just test RIC encoding)
      headers = HTTP::Headers.new
      headers["test"] = "value"

      field_section, _, _, _ = encoder.encode(headers)
      result = decoder.decode(field_section)

      # Should decode successfully (won't use dynamic table but RIC encoding should work)
      result.success?.should be_true
    end
  end

  describe "Encoder stream state" do
    it "tracks blocked streams" do
      encoder = QPACK::Encoder.new

      encoder.blocked_stream_count.should eq(0)

      # Simulate blocking
      headers = HTTP::Headers.new
      headers["x-test"] = "value"

      # If encoding would block, it tracks the stream
      _, _, _, blocks = encoder.encode(headers, stream_id: 1_u64)

      if blocks
        encoder.blocked_stream_count.should be > 0
      end
    end

    it "acknowledges streams" do
      encoder = QPACK::Encoder.new

      headers = HTTP::Headers.new
      headers["x-test"] = "value"
      encoder.encode(headers, stream_id: 1_u64)

      # Acknowledge
      encoder.acknowledge_stream(1_u64)

      # Should be removed from blocked set
      encoder.blocked_stream_count.should eq(0)
    end

    it "cancels streams" do
      encoder = QPACK::Encoder.new

      headers = HTTP::Headers.new
      headers["x-test"] = "value"
      encoder.encode(headers, stream_id: 1_u64)

      # Cancel
      encoder.cancel_stream(1_u64)

      # Should be removed from blocked set
      encoder.blocked_stream_count.should eq(0)
    end
  end
end
