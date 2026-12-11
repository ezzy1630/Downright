import Foundation

final class JumpHistory {
    struct Entry: Equatable {
        var url: URL?
        var offset: Int
        var label: String
        var anchor: ScrollAnchor? = nil
    }

    private(set) var entries: [Entry] = []
    private var index: Int = -1
    private let limit = 100

    var canGoBack: Bool { index > 0 }
    var canGoForward: Bool { index >= 0 && index < entries.count - 1 }
    var current: Entry? { index >= 0 && index < entries.count ? entries[index] : nil }

    func record(from: Entry?, to: Entry) {
        if let from, index < 0 || entries.isEmpty {
            entries = [from]
            index = 0
        } else if let from, let current, (current.url != from.url || abs(current.offset - from.offset) > 40) {
            entries[index] = from
        }

        if index < entries.count - 1 {
            entries.removeSubrange((index + 1)...)
        }
        entries.append(to)
        if entries.count > limit {
            entries.removeFirst(entries.count - limit)
        }
        index = entries.count - 1
    }

    func goBack(accept: (Entry) -> Bool = { _ in true }) -> Entry? {
        guard canGoBack, accept(entries[index - 1]) else { return nil }
        index -= 1
        return entries[index]
    }

    func goForward(accept: (Entry) -> Bool = { _ in true }) -> Entry? {
        guard canGoForward, accept(entries[index + 1]) else { return nil }
        index += 1
        return entries[index]
    }

    func updateCurrent(_ entry: Entry) {
        guard index >= 0, index < entries.count else { return }
        entries[index] = entry
    }

    func clear() {
        entries.removeAll()
        index = -1
    }
}
