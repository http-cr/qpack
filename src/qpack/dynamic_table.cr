# QPACK Dynamic Table Implementation
#
# Implements RFC 9204 dynamic table with support for:
# - Configurable maximum size
# - FIFO eviction when full
# - Absolute indexing (unlike HPACK's relative indexing)
# - Insertion count tracking for blocking mechanism
# - Dynamic table size updates
#
# Key differences from HPACK:
# - QPACK uses absolute indexing (entries have permanent absolute indices)
# - Must track insertion count for the blocking mechanism
# - Supports dynamic table size changes
# - Designed for out-of-order stream delivery

module QPACK
  # Represents an entry in the dynamic table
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

  # QPACK Dynamic Table
  #
  # The dynamic table stores header fields in insertion order.
  # Each entry has an absolute index that never changes.
  # The table uses FIFO eviction when it reaches capacity.
  class DynamicTable
    # Current entries in the table (oldest to newest)
    @entries : Array(DynamicTableEntry)

    # Current size in bytes (sum of all entry sizes)
    @current_size : Int32

    # Maximum size in bytes
    @max_size : Int32

    # Total number of insertions (this is the insertion count)
    # This is used for the Required Insert Count in QPACK
    @insertion_count : UInt64

    # The absolute index of the first entry in @entries
    # This is also known as the "draining index" + 1
    @base_index : UInt64

    def initialize(@max_size : Int32 = 4096)
      @entries = [] of DynamicTableEntry
      @current_size = 0
      @insertion_count = 0_u64
      @base_index = 0_u64
    end

    # Insert a new entry into the dynamic table
    #
    # This may trigger eviction of old entries if the table is full.
    # Returns the absolute index of the inserted entry.
    #
    # RFC 9204 Section 3.2.3: When capacity is zero, no entries are inserted
    def insert(name : String, value : String) : UInt64
      entry = DynamicTableEntry.new(name, value, @insertion_count)
      entry_size = entry.size

      # RFC 9204: When capacity is zero, no entries are inserted
      # Just increment insertion count and return
      if @max_size == 0
        index = @insertion_count
        @insertion_count += 1
        return index
      end

      # If entry is larger than max size, don't insert it
      # Just increment insertion count and return
      if entry_size > @max_size
        index = @insertion_count
        @insertion_count += 1
        return index
      end

      # Evict entries until there's enough space
      evict_to_fit(entry_size)

      # Add the new entry
      @entries << entry
      @current_size += entry_size
      index = @insertion_count
      @insertion_count += 1

      index
    end

    # Get an entry by its absolute index
    #
    # Returns nil if the entry has been evicted or doesn't exist yet.
    def get(absolute_index : UInt64) : DynamicTableEntry?
      # Check if the index is valid
      return nil if absolute_index >= @insertion_count
      return nil if absolute_index < @base_index

      # Find the entry with matching absolute_index
      # Note: We can't just use array index because oversized entries
      # create gaps in the absolute index sequence
      @entries.find { |entry| entry.absolute_index == absolute_index }
    end

    # Find an entry by exact name and value match
    #
    # Returns the absolute index of the most recent matching entry, or nil if not found.
    def find(name : String, value : String) : UInt64?
      # Search from newest to oldest (reverse order)
      @entries.reverse_each do |entry|
        return entry.absolute_index if entry.name == name && entry.value == value
      end
      nil
    end

    # Find an entry by name only
    #
    # Returns the absolute index of the most recent matching entry, or nil if not found.
    def find_name(name : String) : UInt64?
      # Search from newest to oldest (reverse order)
      @entries.reverse_each do |entry|
        return entry.absolute_index if entry.name == name
      end
      nil
    end

    # Update the maximum size of the dynamic table
    #
    # If the new size is smaller, entries may be evicted.
    def update_max_size(new_max_size : Int32)
      @max_size = new_max_size

      # Evict entries if necessary
      while @current_size > @max_size && !@entries.empty?
        evict_oldest
      end
    end

    # Get the current insertion count
    #
    # This is the total number of insertions since the table was created.
    # Used for calculating Required Insert Count in QPACK encoding.
    def insertion_count : UInt64
      @insertion_count
    end

    # Get the number of entries currently in the table
    def size : Int32
      @entries.size
    end

    # Get the current size in bytes
    def current_size : Int32
      @current_size
    end

    # Get the maximum size in bytes
    def max_size : Int32
      @max_size
    end

    # Get the base index (absolute index of the oldest entry)
    #
    # This is also known as "draining index + 1" in RFC 9204.
    def base_index : UInt64
      @base_index
    end

    # Check if the table is empty
    def empty? : Bool
      @entries.empty?
    end

    # Get all entries in the table (oldest to newest)
    #
    # Returns a copy to prevent external modification.
    def entries : Array(DynamicTableEntry)
      @entries.dup
    end

    # Get the number of entries that would be evicted if we insert an entry of given size
    #
    # Useful for making decisions about whether to use the dynamic table.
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

    # Check if a given absolute index is still valid (not evicted)
    def valid_index?(absolute_index : UInt64) : Bool
      absolute_index >= @base_index && absolute_index < @insertion_count
    end

    # Private methods

    # Evict oldest entries until there's enough space for the given size
    private def evict_to_fit(size_needed : Int32)
      while @current_size + size_needed > @max_size && !@entries.empty?
        evict_oldest
      end
    end

    # Evict the oldest entry from the table
    private def evict_oldest
      return if @entries.empty?

      oldest = @entries.shift
      @current_size -= oldest.size
      @base_index += 1
    end
  end
end
