require "../spec_helper"

describe "RFC 9204 Appendix B" do
  it "decodes the whole exchange and answers as the RFC does" do
    decoder = QPACK::Decoder.new(220, 1)

    # B.1. Literal Field Line with Name Reference
    decoder.decode(0, "0000510b2f696e6465782e68746d6c".hexbytes)
      .should eq headers({":path", "/index.html"})
    decoder.take_instructions.should be_empty

    # B.2. Dynamic Table
    decoder.process_encoder_instructions(
      "3fbd01c00f7777772e6578616d706c652e636f6dc10c2f73616d706c652f70617468".hexbytes)
    decoder.decode(4, "03811011".hexbytes)
      .should eq headers({":authority", "www.example.com"}, {":path", "/sample/path"})
    decoder.take_instructions.should eq Bytes[0x84]

    # B.3. Speculative Insert
    decoder.process_encoder_instructions("4a637573746f6d2d6b65790c637573746f6d2d76616c7565".hexbytes)
    decoder.take_instructions.should eq Bytes[0x01]

    # B.4. Duplicate Instruction, Stream Cancellation
    blocked = decoder.decode(8, "050080c181".hexbytes).should be_a(QPACK::BlockedSection)
    blocked.required_insert_count.should eq 4
    decoder.cancel_stream(8)
    decoder.take_instructions.should eq Bytes[0x48]
    decoder.process_encoder_instructions(Bytes[0x02]).should be_empty

    # Not in the RFC: the same section on a stream that is not cancelled.
    decoder.decode(12, "050080c181".hexbytes)
      .should eq headers({":authority", "www.example.com"}, {":path", "/"}, {"custom-key", "custom-value"})
    decoder.take_instructions.should eq Bytes[0x8c]

    # B.5. Dynamic Table Insert, Eviction
    decoder.process_encoder_instructions("810d637573746f6d2d76616c756532".hexbytes)
    decoder.insert_count.should eq 5
    decoder.take_instructions.should eq Bytes[0x01]
    # Required Insert Count 5, relative index 3 is absolute index 1.
    decoder.decode(16, "06008380".hexbytes)
      .should eq headers({":path", "/sample/path"}, {"custom-key", "custom-value2"})
    expect_raises(QPACK::DecompressionError, "evicted") { decoder.decode(20, "060084".hexbytes) }
  end
end
