require "../../spec_helper"

describe QPACK::Wire::InstructionBuffer do
  it "yields each instruction once, wherever the input is split" do
    # Strings with a 7-bit length.
    data = Bytes[2, 0x61, 0x62, 0, 3, 0x63, 0x64, 0x65]
    (0..data.size).each do |first|
      (first..data.size).each do |second|
        buffer = QPACK::Wire::InstructionBuffer(QPACK::EncoderStreamError).new
        found = [] of String
        {data[0...first], data[first...second], data[second..]}.each do |part|
          buffer.feed(part) do |reader|
            literal = reader.string?(7)
            found << reader.decode(literal) if literal
            !literal.nil?
          end
        end
        found.should eq ["ab", "", "cde"]
        buffer.size.should eq 0
      end
    end
  end

  it "does not refer to the caller's bytes" do
    buffer = QPACK::Wire::InstructionBuffer(QPACK::EncoderStreamError).new
    part = Bytes[2, 0x61]
    buffer.feed(part) { |reader| !reader.string?(7).nil? }
    part.fill(0)
    buffer.feed(Bytes[0x62]) do |reader|
      reader.decode(reader.string?(7).should_not(be_nil)).should eq "ab"
      true
    end
  end
end
