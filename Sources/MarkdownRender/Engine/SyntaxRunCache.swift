import Foundation

/// Memoises `BuiltinSyntaxHighlighter` output.
///
/// Highlighting is the one genuinely expensive step in decoration, and a
/// keystroke in a paragraph must never re-lex the code blocks around it.  The
/// cache is keyed by content, so a code block that moves because text above it
/// changed is still a hit (§3.5, §12).
final class SyntaxRunCache {
    private struct Key: Hashable {
        var language: String
        var length: Int
        var hash: Int
    }

    private struct Entry {
        var code: String
        var runs: [SyntaxRun]
    }

    private let cache: StampedLRUCache<Key, Entry>

    init(capacity: Int = 256) {
        cache = StampedLRUCache(countLimit: capacity)
    }

    func runs(for code: String, language: String?, highlighter: BuiltinSyntaxHighlighter) -> [SyntaxRun] {
        let key = Key(language: language ?? "", length: (code as NSString).length, hash: code.hashValue)
        // The stored code is compared, not trusted to the hash — a collision
        // would otherwise colour one block with another's grammar.
        if let hit = cache.value(for: key, valid: { $0.code == code }) {
            return hit.runs
        }
        let runs = highlighter.highlight(code, language: language)
        cache.store(Entry(code: code, runs: runs), for: key)
        return runs
    }

    func removeAll() {
        cache.removeAll()
    }
}
