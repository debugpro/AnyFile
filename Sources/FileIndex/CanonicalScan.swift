import Foundation
import Darwin
import SearchCore

/// Full paths are values produced on demand, never an all-entry String array.
struct CanonicalPaths: RandomAccessCollection {
    typealias Index = Int
    private let columns: BasePathColumns
    init(_ columns: BasePathColumns) { self.columns = columns }
    var startIndex: Int { 0 }
    var endIndex: Int { columns.count }
    subscript(index: Int) -> String { columns.path(at: index) }
}

/// Sort integer traversal tasks and reorder already-normalized scan columns.
/// Scratch is proportional to row count, not the sum of complete path lengths.
struct CanonicalScan {
    let scanned: ScannedIndex
    let paths: CanonicalPaths
    private let pathColumns: BasePathColumns
    init(_ source: ScannedIndex) throws {
        let order = try Self.rowOrder(source).map(Int.init)
        var newRows = [UInt32](repeating: 0, count: order.count)
        for (new, old) in order.enumerated() { newRows[old] = UInt32(new) }
        scanned = ScannedIndex(root: source.root, startedAt: source.startedAt, completedAt: source.completedAt,
            coverage: source.coverage, search: try source.search.selecting(rows: order, token: source.search.token),
            parents: order.map { source.parents[$0] == UInt32.max ? UInt32.max : newRows[Int(source.parents[$0])] },
            metadata: order.map { source.metadata[$0] }, observations: source.observations.map { observations in order.map { observations[$0] } },
            unreadablePaths: source.unreadablePaths)
        pathColumns = try BasePathColumns(root: source.root,
            validated: ValidatedCanonicalPathColumns.validate(search: scanned.search, parents: ImmutableColumn(scanned.parents)))
        paths = CanonicalPaths(pathColumns)
    }
    static func rowOrder(_ source: ScannedIndex) throws -> [UInt32] {
        let count = source.search.count
        guard count < Int(UInt32.max), source.parents.count == count, source.metadata.count == count,
              source.observations == nil || source.observations!.count == count else {
            throw invalidIndex("canonical scan column lengths")
        }
        var offsets = [UInt32](repeating: 0, count: count + 2)
        try source.metadata.withDirectories { isDirectory in
            for row in 0..<count {
                let parent = source.parents[row]
                guard parent == .max || (Int(parent) < row && isDirectory(Int(parent))) else {
                    throw invalidIndex("canonical scan parent order or type")
                }
                offsets[parent == .max ? 1 : Int(parent) + 2] += 1
            }
        }
        for index in 1..<offsets.count { offsets[index] += offsets[index - 1] }
        let children: [UInt32] = {
            var cursors = offsets, rows = [UInt32](repeating: 0, count: count)
            for row in 0..<count {
                let parent = source.parents[row] == .max ? 0 : Int(source.parents[row]) + 1
                rows[Int(cursors[parent])] = UInt32(row); cursors[parent] += 1
            }
            return rows
        }()
        // Snapshot columns already validate offsets. Borrow their storage once
        // for the entire sort; comparator calls retain no pointers or owners.
        let columns = source.search.columns
        return try columns.originalBytes.withUnsafeBufferPointer { names in
            try columns.originalOffsets.withUnsafeBufferPointer { nameOffsets in
                func precedes(_ lhs: UInt64, _ rhs: UInt64) -> Bool {
                    let left = Int(lhs >> 1), right = Int(rhs >> 1)
                    let a = Int(nameOffsets[left]), b = Int(nameOffsets[right])
                    let aCount = Int(nameOffsets[left + 1]) - a, bCount = Int(nameOffsets[right + 1]) - b
                    let common = min(aCount, bCount)
                    let comparison = common == 0 ? 0 : memcmp(names.baseAddress! + a, names.baseAddress! + b, common)
                    if comparison != 0 { return comparison < 0 }
                    if aCount == bCount { return (lhs & 1) < (rhs & 1) }
                    if aCount < bCount { return lhs & 1 == 0 || 47 < names[b + aCount] }
                    return rhs & 1 != 0 && names[a + bCount] < 47
                }
                // An emission compares as name; descent compares as name + "/".
                // Thus foo.txt stays before foo/child, unlike ordinary directory DFS.
                func tasks(_ parent: Int) -> [UInt64] {
                    var result: [UInt64] = []
                    result.reserveCapacity(Int(offsets[parent + 1] - offsets[parent]))
                    for index in Int(offsets[parent])..<Int(offsets[parent + 1]) {
                        let row = children[index]
                        result.append(UInt64(row) << 1)
                        if offsets[Int(row) + 1] != offsets[Int(row) + 2] { result.append((UInt64(row) << 1) | 1) }
                    }
                    result.sort(by: precedes)
                    return result
                }
                struct Frame { let tasks: [UInt64]; var next = 0 }
                var stack = [Frame(tasks: tasks(0))], order: [UInt32] = []
                order.reserveCapacity(count)
                while !stack.isEmpty {
                    let last = stack.count - 1
                    if stack[last].next == stack[last].tasks.count { stack.removeLast(); continue }
                    let task = stack[last].tasks[stack[last].next]
                    stack[last].next += 1
                    let row = Int(task >> 1)
                    if task & 1 == 0 { order.append(UInt32(row)) }
                    else { stack.append(Frame(tasks: tasks(row + 1))) }
                }
                guard order.count == count else { throw invalidIndex("canonical scan missing rows") }
                return order
            }
        }
    }
    func pages(entries stored: EntryTable? = nil, orderedNodes: [UInt64]? = nil) throws -> [FilePage] {
        guard orderedNodes == nil || (stored != nil && orderedNodes!.count == paths.count) else {
            throw invalidIndex("canonical shared record coordinate count")
        }
        var result: [FilePage] = []
        for start in stride(from: 0, to: paths.count, by: PagedFileIndexSnapshot.pageSize) {
            let range = start..<min(paths.count, start + PagedFileIndexSnapshot.pageSize)
            let entries: PageEntries
            if let stored, let orderedNodes {
                let nodes = try range.map { row -> UInt32 in
                    guard let id = UInt32(exactly: orderedNodes[row]) else { throw invalidIndex("canonical shared record coordinate") }
                    return id
                }
                entries = try PageEntries(nodes: nodes, table: stored)
            } else {
                entries = PageEntries(range.map { stored?[paths[$0]] ?? TreeEntry(kind: scanned.search.kind(at: $0), metadata: scanned.metadata[$0], observation: scanned.observations?[$0]) })
            }
            result.append(try FilePage(base: pathColumns, rows: range, entries: entries))
        }
        return result
    }
}
