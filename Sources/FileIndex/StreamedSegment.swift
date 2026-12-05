import Foundation
import Darwin
import CryptoKit
import SearchCore

/// A private, immutable, durable staging inode. The lock prevents another writer
/// reclaiming it if the original service stops while its worker is still alive.
/// Publication hard-links it before rename, so failed transactions can retry.
final class StagedSegment {
    let url: URL
    private var descriptor: Int32
    private(set) var byteCount = 0
    init(directory: URL, write body: (SegmentOutput) throws -> Void) throws {
        (url, descriptor) = try Self.create(directory)
        do {
            let output = try SegmentOutput(descriptor: descriptor)
            try body(output)
            byteCount = try output.finish()
        } catch {
            unlink(url.path); close(descriptor); descriptor = -1
            throw error
        }
    }
    /// Section writers use positional output; the staging owner still enforces
    /// the same inode lease, failure cleanup and durability before publication.
    init(directory: URL, rawWrite body: (Int32) throws -> Int) throws {
        (url, descriptor) = try Self.create(directory)
        do {
            let count = try body(descriptor)
            var info = stat()
            guard count > 0, fstat(descriptor, &info) == 0, info.st_size == count else {
                throw invalidIndex("staging section length mismatch")
            }
            guard fsync(descriptor) == 0, fcntl(descriptor, F_FULLFSYNC) == 0 else {
                throw posixError("Synchronize staging section segment")
            }
            byteCount = count
        } catch {
            unlink(url.path); close(descriptor); descriptor = -1
            throw error
        }
    }
    private static func create(_ directory: URL) throws -> (URL, Int32) {
        // Close the create-before-flock race with reclamation. The global lease
        // is released immediately after the inode lock, before any encoding.
        let lease = try ReaderLease(directory: directory)
        return try withExtendedLifetime(lease) {
            let url = directory.appendingPathComponent(UUID().uuidString + ".emstage")
            let fd = open(url.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw posixError("Create staging segment") }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                let error = posixError("Lock staging segment"); unlink(url.path); close(fd); throw error
            }
            return (url, fd)
        }
    }
    deinit {
        if descriptor >= 0 { unlink(url.path); close(descriptor) }
    }
}

/// A 64 KiB output buffer and incremental checksum; no complete payload Data.
final class SegmentOutput {
    private let descriptor: Int32
    private var buffer = Data()
    private var hash = SHA256()
    private var count = 40
    private var finished = false
    init(descriptor: Int32) throws {
        self.descriptor = descriptor
        buffer.reserveCapacity(65_536)
        var header = Segment.magic; header.append(Data(repeating: 0, count: 32))
        try header.withUnsafeBytes { try writeAll($0) }
    }
    func append(_ bytes: UnsafeRawBufferPointer) throws {
        precondition(!finished)
        var offset = 0
        while offset < bytes.count {
            let length = min(65_536 - buffer.count, bytes.count - offset)
            buffer.append(contentsOf: bytes[offset..<offset + length]); offset += length
            if buffer.count == 65_536 { try flush() }
        }
    }
    func integer<T: FixedWidthInteger>(_ value: T) throws {
        var little = value.littleEndian
        try withUnsafeBytes(of: &little, append)
    }
    private func writeAll(_ bytes: UnsafeRawBufferPointer) throws {
        var offset = 0
        while offset < bytes.count {
            let written = write(descriptor, bytes.baseAddress! + offset, bytes.count - offset)
            if written < 0 && errno == EINTR { continue }
            guard written > 0 else { throw posixError("Write staging segment") }
            offset += written
        }
    }
    private func flush() throws {
        guard !buffer.isEmpty else { return }
        hash.update(data: buffer)
        try buffer.withUnsafeBytes { try writeAll($0) }
        count += buffer.count; buffer.removeAll(keepingCapacity: true)
    }
    func finish() throws -> Int {
        precondition(!finished)
        try flush()
        let digest = Array(hash.finalize())
        try digest.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let written = pwrite(descriptor, bytes.baseAddress! + offset, bytes.count - offset, off_t(8 + offset))
                if written < 0 && errno == EINTR { continue }
                guard written > 0 else { throw posixError("Write staging checksum") }
                offset += written
            }
        }
        guard fsync(descriptor) == 0, fcntl(descriptor, F_FULLFSYNC) == 0 else { throw posixError("Synchronize staging segment") }
        finished = true
        return count
    }
}

extension Segment {
    static func stage(pages: [FilePage], root: String, directory: URL,
                      profile: (([String: Double]) -> Void)? = nil) throws -> StagedSegment {
        let began = monotonicMilliseconds()
        let columns = try ColumnArchiveStream(segments: pages.map(\.search))
        let parents = PageParentResolver(pages: pages, root: root)
        var columnsAt = began, parentsAt = began, metadataAt = began
        let file = try StagedSegment(directory: directory) { output in
            try output.integer(UInt64(columns.byteCount))
            try columns.write(to: output.append)
            columnsAt = monotonicMilliseconds()
            try output.integer(UInt64(columns.count))
            var globalRow = 0
            var previousParent: String?, previousRow: UInt32 = .max
            for page in pages {
                var chunk = BinaryWriter()
                for row in page.paths.indices {
                    let prefix = page.paths.parent(at: row)
                    if previousParent == nil || !recoveryPathEqual(previousParent!, prefix) {
                        previousRow = try parents.row(for: prefix, before: globalRow)
                        previousParent = prefix
                    }
                    chunk.integer(previousRow); globalRow += 1
                }
                try chunk.data.withUnsafeBytes(output.append)
            }
            parentsAt = monotonicMilliseconds()
            try output.integer(UInt64(columns.count))
            for page in pages {
                var chunk = BinaryWriter()
                for row in page.entries.indices {
                    let item = page.entries.metadata(at: row)
                    chunk.integer(item.device); chunk.integer(item.inode); chunk.integer(item.size)
                    chunk.integer(item.modificationSeconds); chunk.integer(item.modificationNanoseconds); chunk.integer(item.mode)
                }
                try chunk.data.withUnsafeBytes(output.append)
            }
            metadataAt = monotonicMilliseconds()
        }
        profile?(["columns": columnsAt - began, "parents": parentsAt - columnsAt,
                  "metadata": metadataAt - parentsAt, "sync": monotonicMilliseconds() - metadataAt])
        return file
    }
}

/// Resolve each changed parent prefix against the existing sorted pages. Only
/// page start coordinates survive; no global directory-to-full-path dictionary.
struct PageParentResolver {
    let pages: [FilePage]
    let root: String
    let starts: [Int]
    init(pages: [FilePage], root: String) {
        self.pages = pages; self.root = root
        var starts: [Int] = [], count = 0
        for page in pages { starts.append(count); count += page.paths.count }
        self.starts = starts
    }
    func row(for prefix: String, before row: Int) throws -> UInt32 {
        if recoveryPathEqual(prefix, root == "/" ? "" : root) { return .max }
        var prefix = prefix
        return try prefix.withUTF8 { bytes in
            var lo = 0, hi = pages.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if pages[mid].paths.compare(at: pages[mid].paths.count - 1, utf8: bytes) < 0 { lo = mid + 1 } else { hi = mid }
            }
            guard lo < pages.count else { throw invalidIndex("streamed page missing parent") }
            let page = pages[lo], start = starts[lo]
            lo = 0; hi = page.paths.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if page.paths.compare(at: mid, utf8: bytes) < 0 { lo = mid + 1 } else { hi = mid }
            }
            guard lo < page.paths.count, start + lo < row,
                  page.paths.compare(at: lo, utf8: bytes) == 0, page.entries.metadata(at: lo).isDirectory else {
                throw invalidIndex("streamed page missing or invalid parent")
            }
            return UInt32(start + lo)
        }
    }
}
