require "../spec_helper"

describe QPACK::Encoder do
  describe "#encode" do
    it "encodes headers using static table indexed representation" do
      encoder = QPACK::Encoder.new

      headers = QPACK::Headers.new
      headers[":method"] = "GET"
      headers[":path"] = "/"

      field_section, encoder_instructions, _, _ = encoder.encode(headers)

      # Should have no encoder instructions (everything from static table)
      encoder_instructions.size.should eq(0)

      # Field section should contain prefix + indexed representations
      field_section.size.should be > 0
    end

    it "encodes headers with literal values" do
      encoder = QPACK::Encoder.new

      headers = HTTP::Headers.new
      headers["custom-header"] = "custom-value"

      field_section, _encoder_instructions, _ric, _blocks = encoder.encode(headers)

      # Should encode as literal without name reference
      field_section.size.should be > 0
    end

    it "handles multiple header values" do
      encoder = QPACK::Encoder.new

      headers = HTTP::Headers.new
      headers.add("cookie", "value1")
      headers.add("cookie", "value2")

      field_section, _encoder_instructions, _ric, _blocks = encoder.encode(headers)

      field_section.size.should be > 0
    end

    it "encodes common HTTP/3 request headers" do
      encoder = QPACK::Encoder.new

      headers = QPACK::Headers.new
      headers[":method"] = "GET"
      headers[":scheme"] = "https"
      headers[":authority"] = "www.example.com"
      headers[":path"] = "/"

      field_section, _encoder_instructions, _ric, _blocks = encoder.encode(headers)

      # Most should be from static table
      field_section.size.should be > 0
    end

    it "encodes common HTTP/3 response headers" do
      encoder = QPACK::Encoder.new

      headers = QPACK::Headers.new
      headers[":status"] = "200"
      headers["content-type"] = "application/json"

      field_section, _encoder_instructions, _ric, _blocks = encoder.encode(headers)

      field_section.size.should be > 0
    end

    it "uses Huffman encoding when beneficial" do
      encoder_huffman = QPACK::Encoder.new(use_huffman: true, use_dynamic_table: false)
      encoder_literal = QPACK::Encoder.new(use_huffman: false, use_dynamic_table: false)

      headers = HTTP::Headers.new
      headers["custom-header"] = "this is a long value that should compress well"

      field_section_huffman, _, _, _ = encoder_huffman.encode(headers)
      field_section_literal, _, _, _ = encoder_literal.encode(headers)

      # Huffman should generally be smaller for text
      # (though not guaranteed for all strings)
      field_section_huffman.size.should be <= field_section_literal.size
    end

    it "respects use_huffman setting" do
      encoder = QPACK::Encoder.new(use_huffman: false)
      encoder.use_huffman?.should be_false

      encoder.use_huffman = true
      encoder.use_huffman?.should be_true
    end
  end

  # Note: Internal methods (encode_integer, encode_string, etc.) are tested
  # indirectly through the public API methods

  describe "#update_dynamic_table_size" do
    it "generates set dynamic table capacity instruction" do
      encoder = QPACK::Encoder.new(max_table_size: 8192)

      instruction = encoder.update_dynamic_table_size(2048)

      instruction.size.should be > 0
      # First byte should start with 001 pattern
      (instruction[0] & 0xE0).should eq(0x20)
    end

    it "updates the encoder's dynamic table" do
      encoder = QPACK::Encoder.new(max_table_size: 8192)

      encoder.dynamic_table.max_size.should eq(8192)

      encoder.update_dynamic_table_size(2048)

      encoder.dynamic_table.max_size.should eq(2048)
    end
  end

  describe "#insert_with_name_reference" do
    it "inserts entry with static table name reference" do
      encoder = QPACK::Encoder.new

      # Index 0 in static table is ":authority"
      instruction = encoder.insert_with_name_reference(0, "www.example.com", static: true)

      instruction.size.should be > 0
      # First byte should have 1T pattern with T=1 (static)
      (instruction[0] & 0xC0).should eq(0xC0)
    end

    it "inserts entry with dynamic table name reference" do
      encoder = QPACK::Encoder.new

      # First insert something to reference
      encoder.dynamic_table.insert("custom-name", "value1")

      # Now reference it
      instruction = encoder.insert_with_name_reference(
        encoder.dynamic_table.base_index,
        "value2",
        static: false
      )

      instruction.size.should be > 0
      # First byte should have 1T pattern with T=0 (dynamic)
      (instruction[0] & 0xC0).should eq(0x80)
    end

    it "updates local dynamic table" do
      encoder = QPACK::Encoder.new

      before_count = encoder.dynamic_table.insertion_count

      encoder.insert_with_name_reference(0, "www.example.com", static: true)

      encoder.dynamic_table.insertion_count.should eq(before_count + 1)
    end
  end

  describe "#insert_with_literal_name" do
    it "generates insert instruction with literal name" do
      encoder = QPACK::Encoder.new

      instruction = encoder.insert_with_literal_name("custom-header", "custom-value")

      instruction.size.should be > 0
      # First byte should start with 01 pattern
      (instruction[0] & 0xC0).should eq(0x40)
    end

    it "updates local dynamic table" do
      encoder = QPACK::Encoder.new

      before_count = encoder.dynamic_table.insertion_count

      encoder.insert_with_literal_name("x-custom", "value")

      encoder.dynamic_table.insertion_count.should eq(before_count + 1)

      # Should be able to find it
      encoder.dynamic_table.find("x-custom", "value").should_not be_nil
    end
  end

  # Prefix encoding is tested indirectly through #encode

  describe "configuration" do
    it "initializes with custom max_table_size" do
      encoder = QPACK::Encoder.new(max_table_size: 8192)

      encoder.dynamic_table.max_size.should eq(8192)
    end

    it "initializes with custom max_blocked_streams" do
      encoder = QPACK::Encoder.new(max_blocked_streams: 50)

      encoder.max_blocked_streams.should eq(50)
    end

    it "initializes with custom use_huffman" do
      encoder = QPACK::Encoder.new(use_huffman: false)

      encoder.use_huffman?.should be_false
    end

    it "uses default values" do
      encoder = QPACK::Encoder.new

      encoder.dynamic_table.max_size.should eq(4096)
      encoder.max_blocked_streams.should eq(100)
      encoder.use_huffman?.should be_true
    end
  end

  describe "real-world examples" do
    it "encodes a complete HTTP/3 request" do
      encoder = QPACK::Encoder.new

      headers = QPACK::Headers.new
      headers[":method"] = "POST"
      headers[":scheme"] = "https"
      headers[":authority"] = "api.example.com"
      headers[":path"] = "/v1/users"
      headers["content-type"] = "application/json"
      headers["user-agent"] = "Crystal/1.0"
      headers["accept"] = "*/*"

      field_section, _encoder_instructions, _ric, _blocks = encoder.encode(headers)

      # Should successfully encode
      field_section.size.should be > 0

      # Most headers should be from static table, so minimal encoder instructions
      # (user-agent might need literal encoding)
    end

    it "encodes a complete HTTP/3 response" do
      encoder = QPACK::Encoder.new

      headers = QPACK::Headers.new
      headers[":status"] = "200"
      headers["content-type"] = "text/html; charset=utf-8"
      headers["cache-control"] = "max-age=0"
      headers["content-length"] = "1234"

      field_section, _encoder_instructions, _ric, _blocks = encoder.encode(headers)

      field_section.size.should be > 0
    end
  end
end
