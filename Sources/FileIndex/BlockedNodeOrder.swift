import Foundation

/// A sequential UInt32 order. Each bounded block independently chooses runs or
/// dense values, so an unordered prefix cannot force a later long run dense.
/// No pointers escape; iterators pin their immutable array generation via COW.
struct BlockedNodeOrder: Sequence {
    fileprivate struct Run {
        var first: UInt32
        var length: UInt32
    }
    fileprivate enum Block {
        case dense([UInt32])
        case runs([Run])
    }
    static let blockSize = 4096
    private var blocks: [Block] = []
    private var pending: [UInt32] = []
    private var sealedBytes = 0
    private(set) var count = 0
    /// Logical buffers only; excludes array/dictionary headers and capacity.
    var storageBytes: Int { sealedBytes + pending.count * 4 }

    mutating func append(_ value: UInt32) {
        if pending.isEmpty { pending.reserveCapacity(Self.blockSize) }
        pending.append(value); count += 1
        if pending.count == Self.blockSize { seal() }
    }
    mutating func finish() { seal() }
    private mutating func seal() {
        guard !pending.isEmpty else { return }
        var runs: [Run] = []
        var dense = false
        for value in pending {
            if let last = runs.last, UInt64(last.first) + UInt64(last.length) == UInt64(value) {
                runs[runs.count - 1].length += 1
            } else { runs.append(Run(first: value, length: 1)) }
            // A run count cannot shrink later. Stop once dense storage wins.
            if runs.count * 8 >= pending.count * 4 { dense = true; break }
        }
        if dense {
            sealedBytes += pending.count * 4
            blocks.append(.dense(pending)); pending = []
        } else {
            sealedBytes += runs.count * 8
            blocks.append(.runs(runs)); pending.removeAll(keepingCapacity: true)
        }
    }
    func makeIterator() -> Iterator {
        var frozen = self
        frozen.finish()
        return Iterator(blocks: frozen.blocks)
    }
    struct Iterator: IteratorProtocol {
        private let blocks: [Block]
        private var blockIndex = 0
        private var dense: [UInt32] = []
        private var denseIndex = 0
        private var runs: [Run] = []
        private var runIndex = 0
        private var nextValue: UInt32 = 0
        private var remaining = 0
        fileprivate init(blocks: [Block]) { self.blocks = blocks }
        mutating func next() -> UInt32? {
            while true {
                if remaining > 0 {
                    let value = nextValue
                    remaining -= 1
                    if remaining > 0 { nextValue += 1 }
                    return value
                }
                if denseIndex < dense.count {
                    defer { denseIndex += 1 }
                    return dense[denseIndex]
                }
                if runIndex < runs.count {
                    let run = runs[runIndex]; runIndex += 1
                    nextValue = run.first; remaining = Int(run.length)
                    continue
                }
                guard blockIndex < blocks.count else { return nil }
                switch blocks[blockIndex] {
                case .dense(let values): dense = values; runs = []
                case .runs(let values): runs = values; dense = []
                }
                blockIndex += 1; denseIndex = 0; runIndex = 0
            }
        }
    }
}
