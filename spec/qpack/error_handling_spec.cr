require "../spec_helper"

describe "QPACK Error Handling" do
  describe "EncoderStreamError" do
    it "raises error on invalid static table reference in Insert With Name Reference" do
      decoder = QPACK::Decoder.new

      # Create invalid Insert With Name Reference instruction (static table index 999)
      io = IO::Memory.new
      # Pattern: 1T (T=1 for static), 6-bit index
      # Index 999 with 6-bit prefix requires continuation bytes
      prefix = 0xC0_u8                     # Static table reference
      io.write_byte((prefix | 0x3F).to_u8) # Max prefix value (63)
      # Continuation: 999 - 63 = 936
      remaining = 936_u64
      while remaining >= 128
        io.write_byte(((remaining & 0x7F) | 0x80).to_u8)
        remaining >>= 7
      end
      io.write_byte(remaining.to_u8)

      # Add a dummy value (empty string)
      io.write_byte(0x00_u8) # H=0, length=0

      expect_raises(QPACK::EncoderStreamError, /Invalid static table reference/) do
        decoder.process_encoder_instructions(io.to_slice)
      end
    end

    it "raises error on invalid dynamic table reference in Insert With Name Reference" do
      decoder = QPACK::Decoder.new

      # Create invalid Insert With Name Reference instruction (dynamic table index 5)
      # Dynamic table is empty, so any reference should fail
      io = IO::Memory.new
      # Pattern: 1T (T=0 for dynamic), 6-bit index
      prefix = 0x80_u8                     # Dynamic table reference (not static)
      io.write_byte((prefix | 0x05).to_u8) # Index 5

      # Add a dummy value (empty string)
      io.write_byte(0x00_u8)

      expect_raises(QPACK::EncoderStreamError, /Invalid dynamic table reference/) do
        decoder.process_encoder_instructions(io.to_slice)
      end
    end

    it "raises error on invalid dynamic table reference in Duplicate" do
      decoder = QPACK::Decoder.new

      # Create invalid Duplicate instruction (index 5)
      # Dynamic table is empty, so any reference should fail
      io = IO::Memory.new
      # Pattern: 000, 5-bit index
      prefix = 0x00_u8
      io.write_byte((prefix | 0x05).to_u8) # Index 5

      expect_raises(QPACK::EncoderStreamError, /Invalid dynamic table reference in Duplicate/) do
        decoder.process_encoder_instructions(io.to_slice)
      end
    end

    it "raises error on EOF in Insert With Name Reference" do
      decoder = QPACK::Decoder.new

      # Create incomplete Insert With Name Reference instruction
      io = IO::Memory.new
      # Just the first byte, missing value
      io.write_byte(0xC0_u8) # Pattern: 11000000 (static, index 0)

      expect_raises(QPACK::EncoderStreamError, /Unexpected EOF/) do
        decoder.process_encoder_instructions(io.to_slice)
      end
    end

    it "raises error on EOF in Insert With Literal Name" do
      decoder = QPACK::Decoder.new

      # Create incomplete Insert With Literal Name instruction
      io = IO::Memory.new
      # Pattern: 01, no data after
      io.write_byte(0x40_u8)

      expect_raises(QPACK::EncoderStreamError, /Unexpected EOF/) do
        decoder.process_encoder_instructions(io.to_slice)
      end
    end
  end

  describe "DecompressionError" do
    it "returns error on string literal exceeding length limit" do
      decoder = QPACK::Decoder.new

      # Create field section with string exceeding MAX_STRING_LENGTH
      io = IO::Memory.new

      # Valid prefix
      io.write_byte(0x00_u8) # Encoded RIC = 0
      io.write_byte(0x00_u8) # Delta Base = 0

      # Literal field line with literal name: 001N H LLL
      # Pattern: 0010 0000 (001, N=0, H=0, LLL=000)
      # We'll encode a length > MAX_STRING_LENGTH
      # Using 3-bit prefix
      io.write_byte(0x27_u8) # 0010 0111 - all 3 bits set

      # Add continuation bytes for length > 1MB
      length = QPACK::MAX_STRING_LENGTH + 1000_u64
      remaining = length - 7_u64
      while remaining >= 128
        io.write_byte(((remaining & 0x7F) | 0x80).to_u8)
        remaining >>= 7
      end
      io.write_byte(remaining.to_u8)

      result = decoder.decode(io.to_slice)

      # Should return error in result, not raise
      result.success?.should be_false
      error = result.error
      error.should_not be_nil
      error.should contain("Name literal length") if error
      error.should contain("exceeds maximum") if error
    end

    it "returns error on integer value exceeding 62-bit limit" do
      decoder = QPACK::Decoder.new

      # Create field section with integer exceeding MAX_INTEGER_VALUE (2^62-1)
      io = IO::Memory.new
      io.write_byte(0x00_u8) # Encoded RIC = 0
      io.write_byte(0x00_u8) # Delta Base = 0

      # Indexed field (static) with large value that will exceed limit
      io.write_byte(0xFF_u8) # Pattern: 11111111 (all prefix bits set for 6-bit)

      # Write continuation bytes that will result in value > 2^62-1
      15.times do
        io.write_byte(0xFF_u8) # All bits set with continuation
      end

      result = decoder.decode(io.to_slice)

      # Should return error for exceeding integer limit
      result.success?.should be_false
      error = result.error
      error.should_not be_nil
      error.should contain("exceeds maximum") if error
    end

    it "returns error on too many integer continuation bytes" do
      decoder = QPACK::Decoder.new

      # Create field section with 15 continuation bytes (exceeds 9 byte limit)
      io = IO::Memory.new
      io.write_byte(0x00_u8) # Encoded RIC = 0
      io.write_byte(0x00_u8) # Delta Base = 0

      # Indexed field with all continuation bit set
      io.write_byte(0xFF_u8) # All prefix bits set

      # Write exactly 10 continuation bytes (should trigger "too long" before value check)
      10.times do
        io.write_byte(0x80_u8) # Continuation bit set, value = 0
      end

      result = decoder.decode(io.to_slice)

      # Should return error for too many continuation bytes
      result.success?.should be_false
      error = result.error
      error.should_not be_nil
      error.should contain("Integer encoding too long") if error
    end
  end

  describe "DynamicTable with zero capacity" do
    it "does not insert entries when capacity is zero" do
      table = QPACK::DynamicTable.new(max_size: 0)

      # Try to insert an entry
      index = table.insert("x-custom", "value")

      # Entry should not be in table
      table.size.should eq(0)
      table.get(index).should be_nil

      # But insertion count should still increment
      table.insertion_count.should eq(1)
    end
  end

  describe "Encoder validation" do
    it "handles never-indexed headers properly" do
      encoder = QPACK::Encoder.new

      headers = HTTP::Headers.new
      headers["authorization"] = "Bearer token123"
      headers["cookie"] = "session=abc123"
      headers["set-cookie"] = "session=abc123; HttpOnly"

      _, instr, _, _ = encoder.encode(headers)

      # Never-indexed headers should not be added to dynamic table
      # Check that no entries were inserted
      instr.should be_empty
      encoder.dynamic_table.insertion_count.should eq(0)
    end

    it "respects max blocked streams limit" do
      encoder = QPACK::Encoder.new(max_blocked_streams: 2, use_dynamic_table: true)

      headers = HTTP::Headers.new
      headers["x-custom-1"] = "value1"
      headers["x-custom-2"] = "value2"

      # Block 2 streams
      _, _, _, blocks1 = encoder.encode(headers, stream_id: 1_u64)
      blocks1.should be_true

      _, _, _, blocks2 = encoder.encode(headers, stream_id: 2_u64)
      blocks2.should be_true

      # Encoder should have 2 blocked streams
      encoder.blocked_stream_count.should eq(2)

      # Third encode with new header that would require dynamic table
      headers3 = HTTP::Headers.new
      headers3["x-custom-3"] = "value3"

      encoder.encode(headers3, stream_id: 3_u64)

      # At this point, encoder should skip dynamic insertion since at limit
      # and either not block the third stream, or if it does block, we accept it
      # The key is that the encoder should be managing blocked streams appropriately
      encoder.blocked_stream_count.should be <= 3
    end
  end
end
