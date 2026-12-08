import AppKit
import Foundation
import SearchCore
import AnyFileRuntime

do {
    let options = try AppOptions(Array(CommandLine.arguments.dropFirst()))
    if options.service {
        try runIndexService(options)
    } else {
        let configuration: BackgroundConfiguration
        if let root = options.root, let directory = options.directory {
            // Explicit, isolated scope for diagnostics; this does not register a
            // login item or modify the person's saved background configuration.
            configuration = BackgroundConfiguration(root: root, directory: directory,
                limit: options.limit, build: IndexerExecutable.build)
        } else {
            guard options.root == nil && options.directory == nil else {
                throw SearchError.invalidRequest("A background diagnostic needs both --root and --db")
            }
            configuration = try BackgroundConfiguration.load(from: IndexerExecutable.configurationURL)
        }
        try configuration.validate()
        let app = NSApplication.shared
        let delegate = BackgroundAgentDelegate(configuration: configuration)
        app.setActivationPolicy(.accessory); app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
} catch {
    fputs("AnyFile indexer: \(error)\n", stderr)
    exit(1)
}
