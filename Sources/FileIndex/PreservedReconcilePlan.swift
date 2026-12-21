import Foundation
import Darwin

/// Proves which immutable subtrees can be preserved across a forced background
/// reconciliation without losing any filesystem change. Every preserved subtree
/// is verified both BEFORE scanning and AGAIN BEFORE committing the new snapshot.
struct PreservedReconcilePlan {
    struct SealedRootEvidence: Equatable {
        let source: String
        let fsid0: Int32
        let fsid1: Int32
        let flags: UInt32
        let blocks: UInt64
    }
    struct PathStatFS: Equatable {
        let filesystem: String
        let source: String
        let fsid0: Int32
        let fsid1: Int32
        let flags: UInt32
        let files: UInt64
        let blocks: UInt64
    }

    static let empty = PreservedReconcilePlan(paths: [], nodeCount: 0, readOnlyMounts: [],
        readOnlyAccess: [:], sealedRoot: nil, sealedAccess: [:],
        captureMounts: ReadOnlyVolumePolicy.mounts,
        captureStatFS: PreservedReconcilePlan.statFS,
        captureAccess: ReadOnlyVolumePolicy.access)

    let paths: [String]
    let nodeCount: Int
    let readOnlyMounts: Set<String>
    let readOnlyAccess: [String: [ReadOnlyVolumePolicy.Access]]
    let sealedRoot: SealedRootEvidence?
    let sealedAccess: [String: [ReadOnlyVolumePolicy.Access]]
    private let captureMounts: () throws -> [ReadOnlyVolumePolicy.Mount]
    private let captureStatFS: (String) -> PathStatFS?
    private let captureAccess: (String) -> [ReadOnlyVolumePolicy.Access]?

    var isEmpty: Bool { paths.isEmpty }

    static func statFS(_ path: String) -> PathStatFS? {
        var fs = statfs()
        guard statfs(path, &fs) == 0 else { return nil }
        func string<T>(_ field: inout T) -> String {
            withUnsafePointer(to: &field) {
                $0.withMemoryRebound(to: CChar.self, capacity: MemoryLayout<T>.size) { String(cString: $0) }
            }
        }
        return PathStatFS(filesystem: string(&fs.f_fstypename), source: string(&fs.f_mntfromname),
            fsid0: fs.f_fsid.val.0, fsid1: fs.f_fsid.val.1, flags: fs.f_flags,
            files: fs.f_files, blocks: fs.f_blocks)
    }

    private static func captureSealedRoot(mounts: [ReadOnlyVolumePolicy.Mount],
                                          captureStatFS: (String) -> PathStatFS?) -> SealedRootEvidence? {
        guard let fs = captureStatFS("/"), fs.filesystem == "apfs" else { return nil }
        let required = UInt32(MNT_RDONLY | MNT_LOCAL | MNT_ROOTFS | MNT_SNAPSHOT)
        guard fs.flags & required == required else { return nil }
        let hasWritableAlias = mounts.contains { mount in
            mount.writable && (mount.source == fs.source ||
                (mount.fsid0 == fs.fsid0 && mount.fsid1 == fs.fsid1))
        }
        guard !hasWritableAlias else { return nil }
        return SealedRootEvidence(source: fs.source, fsid0: fs.fsid0, fsid1: fs.fsid1,
            flags: fs.flags, blocks: fs.blocks)
    }

    private static func matchesIndexedEntry(_ entry: TreeEntry, access: ReadOnlyVolumePolicy.Access) -> Bool {
        guard entry.metadata.isDirectory,
              entry.metadata.mode == access.mode,
              entry.metadata.inode == access.object.inode,
              entry.metadata.device == access.object.device else { return false }
        if let observation = entry.observation, observation.object != access.object { return false }
        return true
    }

    static func capture(root: String, prior: IncrementalTree, validatedReadOnlyMounts: Set<String>,
                        limit: Int, minSealedSubtreeEntries: Int = 100,
                        aliases: [(physical: String, logical: String)] = WholeDiskLayout.aliases,
                        captureMounts: @escaping () throws -> [ReadOnlyVolumePolicy.Mount] = ReadOnlyVolumePolicy.mounts,
                        captureStatFS: @escaping (String) -> PathStatFS? = PreservedReconcilePlan.statFS,
                        captureAccess: @escaping (String) -> [ReadOnlyVolumePolicy.Access]? = ReadOnlyVolumePolicy.access) -> PreservedReconcilePlan {
        guard !prior.coverage.reachedLimit, prior.entries.count < limit else { return .empty }
        let exclusions = Set(prior.coverage.excludedPaths)
        var candidates: [(path: String, node: UInt32)] = []
        var keptMounts = Set<String>()
        var mountAccess: [String: [ReadOnlyVolumePolicy.Access]] = [:]

        // 1. Verified static read-only submounts (e.g. CoreSimulator read-only APFS images).
        for mount in validatedReadOnlyMounts.sorted() {
            guard mount != root, inside(mount, root),
                  !exclusions.contains(where: { inside(mount, $0) || inside($0, mount) }),
                  prior.hasCompleteReadOnlyCoverage(mount), !prior.hasKnownUncertainty(mount),
                  let local = prior.entries.localNode(at: mount), let node = UInt32(exactly: local),
                  let entry = prior.entries.entry(atNode: local),
                  let access = captureAccess(mount), let head = access.first,
                  matchesIndexedEntry(entry, access: head) else { continue }
            keptMounts.insert(mount)
            mountAccess[mount] = access
            candidates.append((mount, node))
        }

        // 2. Sealed read-only APFS root snapshot subtrees (macOS Signed System Volume),
        //    strictly excluding every firmlink and every non-root active mount.
        var sealedEvidence: SealedRootEvidence?
        var sealedAccess: [String: [ReadOnlyVolumePolicy.Access]] = [:]
        if root == "/", let mounts = try? captureMounts(),
           let sealed = captureSealedRoot(mounts: mounts, captureStatFS: captureStatFS) {
            let nonRootMounts = mounts.filter { $0.path != "/" }
            func overlapsFirmlinkOrMount(_ path: String) -> Bool {
                aliases.contains { inside($0.logical, path) || inside(path, $0.logical) } ||
                nonRootMounts.contains { inside($0.path, path) || inside(path, $0.path) }
            }
            func isInsideFirmlinkOrMount(_ path: String) -> Bool {
                aliases.contains { inside(path, $0.logical) } ||
                nonRootMounts.contains { inside(path, $0.path) }
            }
            func walkSealedContainer(parentNode: UInt32, parentPath: String, depth: Int) {
                for child in prior.entries.directChildNodes(of: parentNode) {
                    guard let entry = prior.entries.entry(atNode: UInt64(child)),
                          entry.metadata.isDirectory else { continue }
                    let name = prior.entries.name(atNode: child)
                    let path = parentPath == "/" ? "/" + name : parentPath + "/" + name
                    if exclusions.contains(where: { inside(path, $0) }) { continue }
                    if keptMounts.contains(where: { inside(path, $0) }) { continue }
                    let containsExclusionOrMount = exclusions.contains(where: { inside($0, path) }) ||
                        keptMounts.contains(where: { inside($0, path) })
                    if overlapsFirmlinkOrMount(path) || containsExclusionOrMount {
                        // A sealed container such as /System, /System/Library, or /usr
                        // contains firmlinks, exclusions, or submounts below it; descend to find
                        // its pure sealed children, never into a firmlink or submount itself.
                        if depth < 2 && !isInsideFirmlinkOrMount(path),
                           let fs = captureStatFS(path),
                           fs.source == sealed.source, fs.fsid0 == sealed.fsid0,
                           fs.fsid1 == sealed.fsid1, fs.flags == sealed.flags {
                            walkSealedContainer(parentNode: child, parentPath: path, depth: depth + 1)
                        }
                        continue
                    }
                    guard prior.hasCompleteReadOnlyCoverage(path), !prior.hasKnownUncertainty(path),
                          let fs = captureStatFS(path),
                          fs.source == sealed.source, fs.fsid0 == sealed.fsid0,
                          fs.fsid1 == sealed.fsid1, fs.flags == sealed.flags,
                          let access = captureAccess(path), let head = access.first,
                          matchesIndexedEntry(entry, access: head) else { continue }
                    let count = prior.entries.subtreePresentCount(at: child)
                    guard count >= minSealedSubtreeEntries else { continue }
                    sealedAccess[path] = access
                    candidates.append((path, child))
                }
            }
            walkSealedContainer(parentNode: 0, parentPath: "/", depth: 0)
            if !sealedAccess.isEmpty { sealedEvidence = sealed }
        }

        guard !candidates.isEmpty else { return .empty }
        candidates.sort { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
        var selected: [(path: String, node: UInt32)] = []
        for item in candidates {
            if selected.last.map({ inside(item.path, $0.path) }) == true { continue }
            selected.append(item)
        }
        var total = 0
        for item in selected { total += prior.entries.subtreePresentCount(at: item.node) }
        guard total > 0, total < limit else { return .empty }
        let selectedPaths = selected.map(\.path)
        let selectedSet = Set(selectedPaths)
        return PreservedReconcilePlan(
            paths: selectedPaths,
            nodeCount: total,
            readOnlyMounts: keptMounts.intersection(selectedSet),
            readOnlyAccess: mountAccess.filter { selectedSet.contains($0.key) },
            sealedRoot: sealedEvidence,
            sealedAccess: sealedAccess.filter { selectedSet.contains($0.key) },
            captureMounts: captureMounts,
            captureStatFS: captureStatFS,
            captureAccess: captureAccess)
    }

    func verify(validatedReadOnlyMounts: Set<String>,
                replayedPaths: Set<String>,
                shallowDirectories: Set<String>) -> Bool {
        guard !paths.isEmpty else { return true }
        for path in paths {
            let parent = (path as NSString).deletingLastPathComponent
            if replayedPaths.contains(where: { inside($0, path) || inside(path, $0) }) { return false }
            if shallowDirectories.contains(where: { inside($0, path) || $0 == parent }) { return false }
        }
        for mount in readOnlyMounts {
            guard validatedReadOnlyMounts.contains(mount),
                  captureAccess(mount) == readOnlyAccess[mount] else { return false }
        }
        if let expectedRoot = sealedRoot {
            guard let mounts = try? captureMounts(),
                  let currentRoot = Self.captureSealedRoot(mounts: mounts, captureStatFS: captureStatFS),
                  currentRoot == expectedRoot else { return false }
            let nonRootMounts = mounts.filter { $0.path != "/" }
            for (path, expectedAccess) in sealedAccess {
                if nonRootMounts.contains(where: { inside($0.path, path) || inside(path, $0.path) }) { return false }
                guard let fs = captureStatFS(path),
                      fs.source == expectedRoot.source, fs.fsid0 == expectedRoot.fsid0,
                      fs.fsid1 == expectedRoot.fsid1, fs.flags == expectedRoot.flags,
                      captureAccess(path) == expectedAccess else { return false }
            }
        }
        return true
    }
}
