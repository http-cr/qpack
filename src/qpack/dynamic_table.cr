require "deque"
require "./errors"

module QPACK
  # A single header entry stored in a `DynamicTable` (RFC 9204 Section 3.2).
  #
  # Each entry carries its header `name`, `value`, and the permanent 0-based
  # `absolute_index` assigned when it was inserted into the dynamic table.
  #
  # ```
  # entry = QPACK::DynamicTableEntry.new("x-custom", "hello", 0_u64)
  # entry.name           # => "x-custom"
  # entry.value          # => "hello"
  # entry.absolute_index # => 0_u64
  # entry.size           # => 45 (8 + 5 + 32)
  # ```
  struct DynamicTableEntry
    # Header field name (lowercase per HTTP/3 conventions).
    getter name : String

    # Header field value.
    getter value : String

    # Permanent 0-based absolute index assigned at insertion time.
    getter absolute_index : UInt64

    # Creates a new `DynamicTableEntry` with the given `name`, `value`, and
    # permanent `absolute_index`.
    #
    # ```
    # entry = QPACK::DynamicTableEntry.new("content-type", "text/plain", 3_u64)
    # entry.absolute_index # => 3_u64
    # ```
    def initialize(@name : String, @value : String, @absolute_index : UInt64)
    end

    # Returns the RFC 9204 Section 3.2.1 byte size of this entry.
    #
    # Calculated as `name.bytesize + value.bytesize + 32` to account for the
    # 32-byte per-entry overhead defined by the specification.
    #
    # ```
    # entry = QPACK::DynamicTableEntry.new("host", "example.com", 0_u64)
    # entry.size # => 47
    # ```
    def size : Int32
      @name.bytesize + @value.bytesize + 32
    end
  end

  # FIFO dynamic table with permanent absolute indices (RFC 9204 Section 3.2).
  #
  # Stores recently used header fields bounded by `max_size` bytes. Backed by
  # stdlib `Deque` for O(1) insertion, O(1) oldest-entry eviction, and O(1)
  # lookup by permanent absolute index.
  #
  # ```
  # table = QPACK::DynamicTable.new(max_size: 4096)
  # idx = table.insert("x-request-id", "abc-123")
  # entry = table.get(idx)
  # entry.try(&.value)    # => "abc-123"
  # table.insertion_count # => 1_u64
  # ```
  class DynamicTable
    @entries : Deque(DynamicTableEntry)
    @current_size : Int32
    @max_size : Int32
    @insertion_count : UInt64
    @base_index : UInt64

    # Creates a new empty `DynamicTable` with the given byte capacity `max_size`.
    #
    # Raises `EncoderStreamError` if `max_size` is negative.
    #
    # ```
    # table = QPACK::DynamicTable.new(1024)
    # table.max_size # => 1024
    # table.empty?   # => true
    # ```
    def initialize(@max_size : Int32 = 4096)
      raise EncoderStreamError.new("Invalid dynamic table capacity: #{@max_size}") if @max_size < 0
      @entries = Deque(DynamicTableEntry).new
      @current_size = 0
      @insertion_count = 0_u64
      @base_index = 0_u64
    end

    # Inserts a new `{name, value}` entry into the dynamic table and returns
    # its permanent 0-based absolute index.
    #
    # Evicts the oldest entries in FIFO order as needed to make room.
    # Per RFC 9204 Section 3.2.2, raises `EncoderStreamError` if the entry's
    # size (`name.bytesize + value.bytesize + 32`) exceeds `max_size`.
    #
    # ```
    # table = QPACK::DynamicTable.new(4096)
    # idx = table.insert("x-custom", "value")
    # idx # => 0_u64
    # ```
    def insert(name : String, value : String) : UInt64
      entry = DynamicTableEntry.new(name, value, @insertion_count)
      entry_size = entry.size

      if entry_size > @max_size
        raise EncoderStreamError.new("Entry size (#{entry_size}) exceeds dynamic table capacity (#{@max_size})")
      end

      evict_to_fit(entry_size)

      @entries.push(entry)
      @current_size += entry_size
      index = @insertion_count
      @insertion_count += 1
      index
    end

    # Returns `true` if an entry of `entry_size` bytes can be inserted without
    # exceeding `max_size` and without evicting any entry whose
    # `absolute_index >= min_pinned_index` (when `min_pinned_index` is given).
    #
    # Used by `Encoder` to avoid evicting entries still referenced by
    # unacknowledged field sections (RFC 9204 Section 2.1.1).
    #
    # ```
    # table = QPACK::DynamicTable.new(128)
    # idx = table.insert("a", "b")                  # 34 bytes
    # table.can_insert?(64, min_pinned_index: idx)  # => true
    # table.can_insert?(100, min_pinned_index: idx) # => false (would evict idx)
    # ```
    def can_insert?(entry_size : Int32, min_pinned_index : UInt64? = nil) : Bool
      return false if entry_size > @max_size
      return true if @current_size + entry_size <= @max_size
      return true if min_pinned_index.nil?

      size_to_free = @current_size + entry_size - @max_size
      freed = 0
      @entries.each do |entry|
        break if freed >= size_to_free
        return false if entry.absolute_index >= min_pinned_index
        freed += entry.size
      end
      freed >= size_to_free
    end

    # Looks up an entry by its permanent `absolute_index` in O(1) time.
    #
    # Returns `nil` if the entry has already been evicted (`< base_index`) or
    # has not yet been inserted (`>= insertion_count`).
    #
    # ```
    # table = QPACK::DynamicTable.new(4096)
    # idx = table.insert("server", "crystal")
    # table.get(idx).try(&.value) # => "crystal"
    # table.get(99_u64)           # => nil
    # ```
    def get(absolute_index : UInt64) : DynamicTableEntry?
      return nil if absolute_index >= @insertion_count
      return nil if absolute_index < @base_index

      offset = (absolute_index - @base_index).to_i
      return nil if offset < 0 || offset >= @entries.size
      @entries[offset]
    end

    # Searches for an entry matching both `name` and `value`, preferring the
    # most recently inserted match.
    #
    # Returns the matching entry's absolute index, or `nil` if not found.
    #
    # ```
    # table = QPACK::DynamicTable.new(4096)
    # idx = table.insert("x-env", "prod")
    # table.find("x-env", "prod") # => idx
    # table.find("x-env", "dev")  # => nil
    # ```
    def find(name : String, value : String) : UInt64?
      @entries.reverse_each do |entry|
        return entry.absolute_index if entry.name == name && entry.value == value
      end
      nil
    end

    # Searches for an entry matching `name` regardless of value, preferring the
    # most recently inserted match.
    #
    # Returns the matching entry's absolute index, or `nil` if not found.
    #
    # ```
    # table = QPACK::DynamicTable.new(4096)
    # idx = table.insert("x-trace-id", "111")
    # table.find_name("x-trace-id") # => idx
    # table.find_name("missing")    # => nil
    # ```
    def find_name(name : String) : UInt64?
      @entries.reverse_each do |entry|
        return entry.absolute_index if entry.name == name
      end
      nil
    end

    # Updates the dynamic table's maximum byte capacity to `new_max_size`.
    #
    # Evicts the oldest entries until `current_size <= new_max_size`.
    # Raises `EncoderStreamError` if `new_max_size` is negative.
    #
    # ```
    # table = QPACK::DynamicTable.new(4096)
    # table.insert("x-key", "x-val")
    # table.update_max_size(0)
    # table.empty? # => true
    # ```
    def update_max_size(new_max_size : Int32) : Nil
      raise EncoderStreamError.new("Invalid dynamic table capacity: #{new_max_size}") if new_max_size < 0
      @max_size = new_max_size

      while @current_size > @max_size && !@entries.empty?
        evict_oldest
      end
    end

    # Returns the total number of entries ever inserted into this table
    # (monotonically increasing, never decremented on eviction).
    #
    # ```
    # table = QPACK::DynamicTable.new(4096)
    # table.insert("a", "1")
    # table.insertion_count # => 1_u64
    # ```
    def insertion_count : UInt64
      @insertion_count
    end

    # Returns the number of entries currently resident in the table.
    #
    # ```
    # table = QPACK::DynamicTable.new(4096)
    # table.insert("a", "1")
    # table.size # => 1
    # ```
    def size : Int32
      @entries.size
    end

    # Returns the total byte size currently occupied by resident entries
    # (including the 32-byte RFC 9204 overhead per entry).
    #
    # ```
    # table = QPACK::DynamicTable.new(4096)
    # table.insert("a", "1")
    # table.current_size # => 34
    # ```
    def current_size : Int32
      @current_size
    end

    # Returns the current maximum capacity of the table in bytes.
    #
    # ```
    # table = QPACK::DynamicTable.new(2048)
    # table.max_size # => 2048
    # ```
    def max_size : Int32
      @max_size
    end

    # Returns the absolute index of the oldest entry currently in the table
    # (equal to `insertion_count` when the table is empty).
    #
    # All indices `< base_index` have been evicted.
    #
    # ```
    # table = QPACK::DynamicTable.new(64)
    # table.insert("a", "1") # index 0 (34 bytes)
    # table.insert("b", "2") # index 1 (34 bytes), evicts index 0
    # table.base_index       # => 1_u64
    # ```
    def base_index : UInt64
      @base_index
    end

    # Returns `true` if there are no entries currently resident in the table.
    #
    # ```
    # QPACK::DynamicTable.new.empty? # => true
    # ```
    def empty? : Bool
      @entries.empty?
    end

    # Returns an array snapshot of all currently resident entries from oldest
    # to newest.
    #
    # ```
    # table = QPACK::DynamicTable.new(4096)
    # table.insert("x-a", "1")
    # table.entries.map(&.name) # => ["x-a"]
    # ```
    def entries : Array(DynamicTableEntry)
      @entries.to_a
    end

    # Returns the number of oldest entries that would be evicted to fit a new
    # entry of `entry_size` bytes.
    #
    # Returns `0` if the entry fits without eviction or if `entry_size > max_size`.
    #
    # ```
    # table = QPACK::DynamicTable.new(64)
    # table.insert("a", "1")   # 34 bytes
    # table.eviction_count(34) # => 1
    # ```
    def eviction_count(entry_size : Int32) : Int32
      return 0 if entry_size > @max_size
      return 0 if @current_size + entry_size <= @max_size

      count = 0
      size_to_free = @current_size + entry_size - @max_size
      size_freed = 0

      @entries.each do |entry|
        break if size_freed >= size_to_free
        size_freed += entry.size
        count += 1
      end

      count
    end

    # Returns `true` if `absolute_index` refers to an entry currently resident
    # in the table (`base_index <= absolute_index < insertion_count`).
    #
    # ```
    # table = QPACK::DynamicTable.new(4096)
    # idx = table.insert("a", "1")
    # table.valid_index?(idx)     # => true
    # table.valid_index?(idx + 1) # => false
    # ```
    def valid_index?(absolute_index : UInt64) : Bool
      absolute_index >= @base_index && absolute_index < @insertion_count
    end

    private def evict_to_fit(size_needed : Int32) : Nil
      while @current_size + size_needed > @max_size && !@entries.empty?
        evict_oldest
      end
    end

    private def evict_oldest : Nil
      return if @entries.empty?

      oldest = @entries.shift
      @current_size -= oldest.size
      @base_index += 1
    end
  end
end
