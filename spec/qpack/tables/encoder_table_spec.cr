require "../../spec_helper"

# Every entry used here has 34 bytes.
private def filled_table(capacity : UInt64, *names : String) : QPACK::EncoderTable
  table = QPACK::EncoderTable.new(capacity)
  names.each { |name| table.insert(name, "v") }
  table
end

describe QPACK::EncoderTable do
  it "evicts the oldest entries and forgets how to find them" do
    table = filled_table(102, "a", "b", "c", "d")
    table.size.should eq 3
    table.bytes.should eq 102
    table.first_index.should eq 1
    table.insert_count.should eq 4
    table[0]?.should be_nil
    table[1]?.should eq({"b", "v"})
    table[3]?.should eq({"d", "v"})
    table[4]?.should be_nil
    table.find("a", "v").should be_nil
    table.find_name("a").should be_nil
    table.find("d", "v").should eq 3
  end

  it "finds the newest of several equal entries, also after evicting the older ones" do
    table = filled_table(102, "a", "a", "b")
    table.find("a", "v").should eq 1
    table.find_name("a").should eq 1
    table.insert("c", "v")
    table.find("a", "v").should eq 1
    table.find_name("a").should eq 1
  end

  it "finds older entries below a limit" do
    table = QPACK::EncoderTable.new(1000)
    {"1", "2", "1", "1"}.each { |value| table.insert("a", value) }
    table.older(3, 4).should eq 3
    table.older(3, 3).should eq 2
    table.older(3, 2).should eq 0
    table.older(3, 0).should be_nil
    table.older_name(3, 2).should eq 1
    table.capacity = 102
    table.older_name(3, 2).should be_nil # expiring
    table.older(3, 1).should be_nil      # evicted
  end

  it "caps the number of entries inspected by older and older_name" do
    table = QPACK::EncoderTable.new(100_000)
    (QPACK::EncoderTable::MAX_LOOKUP_STEPS + 5).times { |i| table.insert("x-same", "v#{i}") }
    newest = table.insert_count - 1
    # An acknowledged entry within MAX_LOOKUP_STEPS is found.
    table.older_name(newest, newest - QPACK::EncoderTable::MAX_LOOKUP_STEPS + 2).should_not be_nil
    # An entry deeper than MAX_LOOKUP_STEPS falls back to nil instead of scanning the table.
    table.older_name(newest, 1).should be_nil
  end

  it "evicts when the capacity is reduced" do
    table = filled_table(102, "a", "b", "c")
    table.capacity = 67
    table.first_index.should eq 2
    table.capacity = 0
    table.size.should eq 0
    table.bytes.should eq 0
  end

  it "refuses to evict unacknowledged entries" do
    table = filled_table(102, "a", "b", "c")
    table.can_insert?(34, 0).should be_false
    table.can_insert?(34, 1).should be_true
    table.can_insert?(35, 1).should be_false
    table.can_insert?(35, 2).should be_true
    table.can_insert?(102, 3).should be_true
    table.can_insert?(103, 3).should be_false
  end

  it "refuses to evict pinned entries and what follows them" do
    table = filled_table(102, "a", "b", "c")
    2.times { table.pin(1) }
    table.can_insert?(34, 3).should be_true
    table.can_insert?(35, 3).should be_false
    table.unpin(1)
    table.can_insert?(35, 3).should be_false
    table.unpin(1)
    table.can_insert?(35, 3).should be_true
  end

  it "considers the oldest quarter draining and the oldest eighth expiring" do
    table = QPACK::EncoderTable.new(34_u64 * 16)
    16.times { |index| table.insert(('a' + index).to_s, "v") }
    (0_u64...16).select { |index| table.draining?(index) }.should eq [0, 1, 2, 3]
    (0_u64...16).select { |index| table.expiring?(index) }.should eq [0, 1]
  end
end
