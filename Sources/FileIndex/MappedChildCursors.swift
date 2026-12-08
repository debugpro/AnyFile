import Foundation

/// CSR counters need slots only for the virtual root and directory rows. A
/// concrete immutable source can lend that inventory; other sources retain the
/// dense layout. Rank lookups never replace validation of the source records.
struct MappedChildCursors {
    private let rowCount: Int
    private let flags: [UInt64]
    private let prefixes: [UInt32]
    private var values: [UInt32]
    private enum Phase { case counting, writingOffsets, positions }
    private var phase = Phase.counting
    var usesSparseStorage: Bool { !flags.isEmpty }
    var storageBytes: Int { flags.count * 8 + prefixes.count * 4 + values.count * 4 }

    init(rowCount: Int, parentFlags: [UInt64]? = nil) throws {
        guard rowCount >= 0, rowCount < Int(UInt32.max) else { throw invalidIndex("CSR cursor row count") }
        self.rowCount = rowCount
        if let parentFlags {
            let limit = rowCount + 1, words = (limit + 63) / 64, used = limit & 63
            guard parentFlags.count == words, parentFlags[0] & 1 != 0,
                  used == 0 || parentFlags.last! >> used == 0 else {
                throw invalidIndex("CSR parent inventory shape")
            }
            let total = parentFlags.reduce(0) { $0 + $1.nonzeroBitCount }
            if words * 12 + total * 4 < limit * 4 {
                var prefix: [UInt32] = []; prefix.reserveCapacity(words)
                var before: UInt32 = 0
                for word in parentFlags { prefix.append(before); before += UInt32(word.nonzeroBitCount) }
                flags = parentFlags; prefixes = prefix
                values = [UInt32](repeating: 0, count: total)
                return
            }
        }
        flags = []; prefixes = []
        values = [UInt32](repeating: 0, count: rowCount + 1)
    }

    private func index(_ parent: Int) -> Int? {
        guard parent >= 0, parent <= rowCount else { return nil }
        guard usesSparseStorage else { return parent }
        let word = parent >> 6, bit = UInt64(1) << (parent & 63)
        guard flags[word] & bit != 0 else { return nil }
        return Int(prefixes[word]) + (flags[word] & (bit - 1)).nonzeroBitCount
    }

    mutating func increment(parent: Int) throws {
        guard phase == .counting, let index = index(parent), values[index] < UInt32.max else {
            throw invalidIndex("CSR invalid count parent or phase")
        }
        values[index] += 1
    }

    mutating func writeOffsets(_ visit: (UInt32) throws -> Void) throws {
        guard phase == .counting else { throw invalidIndex("CSR offsets already written") }
        phase = .writingOffsets
        var running: UInt32 = 0
        for parent in 0...rowCount {
            try visit(running)
            if let index = index(parent) {
                let amount = values[index]
                guard amount <= UInt32(rowCount) - running else { throw invalidIndex("CSR child count overflow") }
                values[index] = running; running += amount
            }
        }
        try visit(running)
        guard running == UInt32(rowCount) else { throw invalidIndex("CSR missing children") }
        phase = .positions
    }

    mutating func take(parent: Int) throws -> UInt32 {
        guard phase == .positions, let index = index(parent), values[index] < UInt32(rowCount) else {
            throw invalidIndex("CSR invalid position parent or phase")
        }
        let position = values[index]; values[index] += 1
        return position
    }
}
