import Foundation
import MarkdownCore

final class ChangeTracker {
    struct Mark: Identifiable, Equatable {
        var id = UUID()
        var kind: ChangeKind
        var range: NSRange
        var wordRanges: [NSRange]
        var deletedText: String
        var sourceHash: String?
        var created: Date
        var visited: Bool
        var firstSeen: Date?

        init(
            id: UUID = UUID(),
            kind: ChangeKind,
            range: NSRange,
            wordRanges: [NSRange] = [],
            deletedText: String = "",
            created: Date = Date(),
            visited: Bool = false,
            firstSeen: Date? = nil,
            sourceHash: String? = nil
        ) {
            self.id = id
            self.kind = kind
            self.range = range
            self.wordRanges = wordRanges
            self.deletedText = deletedText
            self.created = created
            self.visited = visited
            self.firstSeen = firstSeen
            self.sourceHash = sourceHash
        }
    }

    /// Expiry is what keeps this a review queue instead of an archive: a
    /// document rewritten wholesale and reopened an hour later would otherwise
    /// be a wall of highlight, which is the same as no highlight at all.
    var lifetime: TimeInterval = 600
    var dwell: TimeInterval = 1.5

    private(set) var marks: [Mark] = []
    var onChange: (() -> Void)?
    var onReviewed: (() -> Void)?

    private var fadeTimer: Timer?

    deinit { fadeTimer?.invalidate() }

    var isEmpty: Bool { marks.isEmpty }
    var count: Int { marks.count }

    /// jumps to one may read `marks` directly.
    var decoratedMarks: [Mark] {
        let cutoff = Date().addingTimeInterval(-lifetime)
        return marks.filter { $0.created > cutoff }
    }

    var unreadMarks: [Mark] {
        decoratedMarks.filter { !$0.visited }
    }

    var unreadCount: Int { unreadMarks.count }

    func apply(
        hunks: [ChangeHunk],
        newText: String = "",
        oldText: String = ""
    ) {
        let now = Date()
        let newNS = newText as NSString
        let newLength = newNS.length
        let oldNS = oldText as NSString
        let carried = Dictionary(
            marks.map { (MarkIdentity($0), $0) },
            uniquingKeysWith: { first, _ in first }
        )

        let fresh = hunks.map { hunk -> Mark in
            let range = newText.isEmpty
                ? hunk.newRange
                : TextDiff.anchorRange(for: hunk, inNewTextOfLength: newLength)
            let deleted = hunk.kind == .deleted && hunk.oldRange.upperBound <= oldNS.length
                ? oldNS.substring(with: hunk.oldRange)
                : ""
            let sourceHash: String?
            if hunk.kind == .deleted {
                sourceHash = DocumentIO.contentHash(deleted)
            } else if !newText.isEmpty, hunk.newRange.location >= 0, hunk.newRange.upperBound <= newLength {
                sourceHash = DocumentIO.contentHash(newNS.substring(with: hunk.newRange))
            } else {
                sourceHash = nil
            }
            var mark = Mark(
                kind: hunk.kind, range: range, wordRanges: hunk.wordRanges,
                deletedText: deleted, created: now, sourceHash: sourceHash
            )
            if let previous = carried[MarkIdentity(mark)] {
                mark.id = previous.id
                mark.created = previous.created
                mark.visited = previous.visited
                mark.firstSeen = previous.firstSeen
            }
            return mark
        }

        marks = fresh.sorted { $0.range.location < $1.range.location }
        scheduleFadeCheck()
        onChange?()
    }

    func clear() {
        let hadMarks = !marks.isEmpty
        marks.removeAll()
        fadeTimer?.invalidate()
        fadeTimer = nil
        if hadMarks { onChange?() }
        onReviewed?()
    }

    func reset() {
        guard !marks.isEmpty else { return }
        marks.removeAll()
        fadeTimer?.invalidate()
        fadeTimer = nil
        onChange?()
    }

    struct PersistedRange: Codable, Equatable {
        var location: Int
        var length: Int

        init(_ range: NSRange) {
            location = range.location
            length = range.length
        }

        var range: NSRange { NSRange(location: location, length: length) }
    }

    struct PersistedMark: Codable, Equatable {
        var id: UUID
        var kind: String
        var range: PersistedRange
        var wordRanges: [PersistedRange]
        var deletedText: String
        var created: Date
        var visited: Bool
        var sourceHash: String? = nil
    }

    var persistedMarks: [PersistedMark] {
        marks.map {
            PersistedMark(
                id: $0.id,
                kind: $0.kind.rawValue,
                range: PersistedRange($0.range),
                wordRanges: $0.wordRanges.map(PersistedRange.init),
                deletedText: $0.deletedText,
                created: $0.created,
                visited: $0.visited,
                sourceHash: $0.sourceHash
            )
        }
    }

    func merge(persisted: [PersistedMark], allowLegacy: Bool = false) {
        guard !persisted.isEmpty, !marks.isEmpty else { return }
        let stored = Dictionary(
            persisted.map { (MarkIdentity(kind: $0.kind, range: $0.range.range, sourceHash: $0.sourceHash), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var changed = false
        for index in marks.indices {
            let mark = marks[index]
            let legacy = MarkIdentity(kind: mark.kind.rawValue, range: mark.range, sourceHash: nil)
            guard let match = stored[MarkIdentity(mark)] ?? (allowLegacy ? stored[legacy] : nil) else { continue }
            marks[index].id = match.id
            marks[index].created = match.created
            marks[index].visited = match.visited
            changed = changed || match.visited
        }
        if changed { onChange?() }
    }

    func adjust(forEditIn range: NSRange, delta: Int) {
        guard !marks.isEmpty else { return }
        let before = marks.count
        marks = marks.compactMap { mark in
            var mark = mark
            if mark.range.upperBound <= range.location {
                return mark
            }
            if mark.range.location >= range.upperBound {
                mark.range.location += delta
                mark.wordRanges = mark.wordRanges.map {
                    NSRange(location: $0.location + delta, length: $0.length)
                }
                return mark
            }
            return nil  // overlapped by the edit
        }
        if marks.count != before { onChange?() }
    }

    func next(after offset: Int) -> Mark? {
        let marks = decoratedMarks
        return marks.first { $0.range.location > offset } ?? marks.first
    }

    func previous(before offset: Int) -> Mark? {
        let marks = decoratedMarks
        return marks.last { $0.range.upperBound < offset } ?? marks.last
    }

    func markVisited(_ id: UUID) {
        guard let index = marks.firstIndex(where: { $0.id == id }), !marks[index].visited else { return }
        marks[index].visited = true
        onChange?()
    }

    func noteVisibleRange(_ visible: NSRange, now: Date = Date()) {
        guard !marks.isEmpty else { return }
        var changed = false
        for index in marks.indices {
            let isOnScreen = NSIntersectionRange(marks[index].range, visible).length > 0
                || marks[index].range.touches(offset: visible.location)
            if isOnScreen {
                guard !marks[index].visited else { continue }
                guard let seen = marks[index].firstSeen else {
                    marks[index].firstSeen = now
                    continue
                }
                if now.timeIntervalSince(seen) >= dwell {
                    marks[index].visited = true
                    changed = true
                }
            } else if marks[index].firstSeen != nil, !marks[index].visited {
                marks[index].visited = true
                changed = true
            }
        }
        if changed { onChange?() }
    }

    private struct MarkIdentity: Hashable {
        let kind: String
        let range: NSRange
        let sourceHash: String?

        init(kind: String, range: NSRange, sourceHash: String?) {
            self.kind = kind
            self.range = range
            self.sourceHash = sourceHash
        }

        init(_ mark: Mark) {
            self.init(kind: mark.kind.rawValue, range: mark.range, sourceHash: mark.sourceHash)
        }
    }

    private func scheduleFadeCheck() {
        fadeTimer?.invalidate()
        guard !marks.isEmpty else { return }
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.dropExpiredMarks()
            if self.marks.isEmpty {
                self.fadeTimer?.invalidate()
                self.fadeTimer = nil
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        fadeTimer = timer
    }

    @discardableResult
    func dropExpiredMarks(now: Date = Date()) -> Bool {
        let cutoff = now.addingTimeInterval(-lifetime)
        let before = marks.count
        marks.removeAll { $0.created <= cutoff }
        guard marks.count != before else { return false }
        onChange?()
        return true
    }
}
