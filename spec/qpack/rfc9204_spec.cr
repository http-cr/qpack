require "../spec_helper"

# Official RFC 9204 Appendix B Test Vectors
# https://www.rfc-editor.org/rfc/rfc9204.html#appendix-B
describe "RFC 9204 Appendix B Compliance Vectors" do
  it "B.1 Literal Field Line With Name Reference" do
    decoder = QPACK::Decoder.new(max_table_size: 0, max_blocked_streams: 0)
    # Encoded Field Section: 0000 510b 2f696e6465782e68746d6c
    # -> :path = /index.html
    wire = "0000510b2f696e6465782e68746d6c".hexbytes
    result = decoder.decode(wire, stream_id: 0_u64)
    result.success?.should be_true
    result.required_insert_count.should eq(0_u64)
    result.headers.not_nil!.to_a.should eq([{":path", "/index.html"}])
  end

  it "B.2 Dynamic Table (Insert, Stream 4, Section Ack, Duplicate, Stream 8)" do
    decoder = QPACK::Decoder.new(max_table_size: 220, max_blocked_streams: 1)

    # Set Dynamic Table Capacity = 220 (3fbd01)
    # Insert With Name Reference (static :authority, "www.example.com") (c00f...)
    # Insert With Name Reference (static :path, "/sample/path") (c10c...)
    enc_stream_1 = (
      "3fbd01" \
      "c00f7777772e6578616d706c652e636f6d" \
      "c10c2f73616d706c652f70617468"
    ).hexbytes
    decoder.process_encoder_instructions(enc_stream_1)
    decoder.dynamic_table.insertion_count.should eq(2_u64)

    # Stream 4 field section: RIC=2, Base=0 (DeltaBase=2, S=1 -> 0x81),
    # Post-base indexed 0 (:authority), Post-base indexed 1 (:path)
    # 0381 10 11
    stream4_wire = "03811011".hexbytes
    res4 = decoder.decode(stream4_wire, stream_id: 4_u64)
    res4.success?.should be_true
    res4.required_insert_count.should eq(2_u64)
    res4.headers.not_nil!.to_a.should eq([
      {":authority", "www.example.com"},
      {":path", "/sample/path"},
    ])

    # Section Acknowledgment for stream 4 -> 0x84
    decoder.section_acknowledgment(4_u64).should eq(Bytes[0x84])

    # Insert With Literal Name ("custom-key", "custom-value")
    enc_stream_2 = "4a637573746f6d2d6b65790c637573746f6d2d76616c7565".hexbytes
    decoder.process_encoder_instructions(enc_stream_2)
    decoder.dynamic_table.insertion_count.should eq(3_u64)

    # Insert Count Increment (1) -> 0x01
    decoder.insert_count_increment(1_u64).should eq(Bytes[0x01])

    # Stream 8 (speculative / out-of-order): references index 3 (duplicate of index 2) before it arrives
    # RIC=4 (0x05), Base=4 (0x00), Pre-base indexed 0 (abs 3 = custom-key:custom-value) -> 0x80
    stream8_wire = "050080".hexbytes
    res8_blocked = decoder.decode(stream8_wire, stream_id: 8_u64)
    res8_blocked.blocked?.should be_true
    decoder.blocked_stream_count.should eq(1)

    # Duplicate relative index 0 (most recent = abs 2 = custom-key:custom-value) -> 0x00
    unblocked = decoder.process_encoder_instructions(Bytes[0x00])
    unblocked.size.should eq(1)
    unblocked[0][0].should eq(8_u64)
    unblocked[0][1].to_a.should eq([{"custom-key", "custom-value"}])
    decoder.blocked_stream_count.should eq(0)
  end

  it "B.3 Speculative Insert + Static-only Request After Dynamic Inserts" do
    decoder = QPACK::Decoder.new(max_table_size: 220, max_blocked_streams: 1)
    # Insert custom-key: custom-value
    decoder.process_encoder_instructions("4a637573746f6d2d6b65790c637573746f6d2d76616c7565".hexbytes)
    decoder.known_received_count.should eq(1_u64)

    # Now decode a static-only field section (RIC=0 < known_received_count=1!)
    # RFC 9204: RIC=0 is ALWAYS valid regardless of known_received_count!
    res = decoder.decode("0000d1".hexbytes, stream_id: 12_u64) # static index 17 = :method GET
    res.success?.should be_true
    res.headers.not_nil!.to_a.should eq([{":method", "GET"}])
  end

  it "handles post-base literal with Never-Index bit N=1 (0000 1xxx)" do
    decoder = QPACK::Decoder.new(max_table_size: 256, max_blocked_streams: 1)
    decoder.process_encoder_instructions("4a637573746f6d2d6b65790c637573746f6d2d76616c7565".hexbytes)

    # RIC=1 (0x02), Base=0 (DeltaBase=1, S=1 -> 0x80)
    # Post-base literal with N=1, index 0: 0x08, value "secret" (0x06 + "secret")
    wire = "02800806736563726574".hexbytes
    res = decoder.decode(wire, stream_id: 0_u64)
    res.success?.should be_true
    res.headers.not_nil!.to_a.should eq([{"custom-key", "secret"}])
  end

  it "processes decoder stream instructions on Encoder (Section Ack, Cancel, Increment)" do
    encoder = QPACK::Encoder.new(max_table_size: 4096, max_blocked_streams: 10)
    decoder = QPACK::Decoder.new(max_table_size: 4096, max_blocked_streams: 10)

    headers = QPACK::Headers.new
    headers.add(":method", "GET")
    headers.add("x-trace-id", "abc-123")

    field_section, enc_instr, ric, blocks = encoder.encode(headers, stream_id: 4_u64)
    ric.should eq(1_u64)
    blocks.should be_true
    encoder.blocked_stream_count.should eq(1)

    decoder.process_encoder_instructions(enc_instr)
    res = decoder.decode(field_section, stream_id: 4_u64)
    res.success?.should be_true
    res.headers.not_nil!.to_a.should eq([{":method", "GET"}, {"x-trace-id", "abc-123"}])

    # Feed Section Acknowledgment back to encoder
    ack = decoder.section_acknowledgment(4_u64)
    encoder.process_decoder_instructions(ack)
    encoder.blocked_stream_count.should eq(0)
    encoder.known_received_count.should eq(1_u64)

    # Zero increment must raise DecoderStreamError
    expect_raises(QPACK::DecoderStreamError) do
      encoder.process_decoder_instructions(Bytes[0x00])
    end
  end
end
