import Foundation
import SearchCore

/// Sorted results own coordinates. Unsorted matches retain the kernel's adaptive
/// sparse arrays/bitmaps with rank/select; all names use an implicit interval.
struct BrowseRows: RandomAccessCollection, Equatable {
    typealias Index = Int
    private enum Storage {
        case coordinates([UInt64])
        case packed([UInt32]) // 20-bit page and 12-bit row for production layouts.
        case matches(SegmentedResultHandle)
        case ordered(OrderedMatchSelection)
        case interval(starts: [Int], count: Int)
    }
    private let storage: Storage
    init(ordered selection: OrderedMatchSelection) { storage = .ordered(selection) }
    var packedCoordinates: [UInt32]? {
        if case .packed(let rows) = storage { return rows }
        return nil
    }
    private var orderedMatches: OrderedMatchSelection? {
        if case .ordered(let selection) = storage { return selection }
        return nil
    }
    init(_ coordinates: [UInt64]) {
        if coordinates.allSatisfy({ $0 >> 32 < 1 << 20 && $0 & 0xffffffff < 4096 }) {
            storage = .packed(coordinates.map { UInt32(($0 >> 32) << 12 | ($0 & 0xffffffff)) })
        } else { storage = .coordinates(coordinates) }
    }
    init(matches: SegmentedResultHandle, cancellation: CancellationToken? = nil) throws {
        if cancellation?.isCancelled == true { throw SearchError.cancelled }
        // A globally sparse result should not retain a chunk/header for every
        // empty segment. Materialize only when packed hits cost less than the
        // native adaptive result, never for dense matches.
        if matches.totalCount * 4 <= matches.indexedRetainedBytes,
           matches.snapshot.segments.count <= 1 << 20,
           matches.snapshot.segments.allSatisfy({ $0.count <= 4096 }) {
            let cursor = matches.makeCursor(), starts = matches.snapshot.starts
            var rows: [UInt32] = [], page = 0
            rows.reserveCapacity(matches.totalCount)
            while true {
                if cancellation?.isCancelled == true { throw SearchError.cancelled }
                let batch = cursor.next(limit: 4096)
                if batch.isEmpty { break }
                for id in batch {
                    let global = Int(id - 1)
                    while page + 1 < starts.count && starts[page + 1] <= global { page += 1 }
                    rows.append(UInt32(page << 12 | (global - starts[page])))
                }
            }
            storage = .packed(rows)
        } else { storage = .matches(matches) }
        if cancellation?.isCancelled == true { throw SearchError.cancelled }
    }
    var indexedMatches: SegmentedResultHandle? {
        if case .matches(let matches) = storage { return matches }
        return nil
    }
    init(all snapshot: PagedFileIndexSnapshot) {
        storage = .interval(starts: snapshot.search.starts, count: snapshot.count)
    }
    var startIndex: Int { 0 }
    var endIndex: Int {
        switch storage {
        case .coordinates(let rows): return rows.count
        case .packed(let rows): return rows.count
        case .matches(let matches): return matches.totalCount
        case .ordered(let selection): return selection.totalCount
        case .interval(_, let count): return count
        }
    }
    subscript(index: Int) -> UInt64 {
        switch storage {
        case .coordinates(let rows): return rows[index]
        case .packed(let rows):
            return UInt64(rows[index] >> 12) << 32 | UInt64(rows[index] & 4095)
        case .matches(let matches):
            precondition(index >= 0 && index < matches.totalCount)
            let location = matches.location(atMatchIndex: index)!
            return UInt64(location.segment) << 32 | UInt64(location.row)
        case .ordered(let selection):
            let address = selection.coordinate(at: index)!
            return UInt64(address >> 12) << 32 | UInt64(address & 4095)
        case .interval(let starts, let count):
            precondition(index >= 0 && index < count)
            var low = 0, high = starts.count
            while low < high {
                let middle = (low + high) / 2
                if starts[middle] <= index { low = middle + 1 } else { high = middle }
            }
            let page = low - 1
            return UInt64(page) << 32 | UInt64(index - starts[page])
        }
    }
    func firstIndex(of address: UInt64) -> Int? {
        switch storage {
        case .coordinates(let rows): return rows.firstIndex(of: address)
        case .packed(let rows):
            guard address >> 32 < 1 << 20, address & 0xffffffff < 4096 else { return nil }
            return rows.firstIndex(of: UInt32((address >> 32) << 12 | (address & 0xffffffff)))
        case .matches(let matches):
            return matches.matchIndex(segment: Int(address >> 32), row: Int(address & 0xffffffff))
        case .ordered(let selection):
            guard address >> 32 < 1 << 20, address & 0xffffffff < 4096 else { return nil }
            return selection.firstIndex(of: UInt32((address >> 32) << 12 | (address & 0xffffffff)))
        case .interval(let starts, let count):
            let page = Int(address >> 32), row = Int(address & 0xffffffff)
            guard page < starts.count else { return nil }
            let end = page + 1 < starts.count ? starts[page + 1] : count
            guard row < end - starts[page] else { return nil }
            return starts[page] + row
        }
    }
    /// Existing sorted-result reuse shares its array. An interval is expanded
    /// only when a caller explicitly asks for a materialized coordinate buffer.
    var materialized: [UInt64] {
        if case .coordinates(let rows) = storage { return rows }
        return Array(self)
    }
    var coordinateBytes: Int {
        if case .coordinates(let rows) = storage { return rows.count * MemoryLayout<UInt64>.stride }
        if case .packed(let rows) = storage { return rows.count * MemoryLayout<UInt32>.stride }
        if case .matches(let matches) = storage { return matches.indexedRetainedBytes }
        if case .ordered(let selection) = storage { return selection.retainedBytes }
        return 0
    }
    /// Sequential consumers use the native cursor, avoiding a select operation
    /// for every hit. Slices/random pages still use bounded rank/select lookup.
    func makeIterator() -> Iterator { Iterator(self) }
    struct Iterator: IteratorProtocol {
        private let rows: BrowseRows
        private let cursor: SegmentedMatchCursor?
        private let orderedCursor: OrderedMatchCursor?
        private let starts: [Int]
        private var batch: [UInt64] = []
        private var orderedBatch: [UInt32] = []
        private var position = 0, batchPosition = 0, segment = 0
        init(_ rows: BrowseRows) {
            self.rows = rows
            cursor = rows.indexedMatches?.makeCursor()
            orderedCursor = rows.orderedMatches?.makeCursor()
            starts = rows.indexedMatches?.snapshot.starts ?? []
        }
        mutating func next() -> UInt64? {
            if let orderedCursor {
                if batchPosition == orderedBatch.count { orderedBatch = orderedCursor.next(limit: 4096); batchPosition = 0 }
                guard batchPosition < orderedBatch.count else { return nil }
                let address = orderedBatch[batchPosition]; batchPosition += 1
                return UInt64(address >> 12) << 32 | UInt64(address & 4095)
            }
            guard let cursor else {
                guard position < rows.count else { return nil }
                defer { position += 1 }; return rows[position]
            }
            if batchPosition == batch.count { batch = cursor.next(limit: 4096); batchPosition = 0 }
            guard batchPosition < batch.count else { return nil }
            let global = Int(batch[batchPosition] - 1); batchPosition += 1
            while segment + 1 < starts.count && starts[segment + 1] <= global { segment += 1 }
            return UInt64(segment) << 32 | UInt64(global - starts[segment])
        }
    }
    static func == (lhs: BrowseRows, rhs: BrowseRows) -> Bool {
        guard lhs.count == rhs.count else { return false }
        switch (lhs.storage, rhs.storage) {
        case (.coordinates(let a), .coordinates(let b)): return a == b
        case (.packed(let a), .packed(let b)): return a == b
        case (.interval(let a, _), .interval(let b, _)):
            return a == b || lhs.elementsEqual(rhs)
        default: return lhs.elementsEqual(rhs)
        }
    }
}
