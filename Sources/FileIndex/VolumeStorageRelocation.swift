import Foundation

/// A storage path change is a policy change, not a new event namespace. Accept
/// only that single exclusion replacement, with unchanged roots, mounts and
/// journals. The caller must repair both affected locations before saving this
/// checkpoint; ignoring the path difference alone would retain stale results.
struct VolumeStorageRelocation {
    let previousStorage: String
    let checkpoint: VolumeEventCheckpoint

    init(saved: RecoveryState, binding: RootBinding, current: VolumeEventScope,
         manifest: IndexManifest, limit: Int, currentEventIDs: [String: UInt64]) throws {
        guard let previous = saved.volumeCheckpoint,
              previous.scope.storage != current.storage,
              previous.scope.root == current.root,
              previous.scope.volumes == current.volumes,
              previous.scope.rescanPaths == current.rescanPaths,
              previous.scope.storage != current.root, current.storage != current.root,
              previous.scope.exclusions.contains(previous.scope.storage),
              Set(previous.scope.exclusions.filter { $0 != previous.scope.storage } + [current.storage]) == Set(current.exclusions),
              saved.canResumeVolumes(binding: binding, scope: previous.scope, manifest: manifest,
                  limit: limit, currentEventIDs: currentEventIDs) else {
            throw invalidIndex("storage relocation requires unchanged roots, volumes, journals and event cursors")
        }
        previousStorage = previous.scope.storage
        checkpoint = VolumeEventCheckpoint(scope: current, cursors: previous.cursors)
    }
}
