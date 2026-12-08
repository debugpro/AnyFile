import Foundation
import Darwin
import AnyFileProtocol

/// Shared bundle/configuration layout. The indexer has a separate executable,
/// but still belongs to the exact containing copy of AnyFile.
public enum IndexerExecutable {
    public static var hostBundle: Bundle {
        if Bundle.main.bundleIdentifier == "local.anyfile.app.indexer" {
            let host = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
            return Bundle(url: host) ?? Bundle.main
        }
        return Bundle.main
    }

    public static var configurationURL: URL {
        hostBundle.bundleURL.deletingLastPathComponent()
            .appendingPathComponent("AnyFileIndex/background-service.json")
    }

    public static var build: String {
        hostBundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "development"
    }

    public static func locate(bundleURL: URL = Bundle.main.bundleURL,
                              executableURL: URL = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])) throws -> URL {
        let url: URL
        if bundleURL.pathExtension == "app" {
            url = bundleURL.appendingPathComponent("Contents/Library/LoginItems/AnyFileIndexer.app/Contents/MacOS/AnyFileIndexer")
        } else {
            // SwiftPM diagnostics run the products side by side outside a bundle.
            url = executableURL.deletingLastPathComponent().appendingPathComponent("AnyFileIndexer")
        }
        guard FileManager.default.isExecutableFile(atPath: url.path),
              url.resolvingSymlinksInPath() != executableURL.resolvingSymlinksInPath() else {
            throw SearchError.invalidRequest("AnyFile's background indexer is missing. Download and extract a fresh copy of AnyFile, then open it again. For source builds, build both AnyFile and AnyFileIndexer.")
        }
        return url
    }

    /// Keep the original --index-service / --background-agent diagnostic entry
    /// points without linking the worker engine into the GUI. execv preserves
    /// the PID, parent ownership and termination behavior; no shell is involved.
    public static func forward(arguments: [String]) throws -> Never {
        let executable = try locate()
        let values = ([executable.path] + arguments).map { strdup($0) }
        defer { for value in values { free(value) } }
        guard values.allSatisfy({ $0 != nil }) else { throw POSIXError(.ENOMEM) }
        var argv = values + [nil]
        let failure = argv.withUnsafeMutableBufferPointer { buffer -> Int32 in
            _ = execv(executable.path, buffer.baseAddress!)
            return errno
        }
        throw SearchError.invalidRequest("Cannot start AnyFile's indexer: \(String(cString: strerror(failure)))")
    }
}
