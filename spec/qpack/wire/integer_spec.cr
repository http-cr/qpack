require "../../spec_helper"

private alias Reader = QPACK::Wire::Reader(QPACK::DecompressionError)

private def write(value : UInt64, prefix_bits : Int32, flags : UInt8 = 0_u8) : Bytes
  io = IO::Memory.new
  QPACK::Wire.write_integer(io, value, prefix_bits, flags)
  io.to_slice
end

describe "QPACK prefixed integers" do
  it "matches the examples of RFC 7541 Appendix C.1" do
    write(10, 5).should eq Bytes[0x0a]
    write(1337, 5).should eq Bytes[0x1f, 0x9a, 0x0a]
    write(42, 8).should eq Bytes[0x2a]
    Reader.new(Bytes[0xea]).integer(5).should eq 10
    Reader.new(Bytes[0xff, 0x9a, 0x0a]).integer(5).should eq 1337
  end

  it "keeps the bits above the prefix" do
    write(1, 6, 0xc0).should eq Bytes[0xc1]
    write(63, 6, 0x40).should eq Bytes[0x7f, 0x00]
  end

  it "round-trips boundary values with every prefix" do
    values = [0_u64, (1_u64 << 62) - 1]
    (1..61).each { |bits| values << (1_u64 << bits) - 1 << (1_u64 << bits) << (1_u64 << bits) + 1 }
    (3..8).each do |prefix_bits|
      values.each do |value|
        bytes = write(value, prefix_bits)
        reader = Reader.new(bytes)
        reader.integer(prefix_bits).should eq value
        reader.finished?.should be_true
        bytes.size.times { |size| Reader.new(bytes[0, size]).integer?(prefix_bits).should be_nil }
      end
    end
  end

  it "rejects integers of more than 62 bits" do
    expect_raises(QPACK::DecompressionError, "exceeds 62 bits") do
      Reader.new(write(1_u64 << 62, 8)).integer(8)
    end
    expect_raises(QPACK::DecompressionError, "exceeds 62 bits") do
      Reader.new(write(UInt64::MAX, 8)).integer(8)
    end
  end

  it "rejects endless zero padding" do
    Reader.new(Bytes[0xff] + Bytes.new(8, 0x80) + Bytes[0x00]).integer(8).should eq 255
    expect_raises(QPACK::DecompressionError, "too long") do
      Reader.new(Bytes[0xff] + Bytes.new(9, 0x80)).integer?(8)
    end
  end
end
