import Foundation
import Darwin
import AnyFileProtocol

/// The configuration lives beside the existing index, outside the signed bundle.
/// A generation identifies the exact service to which a GUI may attach.
public struct BackgroundConfiguration: Codable, Equatable {
    public var version = 1
    public var generation = UUID()
    public var root: String
    public var directory: String
    public var limit: Int
    public var build: String

    public init(root: String, directory: String, limit: Int, build: String) {
        self.root = root; self.directory = directory; self.limit = limit; self.build = build
    }

    public func validate() throws {
        guard version == 1, root.hasPrefix("/"), directory.hasPrefix("/"),
              !root.contains("\0"), !directory.contains("\0"),
              (1...20_000_000).contains(limit) else {
            throw SearchError.invalidRequest("Invalid background index configuration")
        }
    }

    public func matches(root: String, directory: URL, limit: Int, build: String) -> Bool {
        self.root == root && self.directory == directory.path && self.limit == limit && self.build == build
    }

    public static func load(from url: URL) throws -> Self {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw SearchError.invalidRequest("Background indexing has not been configured for this copy of AnyFile") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0, info.st_size <= 65_536 else {
            throw SearchError.invalidRequest("Invalid background configuration file")
        }
        let value = try JSONDecoder().decode(Self.self, from: handle.readToEnd() ?? Data())
        try value.validate()
        return value
    }

    public func save(to url: URL) throws {
        try validate()
        let parent = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(parent.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            throw SearchError.invalidRequest("Background configuration requires a private folder owned by this user")
        }
        let temporary = parent.appendingPathComponent(".background-\(UUID().uuidString)")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw SearchError.invalidRequest("Cannot save background configuration") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try handle.write(contentsOf: JSONEncoder().encode(self))
        try handle.synchronize()
        guard rename(temporary.path, url.path) == 0 else {
            throw SearchError.invalidRequest("Cannot replace background configuration")
        }
    }
}
