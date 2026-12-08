import Foundation
import CryptoKit
import SearchCore

/// Storage-only grouping: transactions remain separate and ordered. Flattening
/// packs never composes path edits, renumbers IDs, or weakens replay validation.
enum DeltaPack {
    static let magic = Array("EMPAK001".utf8)
    static let fanout = 32
    static let transactionLimit = 8192
    struct Frame {
        let reference: DeltaReference
        let bytes: ImmutableColumn<UInt8>
    }

    static func frames(_ bytes: ImmutableColumn<UInt8>, reference: DeltaReference) throws -> [Frame] {
        guard let count = reference.transactions else {
            guard bytes.count == reference.bytes, bytes.count >= 40,
                  bytes.prefix(8).elementsEqual(IdentityDelta.magic) else { throw invalidIndex("invalid identity transaction") }
            return [Frame(reference: reference, bytes: bytes)]
        }
        guard count >= 2, count <= transactionLimit, bytes.count == reference.bytes, bytes.count >= 48,
              bytes.prefix(8).elementsEqual(magic) else { throw invalidIndex("invalid delta pack header") }
        let payload = bytes.slice(40..<bytes.count)
        var hash = SHA256(); payload.withUnsafeBytes { hash.update(bufferPointer: $0) }
        guard hash.finalize().elementsEqual(bytes[8..<40]) else { throw invalidIndex("delta pack checksum mismatch") }
        var input = BinaryReader(payload)
        guard try input.integer(UInt64.self) == UInt64(count) else { throw invalidIndex("delta pack count mismatch") }
        var result: [Frame] = []; result.reserveCapacity(count)
        var parent = reference.parent, operations = 0
        for _ in 0..<count {
            let header = try input.byteColumn()
            guard header.count <= 4096 else { throw invalidIndex("delta pack reference too large") }
            let frame = try JSONDecoder().decode(DeltaReference.self, from: header.copiedData())
            guard frame.transactions == nil, !frame.isJournaled, frame.parent == parent, parent.generation < UInt64.max,
                  frame.token.generation == parent.generation + 1,
                  frame.file == frame.token.identity.uuidString + ".emdelta",
                  frame.changeCount >= 0, frame.changeCount <= Int.max - operations,
                  frame.entryCount >= 0, frame.entryCount < Int(UInt32.max) else { throw invalidIndex("invalid delta pack chain") }
            let body = try input.byteColumn()
            guard body.count == frame.bytes, body.count >= 40,
                  body.prefix(8).elementsEqual(IdentityDelta.magic) else { throw invalidIndex("invalid delta pack frame") }
            result.append(Frame(reference: frame, bytes: body))
            operations += frame.changeCount; parent = frame.token
        }
        guard input.remaining == 0, parent == reference.token, operations == reference.changeCount,
              result.last?.reference.entryCount == reference.entryCount else { throw invalidIndex("delta pack head mismatch") }
        return result
    }

    /// Geometric tiers bound how often any byte is rewritten. A 32-transaction
    /// pack is not rewritten for each new transaction; 32 peer packs form a tier.
    static func mergeRange(_ references: [DeltaReference], preserving boundary: SnapshotToken? = nil) -> Range<Int>? {
        func tier(_ count: Int) -> Int {
            var level = 0, threshold = fanout
            while count >= threshold && threshold <= transactionLimit {
                level += 1; threshold *= fanout
            }
            return level
        }
        var start = 0
        while start < references.count {
            let level = tier(references[start].transactionCount)
            var end = start + 1
            while end < references.count && tier(references[end].transactionCount) == level { end += 1 }
            if end - start >= fanout {
                for first in start...(end - fanout) {
                    let range = first..<first + fanout
                    // A worker preparing a base must still find its exact
                    // transaction boundary when it installs that base.
                    if let boundary, references[first].parent.generation < boundary.generation,
                       references[range.upperBound - 1].token.generation > boundary.generation { continue }
                    return range
                }
            }
            start = end
        }
        return nil
    }

    static func encode(_ references: ArraySlice<DeltaReference>, directory: URL,
                       load: ((DeltaReference) throws -> ImmutableColumn<UInt8>)? = nil) throws -> (Data, DeltaReference) {
        guard let first = references.first, let last = references.last else { throw invalidIndex("empty delta pack") }
        let count = references.reduce(0) { $0 + $1.transactionCount }
        guard count >= 2, count <= transactionLimit else { throw invalidIndex("delta pack transaction budget") }
        var payload = BinaryWriter(); payload.integer(UInt64(count))
        var parent = first.parent, operations = 0
        for reference in references {
            guard reference.parent == parent else { throw invalidIndex("noncontiguous delta pack input") }
            let column: ImmutableColumn<UInt8>
            if let load { column = try load(reference) }
            else if reference.isJournaled {
                column = try ManifestDatabase(path: directory.appendingPathComponent("manifest.sqlite").path, writable: false).delta(reference)
            } else {
                column = try ReadOnlyMapping(url: directory.appendingPathComponent(reference.file), expectedBytes: reference.bytes).bytes
            }
            for frame in try frames(column, reference: reference) {
                let body = frame.bytes.slice(40..<frame.bytes.count)
                var hash = SHA256(); body.withUnsafeBytes { hash.update(bufferPointer: $0) }
                guard hash.finalize().elementsEqual(frame.bytes[8..<40]) else { throw invalidIndex("delta pack input checksum mismatch") }
                var header = frame.reference; header.journal = nil
                payload.bytes(try JSONEncoder().encode(header))
                payload.bytes(frame.bytes.copiedData())
                guard frame.reference.changeCount <= Int.max - operations else { throw invalidIndex("delta pack operation overflow") }
                operations += frame.reference.changeCount
            }
            parent = reference.token
        }
        let bytes = Data(magic) + Data(SHA256.hash(data: payload.data)) + payload.data
        let reference = DeltaReference(file: UUID().uuidString + ".empack", bytes: bytes.count,
            parent: first.parent, token: last.token, changeCount: operations, entryCount: last.entryCount, transactions: count)
        return (bytes, reference)
    }
}
