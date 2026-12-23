require "deque"
require "./errors"

# QPACK Dynamic Table Implementation (RFC 9204 Section 3.2)
#
# Stores header fields in FIFO order with permanent absolute indices.
# Uses stdlib `Deque` for O(1) insertion, O(1) eviction, and O(1) absolute index lookup.
module QPACK
  struct DynamicTableEntry
    getter name : String
    getter value : String
    getter absolute_index : UInt64

    def initialize(@name : String, @value : String, @absolute_index : UInt64)
    end

    # RFC 9204 Section 3.2.1: Entry size is name length + value length + 32 bytes overhead
    def size : Int32
      @name.bytesize + @value.bytesize + 32
    end
  end

  class DynamicTable
    @entries : Deque(DynamicTableEntry)
    @current_size : Int32
    @max_size : Int32
    @insertion_count : UInt64
    @base_index : UInt64

    def initialize(@max_size : Int32 = 4096)
      raise EncoderStreamError.new("Invalid dynamic table capacity: #{@max_size}") if @max_size < 0
      @entries = Deque(DynamicTableEntry).new
      @current_size = 0
      @insertion_count = 0_u64
      @base_index = 0_u64
    end

    # Insert a new entry into the dynamic table.
    # RFC 9204 Section 3.2.2: Inserting an entry larger than the dynamic table capacity
    # MUST be treated as a QPACK_ENCODER_STREAM_ERROR.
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

    # Check whether an entry of `entry_size` can be inserted without evicting any entry
    # with absolute_index >= `min_pinned_index` (if `min_pinned_index` is given).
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

    # O(1) lookup by absolute index.
    # Returns nil if the entry has been evicted or does not exist yet.
    def get(absolute_index : UInt64) : DynamicTableEntry?
      return nil if absolute_index >= @insertion_count
      return nil if absolute_index < @base_index

      offset = (absolute_index - @base_index).to_i
      return nil if offset < 0 || offset >= @entries.size
      @entries[offset]
    end

    # Find an entry by exact name and value match (newest first).
    def find(name : String, value : String) : UInt64?
      @entries.reverse_each do |entry|
        return entry.absolute_index if entry.name == name && entry.value == value
      end
      nil
    end

    # Find an entry by name only (newest first).
    def find_name(name : String) : UInt64?
      @entries.reverse_each do |entry|
        return entry.absolute_index if entry.name == name
      end
      nil
    end

    # Update the maximum size (capacity) of the dynamic table.
    def update_max_size(new_max_size : Int32) : Nil
      raise EncoderStreamError.new("Invalid dynamic table capacity: #{new_max_size}") if new_max_size < 0
      @max_size = new_max_size

      while @current_size > @max_size && !@entries.empty?
        evict_oldest
      end
    end

    def insertion_count : UInt64
      @insertion_count
    end

    def size : Int32
      @entries.size
    end

    def current_size : Int32
      @current_size
    end

    def max_size : Int32
      @max_size
    end

    def base_index : UInt64
      @base_index
    end

    def empty? : Bool
      @entries.empty?
    end

    def entries : Array(DynamicTableEntry)
      @entries.to_a
    end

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
