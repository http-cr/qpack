require "../field"

module QPACK
  # :nodoc:
  #
  # FIFO table of RFC 9204 Section 3.2, addressed by absolute index.
  class DynamicTable
    # Upper bound of the total size of the entries.
    getter capacity : UInt64

    # Total size of the entries.
    getter bytes = 0_u64

    # Number of entries ever inserted; the next absolute index.
    getter insert_count = 0_u64

    def initialize(@capacity : UInt64 = 0_u64)
      @entries = Deque({String, String}).new
    end

    # Number of entries.
    def size : Int32
      @entries.size
    end

    # Absolute index of the oldest entry. Everything below has been evicted.
    def first_index : UInt64
      @insert_count - @entries.size
    end

    # Returns the entry with absolute index *index* unless it was evicted or
    # does not exist yet.
    def []?(index : UInt64) : {String, String}?
      @entries[index - first_index] if first_index <= index < @insert_count
    end

    # Returns whether an entry can be stored at all.
    def fits?(name : String, value : String) : Bool
      Field.size(name, value) <= @capacity
    end

    # Inserts an entry, which must fit, and returns its absolute index.
    def insert(name : String, value : String) : UInt64
      size = Field.size(name, value)
      while @bytes + size > @capacity
        evict
      end
      @entries.push({name, value})
      @bytes += size
      @insert_count += 1
      @insert_count - 1
    end

    # Changes the capacity, evicting what no longer fits.
    def capacity=(@capacity : UInt64) : UInt64
      while @bytes > @capacity
        evict
      end
      @capacity
    end

    protected def evict : {String, String}
      entry = @entries.shift
      @bytes -= Field.size(*entry)
      entry
    end
  end
end
