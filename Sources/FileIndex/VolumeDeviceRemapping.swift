import Foundation

/// An immutable, injective device-number translation for a single recovery.
/// This view must be durably rebased before any live delta is committed: otherwise
/// old base records and new deltas could use colliding device-number namespaces.
final class DeviceNumberTranslation {
    let devices: [UInt64: UInt64]
    var changesNumbers: Bool { devices.contains { $0.key != $0.value } }
    init(_ devices: [UInt64: UInt64]) throws {
        guard !devices.isEmpty, Set(devices.values).count == devices.count,
              devices.keys.allSatisfy({ $0 <= UInt32.max }),
              devices.values.allSatisfy({ $0 <= UInt32.max }) else {
            throw invalidIndex("ambiguous recovered device numbers")
        }
        self.devices = devices
    }
    func metadata(_ value: EntryMetadata) -> EntryMetadata {
        guard let device = devices[value.device], device != value.device else { return value }
        return EntryMetadata(device: device, inode: value.inode, size: value.size,
            modificationSeconds: value.modificationSeconds, modificationNanoseconds: value.modificationNanoseconds,
            mode: value.mode)
    }
    func entry(_ value: TreeEntry) -> TreeEntry {
        let updated = metadata(value.metadata)
        guard updated.device != value.metadata.device else { return value }
        let observation = value.observation.map { observed -> EntryObservation in
            let o = observed.object
            return EntryObservation(object: ObjectObservation(device: updated.device, inode: o.inode,
                birthSeconds: o.birthSeconds, birthNanoseconds: o.birthNanoseconds,
                generation: o.generation, type: o.type), links: observed.links)
        }
        return TreeEntry(kind: value.kind, metadata: updated, observation: observation)
    }
}

/// Only device renumbering is accepted. Mount layout, volume/journal UUIDs,
/// root object identity and policy must still match; missing information fails
/// closed. No event cursor is advanced by this operation.
struct VolumeDeviceRemapping {
    let translation: DeviceNumberTranslation
    let binding: RootBinding
    let checkpoint: VolumeEventCheckpoint

    init(saved: RecoveryState, currentBinding: RootBinding, current: VolumeEventScope) throws {
        guard saved.version == 1, saved.hostScope == nil, let previous = saved.volumeCheckpoint,
              previous.scope.root == current.root, previous.scope.storage == current.storage,
              previous.scope.exclusions == current.exclusions, previous.scope.rescanPaths == current.rescanPaths,
              previous.scope.volumes.count == current.volumes.count,
              Self.sameBinding(saved.binding, currentBinding) else {
            throw invalidIndex("device remap requires unchanged volume scope")
        }
        var devices: [UInt64: UInt64] = [:]
        func bind(_ old: UInt64, _ new: UInt64) throws {
            if let bound = devices[old], bound != new { throw invalidIndex("one device split across recovered volumes") }
            devices[old] = new
        }
        try bind(UInt64(UInt32(bitPattern: saved.binding.device)), UInt64(UInt32(bitPattern: currentBinding.device)))
        let mounted = Dictionary(grouping: current.volumes, by: \.mount)
        guard mounted.count == current.volumes.count else { throw invalidIndex("duplicate recovered mount") }
        for old in previous.scope.volumes {
            guard let peers = mounted[old.mount], peers.count == 1, let new = peers.first,
                  old.filesystem == new.filesystem, old.flags == new.flags,
                  old.volumeUUID == new.volumeUUID, old.journalUUID == new.journalUUID,
                  Self.sameObject(old.object, new.object),
                  old.object.device == UInt64(UInt32(bitPattern: old.device)),
                  new.object.device == UInt64(UInt32(bitPattern: new.device)) else {
                throw invalidIndex("volume changed during device remap")
            }
            if old.device != new.device, old.volumeUUID?.isEmpty != false {
                throw invalidIndex("renumbered volume lacks durable identity")
            }
            switch (old.binding, new.binding) {
            case let (a?, b?):
                guard Self.sameBinding(a, b), a.device == old.device, b.device == new.device else {
                    throw invalidIndex("journal binding changed during device remap")
                }
            case (nil, nil): break
            default: throw invalidIndex("volume journal availability changed")
            }
            try bind(old.object.device, new.object.device)
        }
        translation = try DeviceNumberTranslation(devices)
        binding = currentBinding
        checkpoint = VolumeEventCheckpoint(scope: current, cursors: previous.cursors)
        let keys = Set(current.volumes.compactMap { $0.binding == nil ? nil : $0.key })
        guard !keys.isEmpty, Set(previous.cursors.keys) == keys else { throw invalidIndex("device remap cursor namespaces differ") }
    }
    private static func sameObject(_ a: ObjectObservation, _ b: ObjectObservation) -> Bool {
        a.canCorrelateMove && b.canCorrelateMove && a.inode == b.inode &&
            a.birthSeconds == b.birthSeconds && a.birthNanoseconds == b.birthNanoseconds &&
            a.generation == b.generation && a.type == b.type
    }
    private static func sameBinding(_ a: RootBinding, _ b: RootBinding) -> Bool {
        a.root == b.root && a.mount == b.mount && a.relativeRoot == b.relativeRoot &&
            !a.volumeUUID.isEmpty && a.volumeUUID == b.volumeUUID && a.journalUUID == b.journalUUID &&
            a.object.device == UInt64(UInt32(bitPattern: a.device)) &&
            b.object.device == UInt64(UInt32(bitPattern: b.device)) && sameObject(a.object, b.object)
    }
}
