module QPACK
  # :nodoc:
  #
  # Remembers, approximately and in constant space, what was encoded recently.
  #
  # Slots are chosen by hash and overwritten by whatever comes next, so old
  # entries fade away. Only hashes are kept, not the content.
  class FieldHistory
    # Number of slots. The more a table can hold, the longer it is worth
    # waiting for a second occurrence. Both determined by experiment.
    MIN_SLOTS         =   64
    MAX_SLOTS         = 4096
    CAPACITY_PER_SLOT =   64

    # *capacity* is that of the dynamic table.
    def initialize(capacity : UInt64)
      @slots = Slice(UInt64).new((capacity // CAPACITY_PER_SLOT).clamp(MIN_SLOTS, MAX_SLOTS).to_i32)
    end

    # Records *strings* and returns whether they were there already.
    def seen?(*strings : String) : Bool
      hash = hash(strings)
      slot = hash % @slots.size
      seen = @slots[slot] == hash
      @slots[slot] = hash
      seen
    end

    # FNV-1a. `Object#hash` is seeded differently in each process, which would
    # make the output of an encoder impossible to reproduce.
    private def hash(strings) : UInt64
      hash = 0xcbf29ce484222325_u64
      strings.each do |string|
        string.each_byte { |byte| hash = (hash ^ byte) &* 0x100000001b3_u64 }
        hash = (hash ^ 0xff) &* 0x100000001b3_u64
      end
      hash ^ (hash >> 32)
    end
  end
end
