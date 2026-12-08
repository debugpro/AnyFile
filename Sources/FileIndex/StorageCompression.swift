import Foundation
import Darwin
import SearchCore

/// A storage-only replacement. Logical bytes and the manifest's filename stay
/// identical, so readers opening either inode observe the same generation.
struct PreparedStorageCompression {
    let sourceName: String
    let sourceDevice: dev_t
    let sourceInode: ino_t
    let file: StagedSegment
    let mapped: ValidatedMappedBase

    static func eligible(_ manifest: IndexManifest, directory: URL) -> Bool {
        guard manifest.usesMappedBase, manifest.segmentBytes >= 4 * 1024 * 1024,
              !CompressionControl.shared.isStopping, FilesystemCompression.supports(directory, cloning: true) else { return false }
        var info = stat()
        return lstat(directory.appendingPathComponent(manifest.segment).path, &info) == 0 &&
            info.st_mode & S_IFMT == S_IFREG && info.st_size == manifest.segmentBytes &&
            info.st_flags & UInt32(UF_COMPRESSED) == 0
    }
    init?(manifest: IndexManifest, directory: URL, control: CompressionControl) throws {
        guard !control.isStopping, Self.eligible(manifest, directory: directory) else { return nil }
        let source = directory.appendingPathComponent(manifest.segment)
        var original = stat()
        guard lstat(source.path, &original) == 0, original.st_size == manifest.segmentBytes else { return nil }
        let staged: StagedSegment
        do { staged = try StagedSegment(cloning: source, directory: directory, expected: original) }
        catch let error as NSError where error.domain == NSPOSIXErrorDomain &&
            [ENOTSUP, ENOSYS, EXDEV, ENOENT].contains(Int32(error.code)) { return nil }
        guard !control.isStopping, staged.tryFilesystemCompression(digestRange: MappedBaseFormat.digestRange,
            copy: { control.copy($0, to: $1) }), !control.isStopping else { return nil }
        mapped = try MappedBaseFormat.decode(ReadOnlyMapping(url: staged.url, expectedBytes: staged.byteCount).bytes)
        sourceName = manifest.segment; sourceDevice = original.st_dev; sourceInode = original.st_ino
        file = staged
    }
}
