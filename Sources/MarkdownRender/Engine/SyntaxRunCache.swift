import Foundation

/// Memoises `BuiltinSyntaxHighlighter` output.
final class SyntaxRunCache {
    private struct Key: Hashable {
        var language: String
        var length: Int
        var hash: Int
    }

    private struct Entry {
        var code: String
        var runs: [SyntaxRun]
        var stamp: UInt64
    }

    private var entries: [Key: Entry] = [:]
    private var stamp: UInt64 = 0
    private let capacity: Int
    private let lock = NSLock()

    init(capacity: Int = 256) { self.capacity = capacity }

    func runs(for code: String, language: String?) -> [SyntaxRun] {
        let key = Key(language: language ?? "", length: (code as NSString).length, hash: code.hashValue)
        lock.lock()
        defer { lock.unlock() }
        stamp &+= 1
        if var hit = entries[key], hit.code == code {
            hit.stamp = stamp
            entries[key] = hit
            return hit.runs
        }
        let runs = BuiltinSyntaxHighlighter.shared.highlight(code, language: language)
        entries[key] = Entry(code: code, runs: runs, stamp: stamp)
        if entries.count > capacity { evict() }
        return runs
    }

    func removeAll() {
        lock.lock()
        entries.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    private func evict() {
        let victims = entries.sorted { $0.value.stamp < $1.value.stamp }.prefix(capacity / 4)
        for (key, _) in victims { entries.removeValue(forKey: key) }
    }
}
