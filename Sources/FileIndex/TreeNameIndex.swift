/// COW shards of open-addressed (hash, local node) slots. Names live only in
/// CompactTreeStorage; hash collisions always require a name comparison.
/// Empty and deleted slots cannot be confused with valid local coordinates.
struct TreeNameIndex {
    private struct Bucket {
        var slots: [UInt64] = []
        var count = 0
        var deleted = 0
        mutating func rebuild(_ capacity: Int) {
            let previous = slots
            slots = [UInt64](repeating: 0, count: capacity)
            deleted = 0
            for value in previous where value != 0 && value != UInt64.max {
                var slot = Int(value >> 40) & (capacity - 1)
                while slots[slot] != 0 { slot = (slot + 1) & (capacity - 1) }
                slots[slot] = value
            }
        }
        mutating func insert(_ value: UInt64) {
            if slots.isEmpty { rebuild(16) }
            else if (count + deleted + 1) * 4 >= slots.count * 3 {
                rebuild((count + 1) * 4 >= slots.count * 3 ? slots.count * 2 : slots.count)
            }
            var slot = Int(value >> 40) & (slots.count - 1)
            while slots[slot] != 0 && slots[slot] != UInt64.max { slot = (slot + 1) & (slots.count - 1) }
            if slots[slot] == UInt64.max { deleted -= 1 }
            slots[slot] = value; count += 1
        }
        mutating func remove(_ value: UInt64) {
            precondition(!slots.isEmpty)
            var slot = Int(value >> 40) & (slots.count - 1)
            while slots[slot] != value {
                precondition(slots[slot] != 0, "missing tree edge")
                slot = (slot + 1) & (slots.count - 1)
            }
            slots[slot] = UInt64.max; deleted += 1; count -= 1
            if count == 0 { slots = []; deleted = 0 }
            else if slots.count > 16 && count * 8 < slots.count { rebuild(slots.count / 2) }
        }
    }
    private var buckets = [Bucket](repeating: Bucket(), count: 256)
    private var count = 0
    var isEmpty: Bool { count == 0 }
    var allocatedBytes: Int { buckets.reduce(0) { $0 + $1.slots.count * MemoryLayout<UInt64>.stride } }
    func find(hash: UInt32, matches: (UInt32) -> Bool) -> UInt32? {
        let slots = buckets[Int(hash & 255)].slots
        guard !slots.isEmpty else { return nil }
        var slot = Int(hash >> 8) & (slots.count - 1)
        while slots[slot] != 0 {
            let value = slots[slot]
            if value != UInt64.max, UInt32(truncatingIfNeeded: value >> 32) == hash {
                let id = UInt32(truncatingIfNeeded: value)
                if matches(id) { return id }
            }
            slot = (slot + 1) & (slots.count - 1)
        }
        return nil
    }
    mutating func insert(id: UInt32, hash: UInt32) {
        precondition(id != 0 && id != UInt32.max)
        buckets[Int(hash & 255)].insert(UInt64(hash) << 32 | UInt64(id))
        count += 1
    }
    mutating func remove(id: UInt32, hash: UInt32) {
        buckets[Int(hash & 255)].remove(UInt64(hash) << 32 | UInt64(id))
        count -= 1
    }
}
