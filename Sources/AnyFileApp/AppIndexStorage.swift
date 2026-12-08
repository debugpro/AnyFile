import Foundation
import CryptoKit
import Darwin
import AnyFileProtocol

enum AppIndexStorage {
    static func key(for root: String) -> String {
        SHA256.hash(data: Data(root.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Keep mutable data beside the signed bundle, never inside its Contents.
    static func directory(root: String, bundleURL: URL, executableURL: URL) -> URL {
        let parent = bundleURL.pathExtension.lowercased() == "app"
            ? bundleURL.deletingLastPathComponent() : executableURL.deletingLastPathComponent()
        return parent.appendingPathComponent("AnyFileIndex", isDirectory: true)
            .appendingPathComponent(key(for: root), isDirectory: true).standardizedFileURL
    }

    static func legacyDirectory(root: String, home: URL) -> URL {
        home.appendingPathComponent("Library/Application Support/EverythingMac/GUI", isDirectory: true)
            .appendingPathComponent(key(for: root), isDirectory: true)
    }

    static func prepare(root: String, overrideDirectory: String?,
                        bundleURL: URL = Bundle.main.bundleURL,
                        executableURL: URL = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]),
                        home: URL = FileManager.default.homeDirectoryForCurrentUser) throws -> URL {
        let manager = FileManager.default
        if let overrideDirectory {
            let target = URL(fileURLWithPath: overrideDirectory, isDirectory: true).standardizedFileURL
            try manager.createDirectory(at: target, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            return target
        }
        let target = directory(root: root, bundleURL: bundleURL, executableURL: executableURL)
        let parent = target.deletingLastPathComponent()
        do {
            try manager.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            throw SearchError.invalidRequest("Cannot save the index beside AnyFile: \(parent.path). Move the app to a writable folder and open it again. \(error.localizedDescription)")
        }
        let socket = target.resolvingSymlinksInPath().appendingPathComponent("service.sock").path
        guard socket.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) else {
            throw SearchError.invalidRequest("The app location is too long for an index connection. Move AnyFile to a shorter path and open it again: \(parent.path)")
        }
        // Different app versions in the same folder must not migrate simultaneously.
        let migration = try lock(parent.appendingPathComponent("\(key(for: root)).migration.lock"),
            message: "Another copy of AnyFile is preparing the index. Quit other copies and try again.")
        defer { close(migration) }
        if manager.fileExists(atPath: target.path) {
            try requireDirectory(target)
            return target
        }
        let adjacentLegacy = parent.deletingLastPathComponent()
            .appendingPathComponent("EverythingMacIndex", isDirectory: true)
            .appendingPathComponent(key(for: root), isDirectory: true)
        let legacy = [adjacentLegacy, legacyDirectory(root: root, home: home)].first {
            manager.fileExists(atPath: $0.appendingPathComponent("manifest.sqlite").path)
        }
        if let legacy {
            try requireDirectory(legacy)
            // Move only a quiescent store, including its SQLite WAL and immutable
            // segments. A running old helper must never be copied or relocated.
            let writer = try lock(legacy.appendingPathComponent("writer.lock"),
                message: "An older version is still using the index. Quit the older app and open AnyFile again.")
            defer { close(writer) }
            let reader = try lock(legacy.appendingPathComponent("readers.lock"),
                message: "The old index is still being read. Quit other copies and open AnyFile again.")
            defer { close(reader) }
            if rename(legacy.path, target.path) != 0 {
                let code = errno
                guard code == EXDEV else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: target.path])
                }
                try copyAcrossVolumes(from: legacy, to: target)
            } else {
                try synchronizeDirectory(parent)
                try synchronizeDirectory(legacy.deletingLastPathComponent())
            }
        } else {
            try manager.createDirectory(at: target, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        return target
    }

    private static func requireDirectory(_ url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw SearchError.invalidRequest("The index location must be a folder: \(url.path)")
        }
    }

    private static func lock(_ url: URL, message: String) throws -> Int32 {
        let fd = open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: url.path]) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(fd); throw SearchError.invalidRequest("Invalid index lock file: \(url.path)")
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd); throw SearchError.invalidRequest(message)
        }
        return fd
    }

    /// The destination becomes visible only after the complete copy succeeds.
    /// Leave the source intact across volumes, so interruption cannot lose it.
    static func copyAcrossVolumes(from source: URL, to target: URL) throws {
        let manager = FileManager.default
        let staging = target.deletingLastPathComponent().appendingPathComponent(".migration-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: staging) }
        for url in try manager.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) {
            let name = url.lastPathComponent
            guard name == "manifest.sqlite" || name == "manifest.sqlite-wal" ||
                    name.hasSuffix(".emseg") || name.hasSuffix(".emdelta") else { continue }
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                throw SearchError.invalidRequest("Cannot migrate an invalid index file: \(url.path)")
            }
            let copied = staging.appendingPathComponent(name)
            try manager.copyItem(at: url, to: copied)
            let fd = open(copied.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            let synced = fsync(fd) == 0 && fcntl(fd, F_FULLFSYNC) == 0
            let code = errno
            close(fd)
            guard synced else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
        }
        try synchronizeDirectory(staging)
        try manager.moveItem(at: staging, to: target)
        try synchronizeDirectory(target.deletingLastPathComponent())
    }

    private static func synchronizeDirectory(_ url: URL) throws {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    }
}
