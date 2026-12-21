import Foundation
import CryptoKit
import SearchCore

/// The only initializer is the checked decoder. Integration must additionally
/// bind token/session to its manifest and recovery head before publishing it.
final class ValidatedMappedBase {
    let token: SnapshotToken
    let paths: ValidatedCanonicalPathColumns
    let hierarchy: MappedTreeBase
    let records: MappedEntryRecords
    let identities: MappedIdentityColumns
    var count: Int { paths.search.count }
    fileprivate init(token: SnapshotToken, paths: ValidatedCanonicalPathColumns,
                     hierarchy: MappedTreeBase, records: MappedEntryRecords,
                     identities: MappedIdentityColumns) {
        self.token = token; self.paths = paths; self.hierarchy = hierarchy
        self.records = records; self.identities = identities
    }
}

enum MappedBaseFormat {
    static let magic = Array("EMSEG002".utf8)
    static let blockedMagic = Array("EMSEG003".utf8)
    enum RecordEncoding { case flat, blocked }
    static func sections(_ encoding: RecordEncoding) -> [Section] {
        encoding == .flat ? Array(Section.allCases.dropLast()) : Section.allCases
    }
    static let headerBytes = 160, descriptorBytes = 32, digestRange = 112..<144
    enum Section: UInt32, CaseIterable {
        case originalBytes = 1, originalOffsets, keys, offsets, kinds, parents
        case childOffsets, children, positions, metadata, observations, stableIDs, identityRows, unicodeParents, blockedRecords
        var width: Int {
            switch self {
            case .originalBytes, .keys, .kinds, .unicodeParents, .blockedRecords: return 1
            case .stableIDs: return 8
            case .metadata: return 40
            case .observations: return 24
            default: return 4
            }
        }
        func count(rows: Int, names: Int, keys: Int) -> Int {
            switch self {
            case .blockedRecords: return 0
            case .originalBytes: return names
            case .keys: return keys
            case .originalOffsets, .offsets: return rows + 1
            case .childOffsets: return rows + 2
            case .unicodeParents: return (rows + 8) / 8
            default: return rows
            }
        }
    }
    struct Descriptor {
        let kind: Section
        let offset: Int
        let count: Int
        var bytes: Int { count * kind.width } // validated before construction
        var end: Int { offset + bytes }
    }
    static func aligned(_ value: Int) throws -> Int {
        guard value >= 0, value <= Int.max - 7 else { throw invalidIndex("mapped base size overflow") }
        return (value + 7) & ~7
    }
    static func layout(rows: Int, names: Int, keys: Int, encoding: RecordEncoding = .flat, blockedBytes: Int = 0) throws -> [Descriptor] {
        guard rows >= 0, rows < Int(UInt32.max), names >= 0, names <= Int(UInt32.max),
              keys > 0, keys <= Int(UInt32.max) else { throw invalidIndex("mapped base column limits") }
        guard blockedBytes >= 0, encoding == .blocked || blockedBytes == 0 else { throw invalidIndex("mapped blocked length") }
        let selected = sections(encoding)
        var offset = headerBytes + descriptorBytes * selected.count
        return try selected.map { kind in
            let count = kind == .blockedRecords ? blockedBytes :
                encoding == .blocked && (kind == .metadata || kind == .observations) ? 0 :
                kind.count(rows: rows, names: names, keys: keys)
            offset = try aligned(offset)
            guard count <= (Int.max - offset) / kind.width else { throw invalidIndex("mapped base column overflow") }
            let result = Descriptor(kind: kind, offset: offset, count: count)
            offset = result.end
            return result
        }
    }
    static func encodeHeader(token: SnapshotToken, session: UUID, nextID: UInt64,
                             rows: Int, layout: [Descriptor], encoding: RecordEncoding = .flat) throws -> Data {
        guard nextID > 0, let end = layout.last?.end else { throw invalidIndex("mapped base identity bounds") }
        let selected = sections(encoding)
        guard layout.map(\.kind) == selected else { throw invalidIndex("mapped layout encoding") }
        var result = Data(repeating: 0, count: headerBytes + descriptorBytes * selected.count)
        result.replaceSubrange(0..<8, with: encoding == .flat ? magic : blockedMagic)
        func integer<T: FixedWidthInteger>(_ value: T, _ offset: Int) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { result.replaceSubrange(offset..<offset + $0.count, with: $0) }
        }
        func uuid(_ value: UUID, _ offset: Int) {
            var bytes = value.uuid
            withUnsafeBytes(of: &bytes) { result.replaceSubrange(offset..<offset + 16, with: $0) }
        }
        integer(UInt32(encoding == .flat ? 2 : 3), 8); integer(UInt32(headerBytes), 12); integer(UInt64(end), 16)
        integer(UInt64(rows), 24); integer(UInt32(selected.count), 32)
        integer(UInt32(descriptorBytes), 36); integer(UInt64(headerBytes), 40); integer(UInt32(1), 48)
        integer(token.generation, 56); uuid(token.identity, 64); uuid(session, 80); integer(nextID, 96)
        for (index, descriptor) in layout.enumerated() {
            let start = headerBytes + index * descriptorBytes
            integer(descriptor.kind.rawValue, start); integer(UInt32(descriptor.kind.width), start + 4)
            integer(UInt64(descriptor.offset), start + 8); integer(UInt64(descriptor.count), start + 16)
            integer(UInt64(descriptor.bytes), start + 24)
        }
        return result
    }

    static func decode(_ bytes: ImmutableColumn<UInt8>, profile: (([String: Double]) -> Void)? = nil) throws -> ValidatedMappedBase {
        let began = monotonicMilliseconds()
        guard bytes.count >= headerBytes else { throw invalidIndex("short mapped base header") }
        let encoding: RecordEncoding
        if bytes.prefix(8).elementsEqual(magic) { encoding = .flat }
        else if bytes.prefix(8).elementsEqual(blockedMagic) { encoding = .blocked }
        else { throw invalidIndex("invalid mapped base header") }
        let selected = sections(encoding), prefix = headerBytes + descriptorBytes * sections(encoding).count
        guard bytes.count >= prefix else { throw invalidIndex("short mapped base table") }
        func integer<T: FixedWidthInteger>(_ offset: Int, _ type: T.Type) -> T {
            bytes.withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: type)) }
        }
        func uuid(_ offset: Int) -> UUID {
            let b = bytes.slice(offset..<offset + 16)
            return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
                               b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
        }
        guard integer(8, UInt32.self) == (encoding == .flat ? 2 : 3), integer(12, UInt32.self) == UInt32(headerBytes),
              integer(16, UInt64.self) == UInt64(bytes.count), integer(24, UInt64.self) < UInt64(UInt32.max),
              integer(32, UInt32.self) == UInt32(selected.count), integer(36, UInt32.self) == UInt32(descriptorBytes),
              integer(40, UInt64.self) == UInt64(headerBytes), integer(48, UInt32.self) == 1,
              integer(52, UInt32.self) == 0, integer(104, UInt64.self) == 0,
              bytes[144..<160].allSatisfy({ $0 == 0 }) else { throw invalidIndex("mapped base header values") }
        let rows = Int(integer(24, UInt64.self)), nextID = integer(96, UInt64.self)
        guard nextID > 0 else { throw invalidIndex("mapped base next identity") }
        let token = SnapshotToken(identity: uuid(64), generation: integer(56, UInt64.self)), session = uuid(80)
        var descriptors: [Descriptor] = [], end = prefix
        for (index, kind) in selected.enumerated() {
            let start = headerBytes + index * descriptorBytes
            let count = integer(start + 16, UInt64.self), size = integer(start + 24, UInt64.self)
            let offset = try aligned(end)
            guard integer(start, UInt32.self) == kind.rawValue,
                  integer(start + 4, UInt32.self) == UInt32(kind.width),
                  integer(start + 8, UInt64.self) == UInt64(offset), offset <= bytes.count,
                  count <= UInt64((bytes.count - offset) / kind.width), size == count * UInt64(kind.width),
                  bytes[end..<offset].allSatisfy({ $0 == 0 }) else { throw invalidIndex("invalid mapped base section table") }
            if kind == .originalBytes || kind == .keys {
                guard count <= UInt64(UInt32.max), kind != .keys || count > 0 else { throw invalidIndex("mapped base name arena limit") }
            } else if kind != .blockedRecords {
                let expected = encoding == .blocked && (kind == .metadata || kind == .observations) ? 0 :
                    kind.count(rows: rows, names: 0, keys: 1)
                guard count == UInt64(expected) else { throw invalidIndex("mapped base section row count") }
            }
            let descriptor = Descriptor(kind: kind, offset: offset, count: Int(count))
            descriptors.append(descriptor); end = descriptor.end
        }
        guard end == bytes.count else { throw invalidIndex("mapped base trailing bytes") }
        let headerAt = monotonicMilliseconds()
        // Hash through the same independent mappings retained by the decoded
        // columns. Hashing the full input first faults all pages into an alias
        // that is immediately discarded, then validation faults them again in
        // the section mappings. Keep column lifetimes independent as before.
        let rawColumns = try descriptors.map { descriptor in
            try bytes.slice(descriptor.offset..<descriptor.end).retainingMappedRange()
        }
        let viewsAt = monotonicMilliseconds()
        var hash = SHA256()
        bytes.slice(0..<digestRange.lowerBound).withUnsafeBytes { hash.update(bufferPointer: $0) }
        hash.update(data: Data(repeating: 0, count: digestRange.count))
        bytes.slice(digestRange.upperBound..<prefix).withUnsafeBytes { hash.update(bufferPointer: $0) }
        var hashedEnd = prefix
        for (index, descriptor) in descriptors.enumerated() {
            bytes.slice(hashedEnd..<descriptor.offset).withUnsafeBytes { hash.update(bufferPointer: $0) }
            rawColumns[index].withUnsafeBytes { hash.update(bufferPointer: $0) }
            hashedEnd = descriptor.end
        }
        guard hash.finalize().elementsEqual(bytes[digestRange]) else { throw invalidIndex("mapped base checksum mismatch") }
        let checksumAt = monotonicMilliseconds()
        // Checksum validation scanned sequentially; switch random-access columns
        // to MADV_RANDOM so cold incremental lookups do not pull extra decmpfs chunks.
        // Leave keys, kinds, and originalBytes sequential for full-index search scans.
        for kind in [Section.originalOffsets, .offsets, .parents, .childOffsets, .children,
                     .positions, .metadata, .observations, .stableIDs, .identityRows,
                     .unicodeParents, .blockedRecords] {
            let index = Int(kind.rawValue) - 1
            if index < rawColumns.count { rawColumns[index].adviseRandom() }
        }
        func column(_ kind: Section) throws -> ImmutableColumn<UInt8> {
            rawColumns[Int(kind.rawValue) - 1]
        }
        func u32(_ kind: Section) throws -> ImmutableColumn<UInt32> { try ImmutableColumn(alignedLittleEndian: column(kind)) }
        func u64(_ kind: Section) throws -> ImmutableColumn<UInt64> { try ImmutableColumn(alignedLittleEndian: column(kind)) }
        let search = try IndexSnapshot.validatedColumns(originalBytes: column(.originalBytes), originalOffsets: u32(.originalOffsets),
            keys: column(.keys), offsets: u32(.offsets), kinds: column(.kinds), token: token)
        guard search.count == rows else { throw invalidIndex("mapped base search row count") }
        let namesAt = monotonicMilliseconds()
        let parents = try u32(.parents)
        let records: MappedEntryRecords
        if encoding == .flat {
            records = try MappedEntryRecords(metadata: column(.metadata), kinds: search.kindColumn, observations: column(.observations))
        } else {
            records = try MappedEntryRecords(blocked: BlockedEntryRecords(bytes: column(.blockedRecords), kinds: search.kindColumn))
        }
        let recordsAt = monotonicMilliseconds()
        let paths = try ValidatedCanonicalPathColumns.validate(search: search, parents: parents)
        let pathsAt = monotonicMilliseconds()
        let hierarchy = try MappedTreeBase(validated: paths, offsets: u32(.childOffsets),
            children: u32(.children), positions: u32(.positions), unicodeParents: column(.unicodeParents), records: records)
        let hierarchyAt = monotonicMilliseconds()
        let identities = try MappedIdentityColumns(token: token, session: session, nextID: nextID,
            stableIDs: u64(.stableIDs), rowsByStableID: u32(.identityRows))
        profile?(["mappedHeader": headerAt - began, "mappedSectionViews": viewsAt - headerAt,
            "mappedChecksum": checksumAt - viewsAt,
            "mappedNames": namesAt - checksumAt, "mappedRecords": recordsAt - namesAt,
            "mappedPaths": pathsAt - recordsAt, "mappedHierarchy": hierarchyAt - pathsAt,
            "mappedIdentities": monotonicMilliseconds() - hierarchyAt])
        return ValidatedMappedBase(token: token, paths: paths, hierarchy: hierarchy, records: records, identities: identities)
    }
}
