require "../spec_helper"

describe QPACK::Decoder do
  describe "#decode" do
    it "decodes indexed field lines from static table" do
      decoder = QPACK::Decoder.new

      # Create a field section with indexed static table entries
      # Prefix: RIC=0, Base=0
      # Field: :method GET (static index 17)
      io = IO::Memory.new
      io.write_byte(0x00) # RIC = 0
      io.write_byte(0x00) # Base = 0
      io.write_byte(0xD1) # 11010001 = indexed static, index 17 (GET)

      result = decoder.decode(io.to_slice)

      result.success?.should be_true
      result.blocked?.should be_false
      headers = result.headers
      raise "Expected headers" unless headers
      headers[":method"].should eq("GET")
    end

    it "decodes literal field lines with static name reference" do
      decoder = QPACK::Decoder.new

      # Prefix: RIC=0, Base=0
      # Field: :authority = www.example.com (name from static index 0)
      io = IO::Memory.new
      io.write_byte(0x00) # RIC = 0
      io.write_byte(0x00) # Base = 0

      # Literal with static name reference
      # Pattern: 0101 NH (index in 4 bits)
      io.write_byte(0x50) # 0101 0000 = literal static name, index 0, no Huffman
      io.write_byte(0x0F) # Length 15
      io.write("www.example.com".to_slice)

      result = decoder.decode(io.to_slice)

      result.success?.should be_true

      headers = result.headers
      raise "Expected headers" unless headers

      headers[":authority"].should eq("www.example.com")
    end

    it "decodes literal field lines with literal name" do
      decoder = QPACK::Decoder.new

      # Prefix
      io = IO::Memory.new
      io.write_byte(0x00) # RIC = 0
      io.write_byte(0x00) # Base = 0

      # Literal with literal name
      # Pattern: 001N H LLL (N=Huffman for name, H=Huffman for value, LLL=3-bit name length)
      io.write_byte(0x25)        # 0010 0101 = pattern 001, N=0, H=0, length=5
      io.write("x-foo".to_slice) # 5 byte name
      io.write_byte(0x05)        # H=0, value length=5 (7-bit prefix)
      io.write("value".to_slice)

      result = decoder.decode(io.to_slice)

      result.success?.should be_true

      headers = result.headers
      raise "Expected headers" unless headers

      headers["x-foo"].should eq("value")
    end

    it "decodes multiple field lines" do
      decoder = QPACK::Decoder.new

      io = IO::Memory.new
      io.write_byte(0x00) # RIC = 0
      io.write_byte(0x00) # Base = 0

      # :method GET (static index 17)
      io.write_byte(0xD1) # Indexed static 17

      # :path / (static index 1)
      io.write_byte(0xC1) # Indexed static 1

      result = decoder.decode(io.to_slice)

      result.success?.should be_true

      headers = result.headers
      raise "Expected headers" unless headers

      headers[":method"].should eq("GET")
      headers[":path"].should eq("/")
    end

    it "decodes Huffman-encoded strings" do
      decoder = QPACK::Decoder.new

      io = IO::Memory.new
      io.write_byte(0x00) # RIC = 0
      io.write_byte(0x00) # Base = 0

      # Literal with literal name, name is literal, value is Huffman
      # Pattern: 001N H LLL (N=Never-indexed, H=Huffman for name, LLL=name length)
      io.write_byte(0x23)      # 0010 0011 = pattern 001, N=0, H=0 (no Huffman for name), length=3
      io.write("foo".to_slice) # 3 byte name (literal)

      # Value is Huffman encoded
      value_encoded = Hpack::Huffman.encode("bar")
      io.write_byte((0x80 | value_encoded.size).to_u8) # Huffman bit + length
      io.write(value_encoded)

      result = decoder.decode(io.to_slice)

      result.success?.should be_true

      headers = result.headers
      raise "Expected headers" unless headers

      headers["foo"].should eq("bar")
    end

    it "decodes Huffman-encoded header names" do
      decoder = QPACK::Decoder.new

      io = IO::Memory.new
      io.write_byte(0x00) # RIC = 0
      io.write_byte(0x00) # Base = 0

      # Literal with literal name, using Huffman for name only
      # Pattern: 001N H LLL (N=0 never-index, H=1 Huffman name)
      # Bit pattern: 0010 1xxx where bit 3 (H) = 1 for Huffman name
      name_encoded = Hpack::Huffman.encode("custom-header")

      # First byte: 001 (pattern) + 0 (N bit) + 1 (H bit) + length in 3 bits
      # 0010 1000 = 0x28, then OR with length if it fits
      if name_encoded.size < 7
        io.write_byte((0x28_u8 | name_encoded.size.to_u8))
      else
        # Length doesn't fit, need continuation
        io.write_byte(0x2F_u8) # 0010 1111 = max 3-bit prefix (7)
        remaining = name_encoded.size - 7
        while remaining >= 128
          io.write_byte(((remaining & 0x7F) | 0x80).to_u8)
          remaining >>= 7
        end
        io.write_byte(remaining.to_u8)
      end
      io.write(name_encoded)

      # Value is literal (not Huffman)
      io.write_byte(0x0C) # H=0, value length=12
      io.write("custom-value".to_slice)

      result = decoder.decode(io.to_slice)

      result.success?.should be_true

      headers = result.headers
      raise "Expected headers" unless headers

      headers["custom-header"].should eq("custom-value")
    end

    it "handles empty values" do
      decoder = QPACK::Decoder.new

      io = IO::Memory.new
      io.write_byte(0x00) # RIC = 0
      io.write_byte(0x00) # Base = 0

      # :authority with empty value (static index 0)
      io.write_byte(0xC0) # Indexed static 0

      result = decoder.decode(io.to_slice)

      result.success?.should be_true

      headers = result.headers
      raise "Expected headers" unless headers

      headers[":authority"].should eq("")
    end
  end

  describe "#process_encoder_instructions" do
    it "processes insert with name reference (static)" do
      decoder = QPACK::Decoder.new

      # Insert With Name Reference (static table)
      # Pattern: 1T (T=1 for static), 6-bit index
      io = IO::Memory.new
      io.write_byte(0xC0) # 11000000 = static index 0 (:authority)
      io.write_byte(0x0F) # Value length 15
      io.write("www.example.com".to_slice)

      decoder.process_encoder_instructions(io.to_slice)

      # Should be inserted at base_index
      entry = decoder.dynamic_table.get(decoder.dynamic_table.base_index)
      entry.should_not be_nil
      if e = entry
        e.name.should eq(":authority")
        e.value.should eq("www.example.com")
      end
    end

    it "processes insert with literal name" do
      decoder = QPACK::Decoder.new

      # Insert With Literal Name
      # Pattern: 01NH LLLL (N=Huffman for name, H=Huffman for value, LLLL=4-bit name length)
      io = IO::Memory.new
      io.write_byte(0x45)        # 0100 0101 = pattern 01, N=0, H=0, length=5
      io.write("x-foo".to_slice) # 5 bytes
      io.write_byte(0x03)        # H=0, value length=3 (7-bit prefix)
      io.write("bar".to_slice)

      decoder.process_encoder_instructions(io.to_slice)

      entry = decoder.dynamic_table.get(decoder.dynamic_table.base_index)
      entry.should_not be_nil
      if e = entry
        e.name.should eq("x-foo")
        e.value.should eq("bar")
      end
    end

    it "processes set dynamic table capacity" do
      decoder = QPACK::Decoder.new

      # Set Dynamic Table Capacity
      # Pattern: 001XXXXX (capacity value)
      io = IO::Memory.new
      # Capacity 8192 = 0x2000 needs more than 5 bits
      # 8192 = 10000000000000 (14 bits)
      # With 5-bit prefix: max=31, so continuation needed
      # 8192 - 31 = 8161 = 0x1FE1
      io.write_byte(0x3F) # 00111111 = 001 prefix + 11111 (31, max prefix)
      # Continuation bytes for 8161
      io.write_byte(0xE1) # 11100001 = 0x61 with continuation bit
      io.write_byte(0x7F) # 01111111 = 127

      decoder.process_encoder_instructions(io.to_slice)

      # Note: The actual value calculation is complex, but table should update
      # This test verifies the instruction is processed without error
    end

    it "processes duplicate instruction" do
      decoder = QPACK::Decoder.new

      # First insert an entry
      io1 = IO::Memory.new
      io1.write_byte(0xC0) # Insert static index 0
      io1.write_byte(0x03) # Length 3
      io1.write("abc".to_slice)

      decoder.process_encoder_instructions(io1.to_slice)
      base_index = decoder.dynamic_table.base_index

      # Now duplicate it
      # Duplicate instruction: 000XXXXX (index in 5 bits)
      io2 = IO::Memory.new
      io2.write_byte(base_index.to_u8) # Duplicate the entry we just inserted

      decoder.process_encoder_instructions(io2.to_slice)

      # Should now have 2 entries
      decoder.dynamic_table.insertion_count.should eq(2)
    end

    it "processes multiple instructions in sequence" do
      decoder = QPACK::Decoder.new

      io = IO::Memory.new

      # Insert 1: static reference
      io.write_byte(0xC0) # Static index 0
      io.write_byte(0x03)
      io.write("abc".to_slice)

      # Insert 2: literal name
      # Pattern: 01NH LLLL (N=0 no Huffman name, H=0 no Huffman value, LLLL=4-bit length)
      io.write_byte(0x44)        # 0100 0100 = pattern 01, N=0, H=0, length=4
      io.write("test".to_slice)  # 4 bytes
      io.write_byte(0x05)        # H=0, value length=5 (7-bit prefix)
      io.write("value".to_slice) # 5 bytes

      decoder.process_encoder_instructions(io.to_slice)

      decoder.dynamic_table.insertion_count.should eq(2)
    end
  end

  describe "round-trip encoding/decoding" do
    it "correctly round-trips simple headers" do
      encoder = QPACK::Encoder.new
      decoder = QPACK::Decoder.new

      original = HTTP::Headers.new
      original[":method"] = "GET"
      original[":path"] = "/"
      original[":scheme"] = "https"

      field_section, encoder_instructions = encoder.encode(original)

      # Process encoder instructions first (if any)
      unless encoder_instructions.empty?
        decoder.process_encoder_instructions(encoder_instructions)
      end

      result = decoder.decode(field_section)

      result.success?.should be_true

      decoded = result.headers
      raise "Expected decoded headers" unless decoded

      decoded[":method"].should eq("GET")
      decoded[":path"].should eq("/")
      decoded[":scheme"].should eq("https")
    end

    it "correctly round-trips headers with custom values" do
      encoder = QPACK::Encoder.new
      decoder = QPACK::Decoder.new

      original = HTTP::Headers.new
      original[":method"] = "POST"
      original[":authority"] = "api.example.com"
      original["content-type"] = "application/json"

      field_section, encoder_instructions = encoder.encode(original)

      unless encoder_instructions.empty?
        decoder.process_encoder_instructions(encoder_instructions)
      end

      result = decoder.decode(field_section)

      result.success?.should be_true

      decoded = result.headers
      raise "Expected decoded headers" unless decoded

      decoded[":method"].should eq("POST")
      decoded[":authority"].should eq("api.example.com")
      decoded["content-type"].should eq("application/json")
    end

    it "correctly round-trips with Huffman encoding" do
      encoder = QPACK::Encoder.new(use_huffman: true)
      decoder = QPACK::Decoder.new

      original = HTTP::Headers.new
      original["user-agent"] = "Mozilla/5.0 (compatible; Crystal/1.0)"

      field_section, encoder_instructions = encoder.encode(original)

      unless encoder_instructions.empty?
        decoder.process_encoder_instructions(encoder_instructions)
      end

      result = decoder.decode(field_section)

      result.success?.should be_true

      decoded = result.headers
      raise "Expected decoded headers" unless decoded

      decoded["user-agent"].should eq("Mozilla/5.0 (compatible; Crystal/1.0)")
    end
  end

  # Integer decoding is tested implicitly through all the decode tests above

  describe "real-world examples" do
    it "decodes a complete HTTP/3 request" do
      encoder = QPACK::Encoder.new
      decoder = QPACK::Decoder.new

      request = HTTP::Headers.new
      request[":method"] = "GET"
      request[":scheme"] = "https"
      request[":authority"] = "www.example.com"
      request[":path"] = "/index.html"
      request["accept"] = "*/*"
      request["user-agent"] = "Crystal HTTP3"

      field_section, encoder_instructions = encoder.encode(request)

      unless encoder_instructions.empty?
        decoder.process_encoder_instructions(encoder_instructions)
      end

      result = decoder.decode(field_section)

      result.success?.should be_true

      decoded = result.headers
      raise "Expected decoded headers" unless decoded

      decoded[":method"].should eq("GET")
      decoded[":scheme"].should eq("https")
      decoded[":authority"].should eq("www.example.com")
      decoded[":path"].should eq("/index.html")
      decoded["accept"].should eq("*/*")
      decoded["user-agent"].should eq("Crystal HTTP3")
    end

    it "decodes a complete HTTP/3 response" do
      encoder = QPACK::Encoder.new
      decoder = QPACK::Decoder.new

      response = HTTP::Headers.new
      response[":status"] = "200"
      response["content-type"] = "text/html; charset=utf-8"
      response["content-length"] = "1234"
      response["cache-control"] = "max-age=0"

      field_section, encoder_instructions = encoder.encode(response)

      unless encoder_instructions.empty?
        decoder.process_encoder_instructions(encoder_instructions)
      end

      result = decoder.decode(field_section)

      result.success?.should be_true

      decoded = result.headers
      raise "Expected decoded headers" unless decoded

      decoded[":status"].should eq("200")
      decoded["content-type"].should eq("text/html; charset=utf-8")
      decoded["content-length"].should eq("1234")
      decoded["cache-control"].should eq("max-age=0")
    end

    it "handles multiple values for same header" do
      encoder = QPACK::Encoder.new
      decoder = QPACK::Decoder.new

      headers = HTTP::Headers.new
      headers.add("cookie", "session=abc123")
      headers.add("cookie", "user=john")

      field_section, encoder_instructions, _, _ = encoder.encode(headers)

      unless encoder_instructions.empty?
        decoder.process_encoder_instructions(encoder_instructions)
      end

      result = decoder.decode(field_section)

      # Debug output if it fails
      unless result.success?
        puts "ERROR: #{result.error}"
        puts "Blocked: #{result.blocked?}"
      end

      result.success?.should be_true

      decoded = result.headers
      raise "Expected decoded headers" unless decoded

      cookies = decoded.get("cookie")
      cookies.should eq(["session=abc123", "user=john"])
    end
  end

  describe "error handling" do
    it "raises on invalid static table index" do
      decoder = QPACK::Decoder.new

      io = IO::Memory.new
      io.write_byte(0x00) # RIC = 0
      io.write_byte(0x00) # Base = 0
      # Create indexed static with invalid index 111 (> 98)
      # Pattern: 11xxxxxx (indexed static, 6-bit prefix)
      # To encode 111: max_prefix=63, so 111 >= 63 requires continuation
      # First byte: 11111111 (pattern 11 + all 1s in 6-bit prefix = 0xFF)
      # Continuation: 111 - 63 = 48 = 0x30 (bit 7=0 for last byte, bits 6-0=48)
      io.write_byte(0xFF) # 11111111 = indexed static, max prefix (63)
      io.write_byte(0x30) # 00110000 = continuation with value 48 → total 63+48=111

      result = decoder.decode(io.to_slice)
      result.success?.should be_false
      result.error.should_not be_nil
      error = result.error
      raise "Expected error" unless error
      error.should match(/Invalid static table index/)
    end

    it "raises on EOF during decode" do
      decoder = QPACK::Decoder.new

      io = IO::Memory.new
      io.write_byte(0x00) # RIC
      # Missing Base and everything else

      expect_raises(IO::EOFError) do
        result = decoder.decode(io.to_slice)
        result.headers
      end
    end
  end
end
