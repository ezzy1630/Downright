import Foundation

public enum ASTDiff {
    public static func dirtySet(old: ParsedDocument?, new: ParsedDocument) -> DirtySet {
        guard let old else { return .wholesale }
        // Canonically equivalent strings can have different source offsets.
        if old.text.utf16.elementsEqual(new.text.utf16) { return .none }

        let oldTop = old.root.children
        let newTop = new.root.children
        let larger = Swift.max(oldTop.count, newTop.count)
        if larger > 0, abs(oldTop.count - newTop.count) * 2 > larger { return .wholesale }

        var ranges: [NSRange] = []
        guard reconcile(old: oldTop, new: newTop, into: &ranges, oldText: old.text as NSString, newText: new.text as NSString) else { return .wholesale }
        return DirtySet(ranges: coalesce(ranges), isWholesale: false)
    }

    private static func reconcile(
        old: [MDBlock], new: [MDBlock], into ranges: inout [NSRange], oldText: NSString, newText: NSString
    ) -> Bool {
        var first = 0
        while first < old.count, first < new.count,
              old[first].subtreeHash == new[first].subtreeHash { first += 1 }
        var oldEnd = old.count, newEnd = new.count
        while oldEnd > first, newEnd > first,
              old[oldEnd - 1].subtreeHash == new[newEnd - 1].subtreeHash {
            oldEnd -= 1
            newEnd -= 1
        }
        guard first < oldEnd || first < newEnd else { return true }
        guard let script = Myers.diff(
            old[first..<oldEnd].map(\.subtreeHash),
            new[first..<newEnd].map(\.subtreeHash)
        ) else {
            return false
        }

        var oldRun: [MDBlock] = []
        var newRun: [MDBlock] = []

        func flush() {
            pair(old: oldRun, new: newRun, into: &ranges, oldText: oldText, newText: newText)
            oldRun.removeAll(keepingCapacity: true)
            newRun.removeAll(keepingCapacity: true)
        }

        for step in script {
            switch step {
            case .equal:
                flush()
            case .delete(let index):
                oldRun.append(old[first + index])
            case .insert(let index):
                newRun.append(new[first + index])
            }
        }
        flush()
        return true
    }

    private static func pair(
        old: [MDBlock], new: [MDBlock], into ranges: inout [NSRange], oldText: NSString, newText: NSString
    ) {
        for index in new.indices {
            guard index < old.count else {
                ranges.append(new[index].range)
                continue
            }
            let before = old[index], after = new[index]
            let sameKind = BlockIdentifier.discriminator(before.content)
                == BlockIdentifier.discriminator(after.content)
            let sameContainerSemantics = containerSemanticsMatch(
                before.content,
                after.content
            )
            if sameKind,
               sameContainerSemantics,
               !before.children.isEmpty,
               !after.children.isEmpty {
                var nested: [NSRange] = []
                if reconcile(old: before.children, new: after.children, into: &nested, oldText: oldText, newText: newText) {
                    if SubtreeHasher.frameworkHash(before, in: oldText)
                        != SubtreeHasher.frameworkHash(after, in: newText) {
                        ranges.append(after.range)
                    }
                    ranges.append(contentsOf: nested)
                    continue
                }
            }
            ranges.append(after.range)
        }
    }

    private static func containerSemanticsMatch(
        _ old: BlockContent,
        _ new: BlockContent
    ) -> Bool {
        switch (old, new) {
        case let (.callout(oldKind, oldTitle), .callout(newKind, newTitle)):
            return oldKind == newKind && oldTitle == newTitle
        case let (
            .list(oldOrdered, oldStart, oldTight, oldMarker),
            .list(newOrdered, newStart, newTight, newMarker)
        ):
            return oldOrdered == newOrdered
                && oldStart == newStart
                && oldTight == newTight
                && oldMarker == newMarker
        case let (.listItem(oldOrdinal, oldBox), .listItem(newOrdinal, newBox)):
            return oldOrdinal == newOrdinal && oldBox?.isChecked == newBox?.isChecked
        case let (.footnoteDefinition(oldID), .footnoteDefinition(newID)):
            return oldID == newID
        default:
            return true
        }
    }

    private static func coalesce(_ ranges: [NSRange]) -> [NSRange] {
        guard ranges.count > 1 else { return ranges }
        let sorted = ranges.sorted { $0.location < $1.location }
        var out: [NSRange] = [sorted[0]]
        for range in sorted.dropFirst() {
            if range.location <= out[out.count - 1].upperBound {
                out[out.count - 1] = out[out.count - 1].union(range)
            } else {
                out.append(range)
            }
        }
        return out
    }
}
