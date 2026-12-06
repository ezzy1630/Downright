import Foundation

/// Stamp-ordered LRU cache shared by the syntax-run, image and decoration
/// program caches. Entries evict least-recently-used first until both the
/// count limit and the total cost limit hold. A value whose own cost exceeds
/// the cost budget is not retained (`store` returns false).
final class StampedLRUCache<Key: Hashable, Value> {
    private struct Entry {
        var value: Value
        var cost: Int
        var stamp: UInt64
    }

    private let countLimit: Int
    private let totalCostLimit: Int
    private let costOf: (Value) -> Int
    private var entries: [Key: Entry] = [:]
    private var totalCost = 0
    private var stamp: UInt64 = 0
    private let lock = NSLock()

    init(countLimit: Int, totalCostLimit: Int = Int.max, cost: @escaping (Value) -> Int = { _ in 1 }) {
        self.countLimit = max(1, countLimit)
        self.totalCostLimit = max(1, totalCostLimit)
        self.costOf = cost
    }

    /// Touching lookup. `valid` lets a caller reject a hash hit (for example
    /// a syntax cache comparing the stored source before trusting the key).
    func value(for key: Key, valid: (Value) -> Bool = { _ in true }) -> Value? {
        lock.lock()
        defer { lock.unlock() }
        guard var hit = entries[key], valid(hit.value) else { return nil }
        stamp &+= 1
        hit.stamp = stamp
        entries[key] = hit
        return hit.value
    }

    @discardableResult
    func store(_ value: Value, for key: Key, extraCost: Int = 0) -> Bool {
        let cost = costOf(value) + extraCost
        guard cost <= totalCostLimit else { return false }
        lock.lock()
        stamp &+= 1
        if let replaced = entries.updateValue(Entry(value: value, cost: cost, stamp: stamp), forKey: key) {
            totalCost -= replaced.cost
        }
        totalCost += cost
        trimLocked()
        lock.unlock()
        return true
    }

    func removeAll() {
        lock.lock()
        entries.removeAll(keepingCapacity: true)
        totalCost = 0
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    private func trimLocked() {
        while entries.count > countLimit || totalCost > totalCostLimit {
            guard let victim = entries.min(by: { $0.value.stamp < $1.value.stamp }) else { return }
            entries.removeValue(forKey: victim.key)
            totalCost -= victim.value.cost
        }
    }
}
