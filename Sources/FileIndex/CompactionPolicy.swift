import Foundation

/// Small indexes are cheap to rewrite. Large ones accumulate many tiny updates
/// before rewriting their base; byte pressure still bounds replay and disk usage.
enum CompactionPolicy {
    static func segmentLimit(baseBytes: Int) -> Int { baseBytes < 4 * 1024 * 1024 ? 32 : 256 }
    static func byteLimit(baseBytes: Int) -> Int { max(65_536, baseBytes / 4) }
    static func packsDeltas(_ manifest: IndexManifest) -> Bool {
        manifest.usesMappedBase && manifest.segmentBytes >= 4 * 1024 * 1024
    }
    static func shouldPrepare(_ manifest: IndexManifest) -> Bool {
        let deltas = manifest.deltas ?? []
        let bytes = deltas.reduce(0) { $0 + $1.bytes }
        if packsDeltas(manifest) {
            return bytes >= max(512 * 1024, manifest.segmentBytes / 8) ||
                manifest.deltaTransactions >= DeltaPack.transactionLimit - 1024
        }
        // A single large edit can leave expensive owned pages and a long replay
        // tail. Do not wait for seven unrelated edits before rebasing it. The
        // floor keeps small indexes from rewriting their base on every edit.
        if bytes >= max(4 * 1024 * 1024, manifest.segmentBytes / 8) { return true }
        guard deltas.count >= 8 else { return false }
        return bytes >= max(512, manifest.segmentBytes / 8) ||
            deltas.count >= segmentLimit(baseBytes: manifest.segmentBytes) / 2
    }
    static func requiresCompaction(_ manifest: IndexManifest, adding bytes: Int) -> Bool {
        let deltas = manifest.deltas ?? []
        let accumulated = deltas.reduce(0) { $0 + $1.bytes }
        let budget = byteLimit(baseBytes: manifest.segmentBytes)
        return deltas.count >= segmentLimit(baseBytes: manifest.segmentBytes) ||
            (packsDeltas(manifest) && manifest.deltaTransactions >= DeltaPack.transactionLimit) ||
            bytes > budget - min(accumulated, budget)
    }
}
