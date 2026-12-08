import AppKit
import Foundation
import AnyFileProtocol
import AnyFileRuntime

do {
    let options = try AppOptions(Array(CommandLine.arguments.dropFirst()))
    if options.service {
        try runIndexService(options)
    } else if options.backgroundAgent {
        try IndexerExecutable.forward(arguments: Array(CommandLine.arguments.dropFirst()))
    } else {
        AppPreferences.migrateSearchScope()
        let app = NSApplication.shared
        let delegate = AppDelegate(options: options)
        app.setActivationPolicy(.regular)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
} catch {
    fputs("AnyFile: \(error)\n", stderr)
    exit(1)
}
