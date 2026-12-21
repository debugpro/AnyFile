import Foundation
import Darwin
import CSQLite
import SearchCore
import CryptoKit

final class ManifestDatabase {
    private var handle: OpaquePointer?
    private var cachedUserVersion: Int?
    private var identityNodesKnownEmpty = false
    init(path: String, writable: Bool) throws {
        var info = stat()
        if lstat(path, &info) == 0 && info.st_mode & S_IFMT != S_IFREG {
            throw invalidIndex("manifest must be a regular file")
        }
        let flags = writable ? SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE : SQLITE_OPEN_READONLY
        guard sqlite3_open_v2(path, &handle, flags | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            let error = databaseError(); if let handle { sqlite3_close(handle) }; handle = nil; throw error
        }
        do {
            sqlite3_busy_timeout(handle, 5_000)
            if writable {
                guard chmod(path, 0o600) == 0 else { throw posixError("Protect manifest") }
                let version = try scalarInt("PRAGMA user_version")
                guard (0...6).contains(version) else { throw invalidIndex("unsupported manifest version \(version)") }
                try execute("PRAGMA journal_mode=WAL")
                try execute("PRAGMA synchronous=FULL")
                try execute("PRAGMA fullfsync=ON")
                try execute("BEGIN IMMEDIATE")
                do {
                    try execute("CREATE TABLE IF NOT EXISTS current_index (id INTEGER PRIMARY KEY CHECK(id=1), manifest BLOB NOT NULL)")
                    try execute("CREATE TABLE IF NOT EXISTS recovery_state (id INTEGER PRIMARY KEY CHECK(id=1), payload BLOB NOT NULL)")
                    // A v3 identity table is migrated in the next recovery commit, atomically
                    // with its checkpoint. Invalid legacy recovery can still be rebuilt.
                    if version != 3 {
                        try createIdentityNodes()
                        try setUserVersion(max(version, 5))
                    } else { cachedUserVersion = version }
                    if version == 6 { try createDeltaJournal() }
                    try execute("COMMIT")
                } catch { try? execute("ROLLBACK"); throw error }
            } else {
                guard try (1...6).contains(scalarInt("PRAGMA user_version")) else { throw invalidIndex("unsupported manifest version") }
            }
        } catch {
            sqlite3_close(handle); handle = nil; throw error
        }
    }
    deinit { if let handle { sqlite3_close(handle) } }
    private func databaseError() -> SearchError {
        .invalidRequest("Index database: \(handle.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open")")
    }
    private func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw databaseError() }
        return statement
    }
    func execute(_ sql: String) throws {
        if sql == "ROLLBACK" {
            cachedUserVersion = nil
            identityNodesKnownEmpty = false
        }
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw databaseError() }
    }
    private func userVersion() throws -> Int {
        if let cachedUserVersion { return cachedUserVersion }
        let version = try scalarInt("PRAGMA user_version")
        cachedUserVersion = version
        return version
    }
    private func setUserVersion(_ version: Int) throws {
        try execute("PRAGMA user_version=\(version)")
        cachedUserVersion = version
    }
    func scalarInt(_ sql: String) throws -> Int {
        let statement = try prepare(sql); defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw databaseError() }
        return Int(sqlite3_column_int64(statement, 0))
    }
    func current() throws -> IndexManifest? {
        let statement = try prepare("SELECT manifest FROM current_index WHERE id=1")
        defer { sqlite3_finalize(statement) }
        let step = sqlite3_step(statement)
        if step == SQLITE_DONE { return nil }
        guard step == SQLITE_ROW else { throw databaseError() }
        let length = Int(sqlite3_column_bytes(statement, 0))
        guard length > 0, length <= 2_000_000, let bytes = sqlite3_column_blob(statement, 0) else { throw invalidIndex("invalid manifest size") }
        let data = Data(bytes: bytes, count: length)
        // Binary property lists intern repeated field names and token strings.
        // The public/RPC model stays unchanged; older JSON heads remain readable.
        let manifest = try data.starts(with: Data("bplist00".utf8)) ?
            PropertyListDecoder().decode(IndexManifest.self, from: data) :
            JSONDecoder().decode(IndexManifest.self, from: data)
        guard (1...6).contains(manifest.formatVersion), manifest.entryCount >= 0, manifest.entryCount < Int(UInt32.max),
              manifest.segmentBytes >= 40, manifest.root.hasPrefix("/"),
              manifest.normalization == "NFC-lowercase-NFC-v1" else { throw invalidIndex("invalid manifest fields") }
        if manifest.formatVersion == 1 || (manifest.usesMappedBase && manifest.base == nil && manifest.deltas == nil) {
            guard manifest.base == nil, manifest.deltas == nil,
                  manifest.segment == manifest.token.identity.uuidString + ".emseg" else { throw invalidIndex("invalid base manifest") }
        } else {
            guard let base = manifest.base, let deltas = manifest.deltas, !deltas.isEmpty,
                  deltas.count <= (manifest.formatVersion == 2 ? 32 : 256),
                  base.entryCount >= 0, base.entryCount < Int(UInt32.max),
                  manifest.segment == base.token.identity.uuidString + ".emseg" else { throw invalidIndex("invalid delta manifest") }
            var previous = base.token, bytes = manifest.segmentBytes, transactions = 0
            var files = Set([manifest.segment])
            for delta in deltas {
                let count = delta.transactionCount
                let packed = delta.transactions != nil
                let validName = packed ? delta.file.hasSuffix(".empack") &&
                    UUID(uuidString: String(delta.file.dropLast(7)))?.uuidString == String(delta.file.dropLast(7)) :
                    delta.file == delta.token.identity.uuidString + ".emdelta"
                guard count >= (packed ? 2 : 1), count <= DeltaPack.transactionLimit,
                      !packed || manifest.formatVersion >= 5,
                      !delta.isJournaled || (!packed && manifest.formatVersion == 6),
                      count <= DeltaPack.transactionLimit - transactions,
                      UInt64(count) <= UInt64.max - previous.generation, delta.parent == previous,
                      delta.token.generation == previous.generation + UInt64(count),
                      validName, files.insert(delta.file).inserted,
                      delta.bytes >= 40, delta.bytes <= Int.max - bytes, delta.changeCount >= 0,
                      delta.entryCount >= 0, delta.entryCount < Int(UInt32.max) else { throw invalidIndex("invalid delta chain") }
                previous = delta.token; bytes += delta.bytes; transactions += count
            }
            guard previous == manifest.token, deltas.last?.entryCount == manifest.entryCount else { throw invalidIndex("delta head mismatch") }
        }
        return manifest
    }
    func replace(_ manifest: IndexManifest) throws {
        let data: Data
        if try userVersion() >= 6 {
            let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
            data = try encoder.encode(manifest)
        } else { data = try JSONEncoder().encode(manifest) }
        guard data.count <= 2_000_000 else { throw invalidIndex("manifest too large") }
        let statement = try prepare("INSERT INTO current_index(id,manifest) VALUES(1,?) ON CONFLICT(id) DO UPDATE SET manifest=excluded.manifest")
        defer { sqlite3_finalize(statement) }
        // SQLITE_TRANSIENT makes SQLite own its copy after this buffer borrow ends.
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let status = data.withUnsafeBytes { sqlite3_bind_blob(statement, 1, $0.baseAddress, Int32($0.count), transient) }
        guard status == SQLITE_OK, sqlite3_step(statement) == SQLITE_DONE else { throw databaseError() }
    }
}

extension ManifestDatabase {
    private func createDeltaJournal() throws {
        try execute("CREATE TABLE IF NOT EXISTS delta_journal(file TEXT PRIMARY KEY, payload BLOB NOT NULL CHECK(length(payload) BETWEEN 40 AND 65536)) WITHOUT ROWID")
    }
    /// Caller owns the manifest transaction. The payload, head and recovery
    /// cursor become durable together in one FULL + fullfsync SQLite commit.
    func insertDelta(_ bytes: Data, reference: DeltaReference) throws {
        guard reference.isJournaled, reference.transactions == nil,
              bytes.count == reference.bytes, (40...65_536).contains(bytes.count) else {
            throw invalidIndex("invalid journal transaction")
        }
        if try userVersion() < 6 {
            try createDeltaJournal(); try setUserVersion(6)
        }
        let statement = try prepare("INSERT INTO delta_journal(file,payload) VALUES(?,?)")
        defer { sqlite3_finalize(statement) }
        try bind(reference.file, to: statement, at: 1); try bind(bytes, to: statement, at: 2)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw databaseError() }
    }
    func delta(_ reference: DeltaReference) throws -> ImmutableColumn<UInt8> {
        guard reference.isJournaled, (40...65_536).contains(reference.bytes) else { throw invalidIndex("invalid journal reference") }
        let statement = try prepare("SELECT payload FROM delta_journal WHERE file=?")
        defer { sqlite3_finalize(statement) }
        try bind(reference.file, to: statement, at: 1)
        guard sqlite3_step(statement) == SQLITE_ROW,
              sqlite3_column_type(statement, 0) == SQLITE_BLOB,
              Int(sqlite3_column_bytes(statement, 0)) == reference.bytes,
              let bytes = sqlite3_column_blob(statement, 0) else { throw invalidIndex("missing or truncated journal transaction") }
        return ImmutableColumn(Array(UnsafeRawBufferPointer(start: bytes, count: reference.bytes)))
    }
    /// Requires the exclusive reader lease, just like unlinking obsolete files.
    /// A reader paused after manifest capture must retain its older journal rows.
    func pruneJournal(keeping active: Set<String>) throws -> (rows: Int, bytes: Int) {
        guard try userVersion() >= 6 else { return (0, 0) }
        let select = try prepare("SELECT file,length(payload) FROM delta_journal LIMIT 16384")
        var obsolete: [String] = [], bytes = 0
        do {
            defer { sqlite3_finalize(select) }
            while true {
                let step = sqlite3_step(select)
                if step == SQLITE_DONE { break }
                guard step == SQLITE_ROW, let raw = sqlite3_column_text(select, 0) else { throw databaseError() }
                let name = String(cString: raw)
                if active.contains(name) { continue }
                let length = Int(sqlite3_column_int64(select, 1))
                guard (40...65_536).contains(length), length <= Int.max - bytes else { throw invalidIndex("invalid retired journal row") }
                obsolete.append(name); bytes += length
            }
        }
        guard !obsolete.isEmpty else { return (0, 0) }
        try execute("BEGIN IMMEDIATE")
        do {
            let remove = try prepare("DELETE FROM delta_journal WHERE file=?")
            defer { sqlite3_finalize(remove) }
            for name in obsolete {
                sqlite3_reset(remove); sqlite3_clear_bindings(remove)
                try bind(name, to: remove, at: 1)
                guard sqlite3_step(remove) == SQLITE_DONE else { throw databaseError() }
            }
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
        return (obsolete.count, bytes)
    }

    private func protectedPayload<T: Encodable>(_ value: T) throws -> Data {
        let data = try JSONEncoder().encode(value)
        return Data(SHA256.hash(data: data)) + data
    }
    private func decodePayload<T: Decodable>(_ type: T.Type, _ statement: OpaquePointer, column: Int32, maximum: Int) throws -> T {
        let length = Int(sqlite3_column_bytes(statement, column))
        guard length > 32, length <= maximum, let bytes = sqlite3_column_blob(statement, column) else { throw invalidIndex("invalid recovery payload size") }
        let data = Data(bytes: bytes, count: length), payload = data.dropFirst(32)
        guard Data(SHA256.hash(data: payload)) == data.prefix(32) else { throw invalidIndex("recovery checksum mismatch") }
        return try JSONDecoder().decode(type, from: payload)
    }
    private func bind(_ value: String, to statement: OpaquePointer, at index: Int32) throws {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard value.withCString({ sqlite3_bind_text(statement, index, $0, -1, transient) }) == SQLITE_OK else { throw databaseError() }
    }
    private func bind(_ value: Data, to statement: OpaquePointer, at index: Int32) throws {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard value.withUnsafeBytes({ sqlite3_bind_blob(statement, index, $0.baseAddress, Int32($0.count), transient) }) == SQLITE_OK else { throw databaseError() }
    }
    func recoveryHeader() throws -> RecoveryState? {
        guard try scalarInt("PRAGMA user_version") >= 3 else { return nil }
        let head = try prepare("SELECT payload FROM recovery_state WHERE id=1")
        defer { sqlite3_finalize(head) }
        let step = sqlite3_step(head)
        if step == SQLITE_DONE { return nil }
        guard step == SQLITE_ROW else { throw databaseError() }
        let state = try decodePayload(RecoveryState.self, head, column: 0, maximum: 65_536)
        guard state.version == 1, state.eventID < UInt64.max, state.nextID > 0,
              state.token == (try current()?.token) else { throw invalidIndex("stale recovery state") }
        return state
    }
    func recovery(profile: (([String: Double]) -> Void)? = nil) throws -> (RecoveryState, [IdentityRecord])? {
        let began = monotonicMilliseconds()
        guard let state = try recoveryHeader() else { return nil }
        if try scalarInt("PRAGMA user_version") >= 4 {
            let rows = try prepare("SELECT entry_id,parent_id,name,payload FROM identity_nodes")
            defer { sqlite3_finalize(rows) }
            let expected = try current()?.entryCount ?? 0
            var nodes: [IdentityNode] = []; nodes.reserveCapacity(min(expected, 65_536))
            while true {
                let result = sqlite3_step(rows)
                if result == SQLITE_DONE { break }
                guard result == SQLITE_ROW, nodes.count < expected else { throw invalidIndex("unexpected identity node") }
                let id = try identityKey(rows, column: 0)
                let parent = try identityKey(rows, column: 1)
                let length = Int(sqlite3_column_bytes(rows, 2))
                guard sqlite3_column_type(rows, 2) == SQLITE_TEXT, length > 0, length <= 4096,
                      let bytes = sqlite3_column_text(rows, 2),
                      let name = String(bytes: UnsafeBufferPointer(start: bytes, count: length), encoding: .utf8) else { throw invalidIndex("invalid identity name") }
                nodes.append(try withIdentityBlob(rows, column: 3, maximum: 76) {
                    try IdentityNode.decode(id: id, parent: parent, name: name, payload: $0)
                })
            }
            guard nodes.count == expected else { throw invalidIndex("missing identity nodes") }
            let decodedAt = monotonicMilliseconds()
            let records = try IdentityNode.records(nodes, state: state)
            profile?(["identityRows": decodedAt - began, "identityPaths": monotonicMilliseconds() - decodedAt])
            return (state, records)
        }
        let rows = try prepare("SELECT path,entry_id,payload FROM entry_identity")
        defer { sqlite3_finalize(rows) }
        var records: [IdentityRecord] = []
        let expected = try current()?.entryCount ?? 0
        while true {
            let result = sqlite3_step(rows)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW, records.count < expected else { throw invalidIndex("unexpected identity row") }
            let record = try decodePayload(IdentityRecord.self, rows, column: 2, maximum: 16_384)
            guard let path = sqlite3_column_text(rows, 0), let id = sqlite3_column_text(rows, 1),
                  String(cString: path) == record.path, String(cString: id) == String(record.id) else { throw invalidIndex("identity key mismatch") }
            records.append(record)
        }
        guard records.count == expected else { throw invalidIndex("missing identity rows") }
        return (state, records)
    }
    /// Pin both passes to the same SQLite snapshot, including read-only callers.
    /// Existing v3 full-path databases retain their checked compatibility path.
    func restoreIdentities(state expected: RecoveryState, tree: inout IncrementalTree,
                           profile: (([String: Double]) -> Void)? = nil,
                           report: ((IdentityBindingReport) -> Void)? = nil,
                           afterBinding: () throws -> Void = {}) throws -> EntryIdentities {
        let treeCount = tree.entries.count
        try execute("SAVEPOINT identity_restore")
        do {
            guard let state = try recoveryHeader(), try current()?.entryCount == treeCount, state.token == expected.token,
                  state.session == expected.session, state.nextID == expected.nextID,
                  state.binding == expected.binding, state.eventID == expected.eventID,
                  state.hostScope == expected.hostScope,
                  state.volumeCheckpoint == expected.volumeCheckpoint,
                  state.lastFullScan == expected.lastFullScan else { throw invalidIndex("recovery identity state changed") }
            let identities: EntryIdentities
            if try scalarInt("PRAGMA user_version") >= 4 {
                identities = try EntryIdentities(state: state, tree: &tree, edges: {
                    let rows = try self.prepare("SELECT entry_id,parent_id,name FROM identity_nodes")
                    defer { sqlite3_finalize(rows) }
                    var edges = RecoveryIdentityEdges()
                    while true {
                        let step = sqlite3_step(rows)
                        if step == SQLITE_DONE { break }
                        guard step == SQLITE_ROW, edges.count < treeCount else { throw invalidIndex("unexpected identity edge") }
                        try edges.append(id: self.identityKey(rows, column: 0), parent: self.identityKey(rows, column: 1),
                                         name: self.identityName(rows, column: 2), state: state)
                    }
                    return edges
                }, observations: { visit in
                    try afterBinding()
                    let rows = try self.prepare("SELECT entry_id,parent_id,name,payload FROM identity_nodes")
                    defer { sqlite3_finalize(rows) }
                    var count = 0
                    while true {
                        let step = sqlite3_step(rows)
                        if step == SQLITE_DONE { break }
                        guard step == SQLITE_ROW, count < treeCount else { throw invalidIndex("unexpected identity observation") }
                        let id = try self.identityKey(rows, column: 0), parent = try self.identityKey(rows, column: 1)
                        let name = try self.identityName(rows, column: 2)
                        let node = try self.withIdentityBlob(rows, column: 3, maximum: 76) {
                            try IdentityNode.decode(id: id, parent: parent, name: name, payload: $0)
                        }
                        try visit(node); count += 1
                    }
                }, profile: profile, report: report)
            } else {
                guard let (_, records) = try recovery(profile: profile) else { throw invalidIndex("missing legacy identities") }
                identities = try EntryIdentities(state: state, records: records, tree: &tree, report: report)
            }
            try execute("RELEASE identity_restore")
            return identities
        } catch {
            try? execute("ROLLBACK TO identity_restore"); try? execute("RELEASE identity_restore")
            throw error
        }
    }
    private func identityName(_ statement: OpaquePointer, column: Int32) throws -> String {
        let length = Int(sqlite3_column_bytes(statement, column))
        guard sqlite3_column_type(statement, column) == SQLITE_TEXT, length > 0, length <= 4096,
              let bytes = sqlite3_column_text(statement, column),
              let name = String(bytes: UnsafeBufferPointer(start: bytes, count: length), encoding: .utf8) else {
            throw invalidIndex("invalid identity name")
        }
        return name
    }
    private func withIdentityBlob<T>(_ statement: OpaquePointer, column: Int32, maximum: Int,
                                     _ decode: (UnsafeRawBufferPointer) throws -> T) throws -> T {
        let length = Int(sqlite3_column_bytes(statement, column))
        guard sqlite3_column_type(statement, column) == SQLITE_BLOB, length > 0, length <= maximum,
              let bytes = sqlite3_column_blob(statement, column) else { throw invalidIndex("invalid identity blob") }
        // sqlite3_step/reset/finalize and column conversions must not run inside decode.
        return try decode(UnsafeRawBufferPointer(start: bytes, count: length))
    }
    private func identityKey(_ statement: OpaquePointer, column: Int32) throws -> UInt64 {
        try withIdentityBlob(statement, column: column, maximum: 8) { bytes in
            guard bytes.count == 8 else { throw invalidIndex("invalid identity key size") }
            return UInt64(littleEndian: bytes.loadUnaligned(as: UInt64.self))
        }
    }
    private func createIdentityNodes() throws {
        try execute("CREATE TABLE IF NOT EXISTS identity_nodes (entry_id BLOB PRIMARY KEY CHECK(length(entry_id)=8), parent_id BLOB NOT NULL CHECK(length(parent_id)=8), name TEXT NOT NULL, payload BLOB NOT NULL) WITHOUT ROWID")
    }
    private func writeNodes(_ records: [IdentityNode]) throws {
        try writeMutations { body in for record in records { try body(.upsert(record)) } }
    }
    private func writeMutations(_ stream: (_ body: (RecoveryUpdate.Mutation) throws -> Void) throws -> Void) throws {
        let insert = try prepare("INSERT INTO identity_nodes(entry_id,parent_id,name,payload) VALUES(?,?,?,?) ON CONFLICT(entry_id) DO UPDATE SET parent_id=excluded.parent_id,name=excluded.name,payload=excluded.payload")
        defer { sqlite3_finalize(insert) }
        let remove = try prepare("DELETE FROM identity_nodes WHERE entry_id=?")
        defer { sqlite3_finalize(remove) }
        try stream { mutation in
            let record: IdentityNode
            switch mutation {
            case .remove(let id):
                sqlite3_reset(remove); sqlite3_clear_bindings(remove)
                try bind(IdentityNode.key(id), to: remove, at: 1)
                guard sqlite3_step(remove) == SQLITE_DONE else { throw databaseError() }
                return
            case .upsert(let value): record = value
            }
            sqlite3_reset(insert); sqlite3_clear_bindings(insert)
            try bind(IdentityNode.key(record.id), to: insert, at: 1)
            try bind(IdentityNode.key(record.parent), to: insert, at: 2)
            try bind(record.name, to: insert, at: 3)
            try bind(record.encoded(), to: insert, at: 4)
            guard sqlite3_step(insert) == SQLITE_DONE else { throw databaseError() }
        }
    }
    /// Must execute inside the same transaction, BEFORE manifest replacement.
    func replaceRecovery(_ update: RecoveryUpdate?, storeIdentities: Bool = true) throws {
        if try userVersion() == 3 {
            let legacy = storeIdentities && update != nil && update?.replaceAll == false ? try recovery() : nil
            try createIdentityNodes()
            try execute("DELETE FROM identity_nodes")
            identityNodesKnownEmpty = true
            if let (state, records) = legacy {
                try writeNodes(IdentityNode.migrate(records, state: state))
                identityNodesKnownEmpty = false
            }
            try execute("DROP TABLE entry_identity")
            try setUserVersion(5)
        }
        guard let update else {
            try execute("DELETE FROM recovery_state")
            if !identityNodesKnownEmpty {
                try execute("DELETE FROM identity_nodes")
                identityNodesKnownEmpty = true
            }
            return
        }
        if update.replaceAll || !storeIdentities {
            if !identityNodesKnownEmpty {
                try execute("DELETE FROM identity_nodes")
                identityNodesKnownEmpty = true
            }
        }
        if storeIdentities {
            identityNodesKnownEmpty = false
            try writeMutations(update.forEachMutation)
        }
        let head = try prepare("INSERT INTO recovery_state(id,payload) VALUES(1,?) ON CONFLICT(id) DO UPDATE SET payload=excluded.payload")
        defer { sqlite3_finalize(head) }
        try bind(protectedPayload(update.state), to: head, at: 1)
        guard sqlite3_step(head) == SQLITE_DONE else { throw databaseError() }
    }
}
