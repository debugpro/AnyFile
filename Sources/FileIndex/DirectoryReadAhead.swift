import Foundation
import Darwin

/// Two workers per scan read bounded directory batches ahead of the serial
/// consumer. Parent-before-child row IDs, append callbacks and limit decisions
/// remain on the caller's thread. No worker waits for a consumer queue slot.
final class DirectoryReadAhead {
    private struct Batch {
        var items: [BulkDirectoryReader.Item] = []
        var terminal = false
        var failure: Error?
    }
    private var reader: BulkDirectoryReader?
    private let queue: OperationQueue?
    private let condition: NSCondition?
    private var ready: Batch?
    // Consumer-only state. At most one current and one pending batch per frame.
    private var current = Batch()
    private var offset = 0
    static let batchSize = 128

    init(path: String, expected: stat?, queue: OperationQueue?, bulkEnabled: Bool = true) throws {
        reader = try BulkDirectoryReader(path: path, expected: expected, bulkEnabled: bulkEnabled)
        self.queue = queue
        condition = queue == nil ? nil : NSCondition()
        // Most directories fit in one batch. Their names and stat values are
        // owned by that batch, so release the descriptor/bulk buffer before DFS
        // visits their children, including when batch prefetch is disabled.
        current = readBatch()
        if queue != nil && !current.terminal { schedule() }
    }

    // Queued readers are counted conservatively: only their worker touches the
    // optional reader. A synchronous reader is owned solely by its DFS thread.
    var holdsDescriptor: Bool { queue != nil || reader != nil }

    private func readBatch() -> Batch {
        var batch = Batch()
        batch.items.reserveCapacity(16)
        guard let reader else { batch.terminal = true; return batch }
        do {
            for _ in 0..<Self.batchSize {
                guard let item = try reader.next() else { batch.terminal = true; break }
                batch.items.append(item)
            }
        } catch { batch.failure = error; batch.terminal = true }
        if batch.terminal { self.reader = nil }
        return batch
    }

    private func schedule() {
        // Foundation can retain completed/autoreleased operations until the
        // caller's pool drains. A strong capture would retain this reader, its
        // directory descriptor and 32 KiB buffer for the whole traversal.
        // The active DFS frame owns pending work; only executing work needs a
        // temporary strong owner. Cancelled/discarded frames must release now.
        queue!.addOperation { [weak self] in
            guard let self else { return }
            let batch = readBatch()
            condition!.lock()
            precondition(ready == nil)
            ready = batch
            condition!.signal()
            condition!.unlock()
        }
    }

    func next() throws -> BulkDirectoryReader.Item? {
        if offset == current.items.count {
            if let failure = current.failure { throw failure }
            if current.terminal { return nil }
            if queue == nil {
                current = readBatch()
            } else {
                condition!.lock()
                while ready == nil { condition!.wait() }
                current = ready!
                ready = nil
                condition!.unlock()
            }
            offset = 0
            if queue != nil && !current.terminal { schedule() }
        }
        if offset < current.items.count {
            defer { offset += 1 }
            return current.items[offset]
        }
        if let failure = current.failure { throw failure }
        return nil
    }
}
