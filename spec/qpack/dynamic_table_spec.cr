require "../spec_helper"

describe QPACK::DynamicTable do
  describe "#initialize" do
    it "creates an empty table with default max size" do
      table = QPACK::DynamicTable.new
      table.size.should eq(0)
      table.current_size.should eq(0)
      table.max_size.should eq(4096)
      table.insertion_count.should eq(0)
      table.base_index.should eq(0)
      table.empty?.should be_true
    end

    it "creates an empty table with custom max size" do
      table = QPACK::DynamicTable.new(max_size: 8192)
      table.size.should eq(0)
      table.max_size.should eq(8192)
    end

    it "creates an empty table with small max size" do
      table = QPACK::DynamicTable.new(max_size: 100)
      table.size.should eq(0)
      table.max_size.should eq(100)
    end
  end

  describe "#insert" do
    it "inserts an entry and increments insertion count" do
      table = QPACK::DynamicTable.new
      index = table.insert("name", "value")

      index.should eq(0)
      table.size.should eq(1)
      table.insertion_count.should eq(1)
      table.empty?.should be_false
    end

    it "assigns absolute indices sequentially" do
      table = QPACK::DynamicTable.new

      index1 = table.insert("name1", "value1")
      index2 = table.insert("name2", "value2")
      index3 = table.insert("name3", "value3")

      index1.should eq(0)
      index2.should eq(1)
      index3.should eq(2)
      table.insertion_count.should eq(3)
    end

    it "calculates entry size correctly (name + value + 32 bytes overhead)" do
      table = QPACK::DynamicTable.new
      table.insert("test", "data") # 4 + 4 + 32 = 40 bytes

      table.current_size.should eq(40)
    end

    it "tracks total size of multiple entries" do
      table = QPACK::DynamicTable.new
      table.insert("a", "b")     # 1 + 1 + 32 = 34
      table.insert("cd", "ef")   # 2 + 2 + 32 = 36
      table.insert("ghi", "jkl") # 3 + 3 + 32 = 38

      table.current_size.should eq(108)
      table.size.should eq(3)
    end

    it "handles entries with empty values" do
      table = QPACK::DynamicTable.new
      index = table.insert(":authority", "")

      index.should eq(0)
      table.size.should eq(1)
      # 10 (":authority") + 0 ("") + 32 = 42
      table.current_size.should eq(42)
    end

    it "handles entries with multi-byte characters" do
      table = QPACK::DynamicTable.new
      index = table.insert("name", "日本語") # "日本語" is 9 bytes in UTF-8

      index.should eq(0)
      # 4 + 9 + 32 = 45
      table.current_size.should eq(45)
    end

    it "does not insert entries larger than max size but increments insertion count" do
      table = QPACK::DynamicTable.new(max_size: 50)
      # Entry size would be 100 + 100 + 32 = 232 bytes
      large_name = "a" * 100
      large_value = "b" * 100

      index = table.insert(large_name, large_value)

      index.should eq(0)
      table.size.should eq(0)
      table.current_size.should eq(0)
      table.insertion_count.should eq(1) # Insertion count still increments
    end
  end

  describe "#get" do
    it "retrieves an entry by absolute index" do
      table = QPACK::DynamicTable.new
      table.insert("name1", "value1")
      table.insert("name2", "value2")

      entry = table.get(0)
      entry.should_not be_nil
      entry.try do |e|
        e.name.should eq("name1")
        e.value.should eq("value1")
        e.absolute_index.should eq(0)
      end

      entry = table.get(1)
      entry.should_not be_nil
      entry.try do |e|
        e.name.should eq("name2")
        e.value.should eq("value2")
        e.absolute_index.should eq(1)
      end
    end

    it "returns nil for non-existent indices" do
      table = QPACK::DynamicTable.new
      table.insert("name", "value")

      table.get(1).should be_nil # Not inserted yet
      table.get(100).should be_nil
    end

    it "returns nil for evicted indices" do
      table = QPACK::DynamicTable.new(max_size: 100)
      table.insert("name1", "value1") # 40 bytes, index 0
      table.insert("name2", "value2") # 40 bytes, index 1
      table.insert("name3", "value3") # 40 bytes, index 2 - this evicts index 0

      table.get(0).should be_nil # Evicted
      table.get(1).should_not be_nil
      table.get(2).should_not be_nil
    end
  end

  describe "#find" do
    it "finds an entry by exact name and value match" do
      table = QPACK::DynamicTable.new
      table.insert(":method", "GET")
      table.insert(":path", "/index.html")
      table.insert(":method", "POST")

      table.find(":method", "GET").should eq(0)
      table.find(":path", "/index.html").should eq(1)
      table.find(":method", "POST").should eq(2)
    end

    it "returns most recent match when multiple entries have same name and value" do
      table = QPACK::DynamicTable.new
      table.insert("cache-control", "no-cache") # index 0
      table.insert("other", "header")           # index 1
      table.insert("cache-control", "no-cache") # index 2

      # Should return the most recent (index 2)
      table.find("cache-control", "no-cache").should eq(2)
    end

    it "returns nil when no match found" do
      table = QPACK::DynamicTable.new
      table.insert(":method", "GET")

      table.find(":method", "POST").should be_nil
      table.find(":path", "/").should be_nil
      table.find("nonexistent", "header").should be_nil
    end

    it "distinguishes between different values for same name" do
      table = QPACK::DynamicTable.new
      table.insert(":status", "200")
      table.insert(":status", "404")
      table.insert(":status", "500")

      table.find(":status", "200").should eq(0)
      table.find(":status", "404").should eq(1)
      table.find(":status", "500").should eq(2)
    end

    it "returns nil for evicted entries" do
      table = QPACK::DynamicTable.new(max_size: 100)
      table.insert("name1", "value1") # index 0
      table.insert("name2", "value2") # index 1
      table.insert("name3", "value3") # index 2 - evicts index 0

      table.find("name1", "value1").should be_nil # Evicted
      table.find("name2", "value2").should eq(1)
    end
  end

  describe "#find_name" do
    it "finds an entry by name only" do
      table = QPACK::DynamicTable.new
      table.insert(":authority", "example.com")
      table.insert(":path", "/test")
      table.insert("custom-header", "custom-value")

      table.find_name(":authority").should eq(0)
      table.find_name(":path").should eq(1)
      table.find_name("custom-header").should eq(2)
    end

    it "returns most recent match when multiple entries have same name" do
      table = QPACK::DynamicTable.new
      table.insert(":status", "200") # index 0
      table.insert(":status", "404") # index 1
      table.insert(":status", "500") # index 2

      # Should return the most recent (index 2)
      table.find_name(":status").should eq(2)
    end

    it "returns nil when name not found" do
      table = QPACK::DynamicTable.new
      table.insert("header", "value")

      table.find_name("nonexistent").should be_nil
    end

    it "finds name regardless of value" do
      table = QPACK::DynamicTable.new
      table.insert("vary", "accept-encoding")

      table.find_name("vary").should eq(0)
    end
  end

  describe "FIFO eviction" do
    it "evicts oldest entry when table is full" do
      table = QPACK::DynamicTable.new(max_size: 100)

      table.insert("a", "b")     # 34 bytes, index 0
      table.insert("cd", "ef")   # 36 bytes, index 1, total 70
      table.insert("ghi", "jkl") # 38 bytes, index 2, total 108 - evicts index 0

      table.size.should eq(2)
      table.get(0).should be_nil     # Evicted
      table.get(1).should_not be_nil # Still present
      table.get(2).should_not be_nil # Just inserted
    end

    it "evicts multiple entries if needed" do
      table = QPACK::DynamicTable.new(max_size: 100)

      table.insert("a", "b")                            # 34 bytes, index 0
      table.insert("c", "d")                            # 34 bytes, index 1, total 68
      table.insert("e", "f")                            # 34 bytes, index 2, total 102 - evicts index 0
      table.insert("very-long-name", "very-long-value") # 61 bytes - evicts index 1, keeps 2 and 3

      # After all inserts: indices 2 (34 bytes) and 3 (61 bytes) = 95 bytes
      table.size.should eq(2)
      table.get(0).should be_nil
      table.get(1).should be_nil
      table.get(2).should_not be_nil
      table.get(3).should_not be_nil
    end

    it "updates base_index when evicting entries" do
      table = QPACK::DynamicTable.new(max_size: 100)

      table.base_index.should eq(0)

      table.insert("a", "b")   # index 0
      table.insert("cd", "ef") # index 1
      table.base_index.should eq(0)

      table.insert("ghi", "jkl") # index 2 - evicts index 0
      table.base_index.should eq(1)

      table.insert("mnop", "qrst") # index 3 - evicts index 1
      table.base_index.should eq(2)
    end

    it "maintains correct size after evictions" do
      table = QPACK::DynamicTable.new(max_size: 100)

      table.insert("a", "b")   # 34 bytes
      table.insert("cd", "ef") # 36 bytes, total 70
      table.current_size.should eq(70)

      table.insert("ghi", "jkl")       # 38 bytes, evicts first entry
      table.current_size.should eq(74) # 36 + 38

      table.insert("mn", "op")         # 36 bytes, evicts second entry
      table.current_size.should eq(74) # 38 + 36
    end

    it "can insert entries that fill the entire table" do
      table = QPACK::DynamicTable.new(max_size: 100)

      # Entry size: 50 + 16 + 32 = 98 bytes
      table.insert("x" * 50, "y" * 16)

      table.size.should eq(1)
      table.current_size.should eq(98)
    end

    it "evicts all entries when inserting entry that needs full table" do
      table = QPACK::DynamicTable.new(max_size: 100)

      table.insert("a", "b") # 34 bytes, index 0
      table.insert("c", "d") # 34 bytes, index 1
      table.insert("e", "f") # 34 bytes, index 2

      # This entry needs 98 bytes, evicts all previous
      table.insert("x" * 50, "y" * 16) # index 3

      table.size.should eq(1)
      table.get(0).should be_nil
      table.get(1).should be_nil
      table.get(2).should be_nil
      table.get(3).should_not be_nil
      table.base_index.should eq(3)
    end
  end

  describe "#update_max_size" do
    it "increases max size without evicting entries" do
      table = QPACK::DynamicTable.new(max_size: 100)
      table.insert("a", "b")
      table.insert("c", "d")

      table.update_max_size(200)

      table.max_size.should eq(200)
      table.size.should eq(2)
    end

    it "decreases max size and evicts entries if necessary" do
      table = QPACK::DynamicTable.new(max_size: 200)
      table.insert("a", "b")     # 34 bytes, index 0
      table.insert("cd", "ef")   # 36 bytes, index 1
      table.insert("ghi", "jkl") # 38 bytes, index 2

      table.current_size.should eq(108)
      table.size.should eq(3)

      # Reduce to 80 bytes - should evict oldest entries
      table.update_max_size(80)

      table.max_size.should eq(80)
      table.size.should eq(2)
      table.get(0).should be_nil     # Evicted
      table.get(1).should_not be_nil # Kept
      table.get(2).should_not be_nil # Kept
      table.current_size.should eq(74)
    end

    it "evicts all entries when max size set to zero" do
      table = QPACK::DynamicTable.new(max_size: 100)
      table.insert("a", "b")
      table.insert("c", "d")
      table.insert("e", "f")

      table.update_max_size(0)

      table.max_size.should eq(0)
      table.size.should eq(0)
      table.current_size.should eq(0)
      table.empty?.should be_true
      table.base_index.should eq(3)
    end

    it "evicts enough entries to fit under new max size" do
      table = QPACK::DynamicTable.new(max_size: 200)
      table.insert("a", "b")     # 34 bytes, index 0
      table.insert("cd", "ef")   # 36 bytes, index 1
      table.insert("ghi", "jkl") # 38 bytes, index 2
      table.insert("mn", "op")   # 36 bytes, index 3

      table.current_size.should eq(144)

      table.update_max_size(100)

      # Should keep only the last two entries (74 bytes)
      table.size.should eq(2)
      table.get(0).should be_nil
      table.get(1).should be_nil
      table.get(2).should_not be_nil
      table.get(3).should_not be_nil
      table.current_size.should eq(74)
    end
  end

  describe "#valid_index?" do
    it "returns true for valid indices" do
      table = QPACK::DynamicTable.new
      table.insert("a", "b")
      table.insert("c", "d")

      table.valid_index?(0).should be_true
      table.valid_index?(1).should be_true
    end

    it "returns false for not-yet-inserted indices" do
      table = QPACK::DynamicTable.new
      table.insert("a", "b")

      table.valid_index?(1).should be_false
      table.valid_index?(100).should be_false
    end

    it "returns false for evicted indices" do
      table = QPACK::DynamicTable.new(max_size: 100)
      table.insert("a", "b")     # index 0
      table.insert("cd", "ef")   # index 1
      table.insert("ghi", "jkl") # index 2 - evicts 0

      table.valid_index?(0).should be_false # Evicted
      table.valid_index?(1).should be_true
      table.valid_index?(2).should be_true
    end
  end

  describe "#eviction_count" do
    it "returns 0 when no eviction needed" do
      table = QPACK::DynamicTable.new(max_size: 200)
      table.insert("a", "b") # 34 bytes

      table.eviction_count(34).should eq(0)  # Still fits
      table.eviction_count(100).should eq(0) # Still fits
    end

    it "returns number of entries that would be evicted" do
      table = QPACK::DynamicTable.new(max_size: 100)
      table.insert("a", "b")     # 34 bytes, index 0
      table.insert("cd", "ef")   # 36 bytes, index 1
      table.insert("ghi", "jkl") # 38 bytes, index 2

      # Currently 108 bytes, but last insert already triggered eviction
      # So we have 74 bytes (indices 1 and 2)
      table.current_size.should eq(74)

      # Inserting 50 bytes would exceed 100, need to evict
      table.eviction_count(50).should eq(1) # Would evict 1 entry
    end

    it "returns 0 for entries larger than max size" do
      table = QPACK::DynamicTable.new(max_size: 50)

      table.eviction_count(100).should eq(0)
    end

    it "calculates evictions correctly for multiple entries" do
      table = QPACK::DynamicTable.new(max_size: 150)
      table.insert("a", "b") # 34 bytes, index 0
      table.insert("c", "d") # 34 bytes, index 1
      table.insert("e", "f") # 34 bytes, index 2
      table.insert("g", "h") # 34 bytes, index 3

      table.current_size.should eq(136)

      # Adding 50 bytes would make total 186, need to evict at least 36 bytes
      # Should evict 2 entries (68 bytes)
      table.eviction_count(50).should eq(2)
    end
  end

  describe "#entries" do
    it "returns all entries in order (oldest to newest)" do
      table = QPACK::DynamicTable.new
      table.insert("name1", "value1")
      table.insert("name2", "value2")
      table.insert("name3", "value3")

      entries = table.entries
      entries.size.should eq(3)
      entries[0].name.should eq("name1")
      entries[1].name.should eq("name2")
      entries[2].name.should eq("name3")
    end

    it "returns a copy that doesn't affect the table" do
      table = QPACK::DynamicTable.new
      table.insert("name", "value")

      entries = table.entries
      entries.clear

      # Original table should be unchanged
      table.size.should eq(1)
      table.empty?.should be_false
    end

    it "returns empty array for empty table" do
      table = QPACK::DynamicTable.new

      entries = table.entries
      entries.should eq([] of QPACK::DynamicTableEntry)
    end
  end

  describe "insertion count tracking" do
    it "increments insertion count for each insert" do
      table = QPACK::DynamicTable.new

      table.insertion_count.should eq(0)
      table.insert("a", "b")
      table.insertion_count.should eq(1)
      table.insert("c", "d")
      table.insertion_count.should eq(2)
      table.insert("e", "f")
      table.insertion_count.should eq(3)
    end

    it "continues incrementing after evictions" do
      table = QPACK::DynamicTable.new(max_size: 100)

      table.insert("a", "b")     # index 0, insertion_count = 1
      table.insert("cd", "ef")   # index 1, insertion_count = 2
      table.insert("ghi", "jkl") # index 2, insertion_count = 3, evicts 0

      table.size.should eq(2)
      table.insertion_count.should eq(3)

      table.insert("mn", "op") # index 3, insertion_count = 4
      table.insertion_count.should eq(4)
    end

    it "increments even for oversized entries that aren't inserted" do
      table = QPACK::DynamicTable.new(max_size: 100)

      table.insert("a", "b")             # Fits, insertion_count = 1, 34 bytes
      table.insert("x" * 100, "y" * 100) # Too large (232 bytes), insertion_count = 2, not inserted
      table.insert("c", "d")             # Fits, insertion_count = 3, 34 bytes

      table.insertion_count.should eq(3)
      table.size.should eq(2)        # Only two entries actually in table (indices 0 and 2)
      table.get(0).should_not be_nil # First entry still there
      table.get(1).should be_nil     # Oversized entry was never inserted
      table.get(2).should_not be_nil # Third entry there
    end

    it "insertion count is independent of table size changes" do
      table = QPACK::DynamicTable.new(max_size: 100)

      table.insert("a", "b") # insertion_count = 1
      table.insert("c", "d") # insertion_count = 2
      table.insert("e", "f") # insertion_count = 3

      table.update_max_size(50) # Evicts entries

      table.insertion_count.should eq(3) # Unchanged
      table.size.should eq(1)            # But table size changed
    end
  end

  describe "absolute indexing" do
    it "maintains absolute indices even after evictions" do
      table = QPACK::DynamicTable.new(max_size: 100)

      table.insert("a", "b")     # absolute index 0
      table.insert("cd", "ef")   # absolute index 1
      table.insert("ghi", "jkl") # absolute index 2, evicts 0

      # Entry at index 1 should still have absolute_index = 1
      entry = table.get(1)
      entry.should_not be_nil
      entry.try(&.absolute_index).should eq(1)

      # Entry at index 2 should have absolute_index = 2
      entry = table.get(2)
      entry.should_not be_nil
      entry.try(&.absolute_index).should eq(2)
    end

    it "absolute indices never reuse old values" do
      table = QPACK::DynamicTable.new(max_size: 100)

      table.insert("a", "b")     # index 0
      table.insert("cd", "ef")   # index 1
      table.insert("ghi", "jkl") # index 2, evicts 0
      table.insert("mn", "op")   # index 3, evicts 1

      # Should not have index 0 or 1 anymore
      table.get(0).should be_nil
      table.get(1).should be_nil

      # New entries continue from where we left off
      table.insert("qr", "st") # index 4
      table.get(4).should_not be_nil
      table.get(4).try(&.absolute_index).should eq(4)
    end
  end

  describe "edge cases" do
    it "handles empty strings correctly" do
      table = QPACK::DynamicTable.new
      table.insert("", "")

      entry = table.get(0)
      entry.should_not be_nil
      entry.try do |e|
        e.name.should eq("")
        e.value.should eq("")
        e.size.should eq(32) # Just the overhead
      end
    end

    it "handles very long header names and values" do
      table = QPACK::DynamicTable.new(max_size: 10000)
      long_name = "x" * 1000
      long_value = "y" * 1000

      index = table.insert(long_name, long_value)

      entry = table.get(index)
      entry.should_not be_nil
      entry.try do |e|
        e.name.should eq(long_name)
        e.value.should eq(long_value)
        e.size.should eq(2032) # 1000 + 1000 + 32
      end
    end

    it "handles max_size of 0" do
      table = QPACK::DynamicTable.new(max_size: 0)

      index = table.insert("name", "value")

      # Entry shouldn't be stored but insertion count increments
      table.size.should eq(0)
      table.insertion_count.should eq(1)
      table.get(index).should be_nil
    end

    it "handles inserting many entries" do
      table = QPACK::DynamicTable.new(max_size: 1000)

      100.times do |i|
        table.insert("name#{i}", "value#{i}")
      end

      table.insertion_count.should eq(100)
      # Not all will fit in 1000 bytes
      table.size.should be < 100
      table.size.should be > 0
    end

    it "correctly handles multiple evictions in single insert" do
      table = QPACK::DynamicTable.new(max_size: 100)

      # Fill with small entries
      table.insert("a", "1") # 34 bytes, index 0
      table.insert("b", "2") # 34 bytes, index 1
      table.insert("c", "3") # 34 bytes, index 2
      # Total 102, evicts index 0, leaving 68 bytes

      # Now insert entry that needs eviction of multiple entries
      # 40 + 16 + 32 = 88 bytes
      table.insert("x" * 40, "y" * 16) # index 3

      # Should evict indices 1 and 2
      table.get(0).should be_nil
      table.get(1).should be_nil
      table.get(2).should be_nil
      table.get(3).should_not be_nil
      table.size.should eq(1)
      table.base_index.should eq(3)
    end
  end

  describe "DynamicTableEntry" do
    it "calculates size correctly" do
      entry = QPACK::DynamicTableEntry.new("test", "data", 0)
      entry.size.should eq(40) # 4 + 4 + 32
    end

    it "stores name, value, and index" do
      entry = QPACK::DynamicTableEntry.new("name", "value", 42)
      entry.name.should eq("name")
      entry.value.should eq("value")
      entry.absolute_index.should eq(42)
    end

    it "handles empty strings" do
      entry = QPACK::DynamicTableEntry.new("", "", 0)
      entry.size.should eq(32) # Just overhead
    end

    it "calculates multi-byte character sizes correctly" do
      entry = QPACK::DynamicTableEntry.new("test", "日本語", 0)
      # 4 + 9 + 32 = 45 (UTF-8 encoding)
      entry.size.should eq(45)
    end
  end
end
