import Foundation

/// Bounded transient reuse for immutable batch coordinates. The builder runs
/// outside the lock; concurrent misses may duplicate work but cannot mix keys.
/// Budget counts UTF-8 payload, separately from fixed key/String slot overhead.
final class CoordinatePathCache {
    private let lock = NSLock()
    private let maximumBytes: Int
    private let slotMask: Int
    private var keys: [Int]
    private var values: [String?]
    private var totalBytes = 0
    init(slots: Int = 256, maximumBytes: Int = 64 * 1024) {
        precondition(slots > 0 && slots & (slots - 1) == 0 && maximumBytes >= 0)
        self.maximumBytes = maximumBytes; self.slotMask = slots - 1
        keys = [Int](repeating: -1, count: slots)
        values = [String?](repeating: nil, count: slots)
    }
    var retainedUTF8Bytes: Int {
        lock.lock(); defer { lock.unlock() }
        return totalBytes
    }
    func value(at index: Int, build: () -> String) -> String {
        precondition(index >= 0)
        let slot = index & slotMask
        lock.lock()
        if keys[slot] == index, let value = values[slot] { lock.unlock(); return value }
        lock.unlock()
        let value = build(), bytes = value.utf8.count
        guard bytes <= maximumBytes else { return value }
        lock.lock(); defer { lock.unlock() }
        if keys[slot] == index, let retained = values[slot] { return retained }
        totalBytes -= values[slot]?.utf8.count ?? 0
        values[slot] = nil; keys[slot] = -1
        if totalBytes > maximumBytes - bytes {
            for i in keys.indices { keys[i] = -1; values[i] = nil }
            totalBytes = 0
        }
        values[slot] = value; keys[slot] = index; totalBytes += bytes
        return value
    }
}
