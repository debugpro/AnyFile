import Darwin

/// Value-semantic bytes for one hierarchy page. Keeping the COW object separate
/// from its allocation avoids placing an Array header in every page-sized byte
/// buffer. Borrowed views retain the allocation; mutation always detaches first.
struct HierarchyNameArena: RandomAccessCollection {
    typealias Index = Int
    typealias Element = UInt8
    private final class Storage {
        let bytes: UnsafeMutablePointer<UInt8>
        let capacity: Int
        var count = 0
        init(minimum: Int) {
            precondition(minimum > 0)
            guard let raw = malloc(minimum) else { fatalError("Unable to allocate hierarchy names") }
            capacity = malloc_size(raw)
            precondition(capacity >= minimum)
            bytes = raw.bindMemory(to: UInt8.self, capacity: capacity)
        }
        deinit { bytes.deinitialize(count: count); free(bytes) }
    }
    private var storage: Storage?
    init() {}
    var startIndex: Int { 0 }
    var endIndex: Int { storage?.count ?? 0 }
    var count: Int { endIndex }
    var capacity: Int { storage?.capacity ?? 0 }
    func index(after index: Int) -> Int { index + 1 }
    func index(before index: Int) -> Int { index - 1 }
    subscript(index: Int) -> UInt8 {
        precondition(index >= 0 && index < count)
        return storage!.bytes[index]
    }
    func withUnsafeBufferPointer<R>(_ body: (UnsafeBufferPointer<UInt8>) throws -> R) rethrows -> R {
        guard let storage else { return try body(UnsafeBufferPointer(start: nil, count: 0)) }
        return try withExtendedLifetime(storage) {
            try body(UnsafeBufferPointer(start: storage.bytes, count: storage.count))
        }
    }
    func withContiguousStorageIfAvailable<R>(_ body: (UnsafeBufferPointer<UInt8>) throws -> R) rethrows -> R? {
        try withUnsafeBufferPointer(body)
    }
    private mutating func makeUnique(minimum: Int, grow: Bool) {
        let unique = isKnownUniquelyReferenced(&storage)
        let oldCapacity = capacity
        guard !unique || minimum > oldCapacity else { return }
        var desired = Swift.max(64, minimum)
        if oldCapacity >= minimum { desired = oldCapacity }
        else if grow && oldCapacity <= Int.max - oldCapacity / 2 {
            desired = Swift.max(desired, oldCapacity + oldCapacity / 2)
        }
        let replacement = Storage(minimum: desired)
        if let old = storage {
            replacement.bytes.initialize(from: old.bytes, count: old.count)
            replacement.count = old.count
        }
        storage = replacement
    }
    mutating func reserveCapacity(_ minimum: Int) {
        precondition(minimum >= 0)
        if minimum > 0 { makeUnique(minimum: minimum, grow: false) }
    }
    mutating func append<C: Collection>(contentsOf bytes: C) where C.Element == UInt8 {
        let added = bytes.count
        guard added > 0 else { return }
        precondition(count <= Int.max - added)
        let required = count + added
        makeUnique(minimum: required, grow: true)
        let destination = storage!, start = destination.bytes.advanced(by: destination.count)
        let copied = bytes.withContiguousStorageIfAvailable { source -> Bool in
            start.initialize(from: source.baseAddress!, count: added)
            return true
        } ?? false
        if !copied {
            var offset = 0
            for byte in bytes { start.advanced(by: offset).initialize(to: byte); offset += 1 }
            precondition(offset == added)
        }
        destination.count = required
    }
    /// Seal a newly filled hierarchy page once, not after every filename edit.
    mutating func trimCapacity() {
        guard let old = storage else { return }
        if old.count == 0 { storage = nil; return }
        guard old.capacity > malloc_good_size(old.count) else { return }
        let replacement = Storage(minimum: old.count)
        replacement.bytes.initialize(from: old.bytes, count: old.count)
        replacement.count = old.count
        storage = replacement
    }
}
