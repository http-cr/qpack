require "../../spec_helper"

# tools/lsqpack_diff.py compares every entry with another implementation.
describe QPACK::StaticTable do
  it "has the 99 entries of RFC 9204 Appendix A, starting at index 0" do
    QPACK::StaticTable::ENTRIES.size.should eq 99
    QPACK::StaticTable[0_u64]?.should eq({":authority", ""})
    QPACK::StaticTable[17_u64]?.should eq({":method", "GET"})
    QPACK::StaticTable[98_u64]?.should eq({"x-frame-options", "sameorigin"})
    QPACK::StaticTable[99_u64]?.should be_nil
    QPACK::StaticTable[UInt64::MAX]?.should be_nil
  end

  it "finds every entry" do
    QPACK::StaticTable::ENTRIES.each_with_index do |(name, value), index|
      QPACK::StaticTable.find(name, value).should eq index
      QPACK::StaticTable.find(name, "#{value}?").should be_nil
    end
  end

  it "finds the lowest index of a name" do
    QPACK::StaticTable.find_name(":method").should eq 15
    QPACK::StaticTable.find_name(":status").should eq 24
    QPACK::StaticTable.find_name("x-unknown").should be_nil
  end
end
