import Foundation
import Darwin
import FileIndex
import SearchCore
import AnyFileRuntime

func runIndexService(_ options: AppOptions) throws {
    let (root, directory, parent) = try options.serviceOwner()
    // Also covers an app crash or SIGKILL. Register before opening the index, then recheck
    // to close the race between the initial parent check and source activation.
    let owner = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: .global(qos: .utility))
    owner.setEventHandler { kill(getpid(), SIGTERM) }
    owner.resume()
    defer { owner.cancel() }
    guard getppid() == parent else { return }
    let index = try ResidentIndex(store: PersistentIndexStore(directory: URL(fileURLWithPath: directory)), root: root,
        limit: options.limit, reconcileSeconds: root == "/" ? 3600 : 300, backgroundStartup: true, forceReconcile: options.reconcile, persistenceSeconds: 180)
    defer { index.stop() }
    try withExtendedLifetime(owner) { try serveResident(index, directory: URL(fileURLWithPath: directory)) }
}
