import XCTest
import Foundation
import Darwin
@testable import FileIndex
@testable import AnyFileApp

final class AppIndexStorageTests: XCTestCase {
    private func fixture(_ body: (URL, URL, URL) throws -> Void) throws {
        let base = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("em-location-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let home = base.appendingPathComponent("home"), app = base.appendingPathComponent("AnyFile.app")
        let source = base.appendingPathComponent("files")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("payload".utf8).write(to: source.appendingPathComponent("张三.txt"))
        try body(home, app, source)
    }

    private func prepare(_ root: URL, home: URL, app: URL, override: String? = nil) throws -> URL {
        try AppIndexStorage.prepare(root: root.path, overrideDirectory: override, bundleURL: app,
            executableURL: app.appendingPathComponent("Contents/MacOS/AnyFile"), home: home)
    }

    func testFirstLaunchKeepsIndexOutsideBundleAndReusesItAcrossVersions() throws {
        try fixture { home, app, source in
            let target = try prepare(source, home: home, app: app)
            XCTAssertEqual(target.deletingLastPathComponent().deletingLastPathComponent(), app.deletingLastPathComponent())
            XCTAssertFalse(FileManager.default.fileExists(atPath: app.path))
            let first = try PersistentIndexStore(directory: target).rebuild(root: source.path)
            let newApp = app.deletingLastPathComponent().appendingPathComponent("AnyFile 0.2.29.app")
            let reopened = try prepare(source, home: home, app: newApp)
            XCTAssertEqual(reopened.resolvingSymlinksInPath().path, target.resolvingSymlinksInPath().path)
            XCTAssertEqual(try PersistentIndexStore(directory: reopened).status().token, first.token)
        }
    }

    func testLegacyStoreMovesWithCompleteContentsAndReopensWithoutRebuilding() throws {
        try fixture { home, app, source in
            let old = AppIndexStorage.legacyDirectory(root: source.path, home: home)
            let original = try PersistentIndexStore(directory: old).rebuild(root: source.path)
            let before = try PersistentIndexStore(directory: old).load()
            let dbBytes = try Data(contentsOf: old.appendingPathComponent("manifest.sqlite"))
            let target = try prepare(source, home: home, app: app)
            XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
            XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("manifest.sqlite")), dbBytes)
            let after = try PersistentIndexStore(directory: target).load()
            XCTAssertEqual(after.manifest.token, original.token)
            XCTAssertEqual(after.manifest.entryCount, before.manifest.entryCount)
            XCTAssertEqual(after.manifest.root, source.path)
        }
    }

    func testActiveLegacyWriterPreventsMigrationUntilItStops() throws {
        try fixture { home, app, source in
            let old = AppIndexStorage.legacyDirectory(root: source.path, home: home)
            try PersistentIndexStore(directory: old).rebuild(root: source.path)
            var writer: IndexWriter? = try IndexWriter(directory: old)
            try withExtendedLifetime(writer) {
                XCTAssertThrowsError(try prepare(source, home: home, app: app)) { error in
                    XCTAssertTrue(String(describing: error).contains("older version is still using the index"))
                }
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: old.appendingPathComponent("manifest.sqlite").path))
            writer = nil
            let target = try prepare(source, home: home, app: app)
            XCTAssertEqual(try PersistentIndexStore(directory: target).status().entryCount, 1)
        }
    }

    func testPreviousAdjacentBrandMigratesBeforeOlderHomeIndex() throws {
        try fixture { home, app, source in
            let adjacent = app.deletingLastPathComponent().appendingPathComponent("EverythingMacIndex")
                .appendingPathComponent(AppIndexStorage.key(for: source.path))
            let current = try PersistentIndexStore(directory: adjacent).rebuild(root: source.path)
            let older = AppIndexStorage.legacyDirectory(root: source.path, home: home)
            try PersistentIndexStore(directory: older).rebuild(root: source.path)
            let target = try prepare(source, home: home, app: app)
            XCTAssertEqual(target.deletingLastPathComponent().lastPathComponent, "AnyFileIndex")
            XCTAssertEqual(try PersistentIndexStore(directory: target).load().manifest.token, current.token)
            XCTAssertFalse(FileManager.default.fileExists(atPath: adjacent.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: older.path))
        }
    }

    func testMovedResidentIndexKeepsIdentityAndResumesWithoutFullScan() throws {
        try fixture { home, app, source in
            let old = AppIndexStorage.legacyDirectory(root: source.path, home: home)
            let first = try ResidentIndex(store: PersistentIndexStore(directory: old), root: source.path)
            let identity = first.status().identitySession
            XCTAssertEqual(first.status().fullScans, 1)
            first.stop()
            let checkpoint: RecoveryState = try {
                let database = try ManifestDatabase(path: old.appendingPathComponent("manifest.sqlite").path, writable: false)
                return try XCTUnwrap(database.recoveryHeader())
            }()
            let target = try prepare(source, home: home, app: app)
            let active = try RootBinding.capture(source.path)
            let resumed = try ResidentIndex(store: PersistentIndexStore(directory: target), root: source.path)
            defer { resumed.stop() }
            let diagnostic = try String(decoding: JSONEncoder().encode(checkpoint), as: UTF8.self)
                + " active=" + String(decoding: JSONEncoder().encode(active), as: UTF8.self)
                + " age=\(Date().timeIntervalSince(checkpoint.lastFullScan)) " + resumed.status().recovery
            XCTAssertEqual(resumed.status().fullScans, 0, diagnostic)
            XCTAssertEqual(resumed.status().identitySession, identity)
            XCTAssertEqual(try resumed.view().0.count, 1)
            XCTAssertNil(resumed.status().lastError)
        }
    }

    func testExistingAdjacentIndexIsNeverReplacedByLegacyIndex() throws {
        try fixture { home, app, source in
            let target = try prepare(source, home: home, app: app)
            let current = try PersistentIndexStore(directory: target).rebuild(root: source.path)
            let old = AppIndexStorage.legacyDirectory(root: source.path, home: home)
            try PersistentIndexStore(directory: old).rebuild(root: source.path)
            XCTAssertEqual(try prepare(source, home: home, app: app).resolvingSymlinksInPath().path,
                target.resolvingSymlinksInPath().path)
            XCTAssertEqual(try PersistentIndexStore(directory: target).status().token, current.token)
            XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))
        }
    }

    func testExplicitDatabaseOverrideSkipsDefaultDirectoryAndLegacyMigration() throws {
        try fixture { home, app, source in
            let old = AppIndexStorage.legacyDirectory(root: source.path, home: home)
            try PersistentIndexStore(directory: old).rebuild(root: source.path)
            let override = app.deletingLastPathComponent().appendingPathComponent("custom")
            XCTAssertEqual(try prepare(source, home: home, app: app, override: override.path).resolvingSymlinksInPath().path,
                override.resolvingSymlinksInPath().path)
            XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: app.deletingLastPathComponent().appendingPathComponent("AnyFileIndex").path))
        }
    }

    func testCrossVolumeCopyPreservesWALAndSegmentsButNotSocketAndLocks() throws {
        try fixture { home, app, source in
            let old = AppIndexStorage.legacyDirectory(root: source.path, home: home)
            let original = try PersistentIndexStore(directory: old).rebuild(root: source.path)
            let target = app.deletingLastPathComponent().appendingPathComponent("copied")
            let database = try ManifestDatabase(path: old.appendingPathComponent("manifest.sqlite").path, writable: true)
            try database.execute("PRAGMA wal_autocheckpoint=0")
            try database.execute("CREATE TABLE migration_probe (value INTEGER)")
            try database.execute("INSERT INTO migration_probe VALUES (123)")
            let wal = try Data(contentsOf: old.appendingPathComponent("manifest.sqlite-wal"))
            XCTAssertGreaterThan(wal.count, 32)
            try FileManager.default.createSymbolicLink(at: old.appendingPathComponent("service.sock"), withDestinationURL: source)
            try withExtendedLifetime(database) { try AppIndexStorage.copyAcrossVolumes(from: old, to: target) }
            XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("manifest.sqlite-wal")), wal)
            XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))
            for name in ["service.sock", "writer.lock", "readers.lock"] {
                XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent(name).path))
            }
            let copied = try ManifestDatabase(path: target.appendingPathComponent("manifest.sqlite").path, writable: false)
            XCTAssertEqual(try copied.scalarInt("SELECT value FROM migration_probe"), 123)
            XCTAssertEqual(try PersistentIndexStore(directory: target).load().manifest.token, original.token)
        }
    }

    func testFailedCopyLeavesOriginalIntactAndNoPartialPublishedIndex() throws {
        try fixture { home, app, source in
            let old = AppIndexStorage.legacyDirectory(root: source.path, home: home)
            try PersistentIndexStore(directory: old).rebuild(root: source.path)
            try FileManager.default.createSymbolicLink(at: old.appendingPathComponent("bad.emseg"), withDestinationURL: source)
            let target = app.deletingLastPathComponent().appendingPathComponent("copied")
            XCTAssertThrowsError(try AppIndexStorage.copyAcrossVolumes(from: old, to: target))
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: old.appendingPathComponent("manifest.sqlite").path))
            let children = try FileManager.default.contentsOfDirectory(atPath: app.deletingLastPathComponent().path)
            XCTAssertFalse(children.contains { $0.hasPrefix(".migration-") })
        }
    }
}
