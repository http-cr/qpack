require "./dynamic_table"

module QPACK
  # :nodoc:
  #
  # Dynamic table with what only an encoder needs: lookup by content, and
  # knowledge of which entries may be evicted.
  #
  # Eviction is strictly oldest first, so a field section protects everything
  # it refers to by pinning just the oldest of those entries. Looking at the pin
  # count of the oldest entry therefore decides whether it can go.
  class EncoderTable < DynamicTable
    # Shares of the capacity, at the old end, whose entries are draining and
    # expiring. Determined by experiment.
    DRAINING_DIVISOR = 4_u64
    EXPIRING_DIVISOR = 8_u64

    # Upper bound on how many entries sharing a field or name `#older` /
    # `#older_name` inspect before falling back to a literal. Keeps encoding
    # O(1) even when a peer never acknowledges and many entries share one name.
    MAX_LOOKUP_STEPS = 16

    # Bytes ever inserted. The distance to `Slot#offset` is an entry's age.
    @inserted_bytes = 0_u64

    private class Slot
      getter offset : UInt64
      property pins = 0

      # The next older entries with the same content, and with the same name.
      # They may have been evicted since.
      getter older_field : UInt64?
      getter older_name : UInt64?

      def initialize(@offset : UInt64, @older_field : UInt64?, @older_name : UInt64?)
      end
    end

    def initialize(capacity : UInt64)
      super
      @slots = Deque(Slot).new
      @by_field = {} of {String, String} => UInt64
      @by_name = {} of String => UInt64
    end

    # Returns the newest entry with this *name* and *value*.
    def find(name : String, value : String) : UInt64?
      @by_field[{name, value}]?
    end

    # Returns the newest entry with this *name*.
    def find_name(name : String) : UInt64?
      @by_name[name]?
    end

    # Returns the newest entry equal to entry *index*, that one included, that
    # is below *limit* and not `#expiring?`.
    def older(index : UInt64, limit : UInt64) : UInt64?
      select_older(index, limit, &.older_field)
    end

    # Like `#older`, for entries that only have the name in common.
    def older_name(index : UInt64, limit : UInt64) : UInt64?
      select_older(index, limit, &.older_name)
    end

    private def select_older(index : UInt64?, limit : UInt64, & : Slot -> UInt64?) : UInt64?
      steps = 0
      while index && index >= first_index && steps < MAX_LOOKUP_STEPS
        return if expiring?(index)
        return index if index < limit
        index = yield @slots[index - first_index]
        steps += 1
      end
    end

    def insert(name : String, value : String) : UInt64
      @slots.push(Slot.new(@inserted_bytes, find(name, value), find_name(name)))
      @inserted_bytes += Field.size(name, value)
      index = super
      @by_field[{name, value}] = index
      @by_name[name] = index
      index
    end

    # Returns whether an entry of *size* bytes can be inserted while evicting
    # only unpinned entries with an index below *evictable_end*.
    def can_insert?(size : UInt64, evictable_end : UInt64) : Bool
      return false if size > @capacity
      available = @capacity - @bytes
      @entries.each_with_index do |entry, position|
        break if available >= size
        return false if first_index + position >= evictable_end || @slots[position].pins > 0
        available += Field.size(*entry)
      end
      available >= size
    end

    # Returns whether there is room for *size* bytes without evicting anything.
    def room?(size : UInt64) : Bool
      @bytes + size <= @capacity
    end

    # Returns whether the entry will be evicted before long, so that it should
    # be duplicated if it is still in use (RFC 9204 Section 2.1.1.1).
    def draining?(index : UInt64) : Bool
      age(index) > @capacity - @capacity // DRAINING_DIVISOR
    end

    # Returns whether the entry is next in line for eviction and must no longer
    # be referred to. Otherwise overlapping field sections could keep it, and
    # thereby the whole table, from ever being replaced.
    def expiring?(index : UInt64) : Bool
      age(index) > @capacity - @capacity // EXPIRING_DIVISOR
    end

    # Size of the entry and all newer ones.
    private def age(index : UInt64) : UInt64
      @inserted_bytes - @slots[index - first_index].offset
    end

    # Keeps the entry *index*, and all newer ones, from being evicted.
    def pin(index : UInt64) : Nil
      @slots[index - first_index].pins += 1
    end

    # Reverts one call to `#pin`.
    def unpin(index : UInt64) : Nil
      @slots[index - first_index].pins -= 1
    end

    protected def evict : {String, String}
      index = first_index
      entry = super
      @slots.shift
      @by_field.delete(entry) if @by_field[entry]? == index
      @by_name.delete(entry[0]) if @by_name[entry[0]]? == index
      entry
    end
  end
end
