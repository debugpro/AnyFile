import Foundation
import CryptoKit
import SearchCore

/// A single immutable segment in v1. Manifest publication is handled by SQLite.
/// SHA-256 detects accidental damage; it is not an authenticity signature.
enum Segment {
    static let magic = Data("EMSEG001".utf8)
    static func encode(_ scanned: ScannedIndex) -> Data {
        var payload = BinaryWriter()
        payload.bytes(scanned.search.archiveColumns())
        payload.u32s(scanned.parents)
        payload.integer(UInt64(scanned.metadata.count))
        for item in scanned.metadata {
            payload.integer(item.device); payload.integer(item.inode); payload.integer(item.size)
            payload.integer(item.modificationSeconds); payload.integer(item.modificationNanoseconds); payload.integer(item.mode)
        }
        var output = magic
        output.append(contentsOf: SHA256.hash(data: payload.data))
        output.append(payload.data)
        return output
    }
    static func decode(_ data: Data, manifest: IndexManifest) throws -> FileIndexSnapshot {
        try decodeView(ImmutableColumn(Array(data)), manifest: manifest).materialized()
    }
    static func decodeView(_ data: ImmutableColumn<UInt8>, manifest: IndexManifest) throws -> DecodedSegment {
        guard data.count >= 40, data.count == manifest.segmentBytes, data.prefix(8).elementsEqual(magic) else {
            throw invalidIndex("invalid segment header or length")
        }
        let payload = data.slice(40..<data.count)
        var hash = SHA256()
        payload.withUnsafeBytes { hash.update(bufferPointer: $0) }
        guard hash.finalize().elementsEqual(data[8..<40]) else { throw invalidIndex("segment checksum mismatch") }
        var input = BinaryReader(payload)
        let snapshot = try IndexSnapshot.restoreColumns(input.byteColumn().retainingMappedRange(), token: manifest.token)
        let parents = try input.u32s(), count = try input.integer(UInt64.self)
        guard snapshot.count == manifest.entryCount, parents.count == snapshot.count,
              count == UInt64(snapshot.count), count <= UInt64(input.remaining / 40) else { throw invalidIndex("column count mismatch") }
        let metadata = try input.takeBytes(snapshot.count * 40).retainingMappedRange()
        let decoded = DecodedSegment(manifest: manifest, search: snapshot, parents: parents, metadataBytes: metadata)
        for row in 0..<snapshot.count {
            let item = decoded.metadata(at: row)
            let parent = parents[row], name = snapshot.name(at: row)
            guard parent == UInt32.max || (parent < UInt32(row) && decoded.metadata(at: Int(parent)).isDirectory),
                  !name.isEmpty, name != ".", name != "..", !name.contains("/"),
                  item.modificationNanoseconds < 1_000_000_000 else { throw invalidIndex("invalid entry metadata or parent") }
        }
        guard input.remaining == 0 else { throw invalidIndex("trailing segment data") }
        return decoded
    }
}

/// The legacy wire format is unaligned; decode one fixed-width record at a time
/// into the working tree instead of allocating a full temporary metadata array.
struct DecodedSegment {
    let manifest: IndexManifest
    let search: IndexSnapshot
    let parents: [UInt32]
    let metadataBytes: ImmutableColumn<UInt8>
    func metadata(at row: Int) -> EntryMetadata {
        precondition(row >= 0 && row < search.count)
        return MappedEntryRecords.metadata(in: metadataBytes, at: row)
    }
    func materialized() -> FileIndexSnapshot {
        FileIndexSnapshot(manifest: manifest, search: search, parents: parents, metadata: (0..<search.count).map { metadata(at: $0) })
    }
}
