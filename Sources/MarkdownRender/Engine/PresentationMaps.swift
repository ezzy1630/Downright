// Authored by Claude Code as directed by Brad Nicholas <70774+bradn@users.noreply.github.com>
import AppKit
import MarkdownCore

struct BaseDisplayMaps {
    var hidden: [NSRange]
    var hardWrapRanges: [NSRange]
    var hardWrapSubstitutions: [DisplaySubstitution]
    var logical: DisplayMap
}

enum PresentationMaps {
    static func base(
        document: ParsedDocument,
        engine: DecorationEngine,
        styleSheet: StyleSheet,
        policy: DecorationPolicy,
        excluding excludedRange: NSRange?,
        reflowHardWrappedParagraphs: Bool,
        preserveSoftLineBreaks: Bool = false,
        text source: NSString,
        paragraphIndex: ParagraphIndex,
        inlineImages: InlineImageContext? = nil,
        joinsHTMLParagraphs: Bool = false
    ) -> BaseDisplayMaps {
        var hidden = engine.hiddenRanges(document: document, caret: nil, selections: [])
        if let focus = excludedRange {
            hidden.removeAll { NSIntersectionRange($0, focus).length > 0 }
        }
        let lineBreakSubstitutions = policy.rendersFragments
            ? Self.safeHTMLLineBreakSubstitutions(in: document, excluding: excludedRange)
            : []
        if !lineBreakSubstitutions.isEmpty {
            hidden = Self.removingOverlaps(
                hidden, with: lineBreakSubstitutions.map(\.sourceRange)
            )
        }

        let mathRanges = policy.rendersFragments
            ? InlineMathDisplay.ranges(in: document).filter { range in
                guard let focus = excludedRange else { return true }
                return NSIntersectionRange(range, focus).length == 0
            }
            : []
        hidden = Self.removingOverlaps(hidden, with: mathRanges)
        let mathSubstitutions = policy.rendersFragments
            ? InlineMathDisplay.substitutions(
                in: document, styleSheet: styleSheet, excluding: excludedRange)
            : []

        let inlineImageItems: [InlineImageDisplay.Item]
        if policy.rendersFragments, let inlineImages {
            inlineImageItems = InlineImageDisplay.items(
                in: document, includesRemoteHTML: inlineImages.remoteImageLoader != nil,
                joinsHTMLParagraphs: joinsHTMLParagraphs
            ).filter { item in
                guard let focus = excludedRange else { return true }
                return NSIntersectionRange(item.range, focus).length == 0
            }
        } else {
            inlineImageItems = []
        }
        inlineImages?.items = inlineImageItems
        hidden = Self.removingOverlaps(hidden, with: inlineImageItems.map(\.range))
        let inlineImageSubstitutions = inlineImages.map {
            InlineImageDisplay.substitutions(for: inlineImageItems, context: $0, styleSheet: styleSheet)
        } ?? []

        let footnoteReferences = policy.hidesInlineMarkers
            ? FootnoteReferenceDisplay.references(in: document).filter { reference in
                guard let focus = excludedRange else { return true }
                return NSIntersectionRange(reference.range, focus).length == 0
            }
            : []
        hidden = Self.removingOverlaps(hidden, with: footnoteReferences.map(\.range))
        let footnoteSubstitutions = policy.hidesInlineMarkers
            ? FootnoteReferenceDisplay.substitutions(
                in: document, styleSheet: styleSheet, excluding: excludedRange
            )
            : []

        let plan: HardWrapReflow.Plan
        let reflowsMarkdown = policy.rendersFragments
            && (reflowHardWrappedParagraphs || preserveSoftLineBreaks)
            && Self.containsHardWrappedParagraph(in: document, text: source)
        let joinsHTML = joinsHTMLParagraphs && policy.rendersFragments
            && Self.containsMultilineHTMLParagraph(in: document, text: source)
        if reflowsMarkdown || joinsHTML {
            plan = HardWrapReflow.plan(
                document: document,
                text: source,
                hiddenRanges: hidden,
                paragraphs: paragraphIndex,
                enabled: reflowsMarkdown,
                softBreak: preserveSoftLineBreaks ? .lineBreak : .space,
                joinsHTMLParagraphs: joinsHTML
            )
        } else {
            plan = HardWrapReflow.Plan(ranges: [], substitutions: [])
        }
        let hardWrapSubstitutions = plan.substitutions.filter(\.isHardWrapReflow)
        let logical = DisplayMap(
            paragraphs: paragraphIndex,
            substitutions: hidden.map(DisplaySubstitution.hide)
                + mathSubstitutions
                + inlineImageSubstitutions
                + footnoteSubstitutions
                + lineBreakSubstitutions
                + hardWrapSubstitutions
        )
        return BaseDisplayMaps(
            hidden: hidden,
            hardWrapRanges: plan.ranges,
            hardWrapSubstitutions: hardWrapSubstitutions,
            logical: logical
        )
    }

    static func containsHardWrappedParagraph(
        in document: ParsedDocument,
        text: NSString
    ) -> Bool {
        var found = false
        document.root.walk { block in
            guard !found, case .paragraph = block.content, block.range.length > 0 else { return }
            found = text.rangeOfCharacter(
                from: .newlines,
                options: [],
                range: block.range
            ).location != NSNotFound
        }
        return found
    }

    static func containsMultilineHTMLParagraph(in document: ParsedDocument, text: NSString) -> Bool {
        var found = false
        document.root.walk { block in
            guard !found, let html = block.safeHTML else { return }
            found = HardWrapReflow.isParagraphLike(block, html: html, text: text)
        }
        return found
    }

    static func safeHTMLLineBreakSubstitutions(
        in document: ParsedDocument,
        excluding excludedRange: NSRange?
    ) -> [DisplaySubstitution] {
        var substitutions: [DisplaySubstitution] = []
        document.root.walk { block in
            guard let html = block.safeHTML, html.isSafe else { return }
            for annotation in html.annotations {
                let replacementRange: NSRange
                let replacementText: String
                switch annotation.kind {
                case .lineBreak:
                    guard annotation.range.length > 0 else { continue }
                    replacementRange = annotation.range
                    replacementText = "\n"
                case .details:
                    guard let opening = annotation.tagRanges.first,
                          opening.length > 0 else { continue }
                    replacementRange = opening
                    if case .details(let open) = annotation.kind {
                        replacementText = open ? "▾" : "▸"
                    } else {
                        continue
                    }
                case .tableRow:
                    guard let closing = annotation.tagRanges.last,
                          closing.length > 0 else { continue }
                    replacementRange = closing
                    replacementText = "\n"
                default:
                    continue
                }
                if let excludedRange,
                   NSIntersectionRange(replacementRange, excludedRange).length > 0 {
                    continue
                }
                let replacement = NSAttributedString(string:
                    replacementText + String(repeating: "\u{200B}", count: replacementRange.length - 1)
                )
                substitutions.append(DisplaySubstitution(
                    sourceRange: replacementRange,
                    displayLength: replacementRange.length,
                    replacement: replacement,
                    preservesSourceOffsets: true
                ))
            }
        }
        return substitutions.sorted { $0.sourceRange.location < $1.sourceRange.location }
    }

    static func removingOverlaps(_ ranges: [NSRange], with exclusions: [NSRange]) -> [NSRange] {
        guard !ranges.isEmpty, !exclusions.isEmpty else { return ranges }
        let orderedRanges = ranges.sorted { $0.location < $1.location }
        let orderedExclusions = exclusions.sorted { $0.location < $1.location }
        var kept: [NSRange] = []
        kept.reserveCapacity(orderedRanges.count)
        var exclusionIndex = 0
        for range in orderedRanges {
            while exclusionIndex < orderedExclusions.count,
                  orderedExclusions[exclusionIndex].upperBound <= range.location {
                exclusionIndex += 1
            }
            let overlaps = exclusionIndex < orderedExclusions.count
                && orderedExclusions[exclusionIndex].location < range.upperBound
                && orderedExclusions[exclusionIndex].upperBound > range.location
            if !overlaps { kept.append(range) }
        }
        return kept
    }
}

extension PresentationMaps {
    static func applyHiddenAttribute(
        _ hidden: [NSRange], to storage: NSTextStorage, scope: NSRange?, excluding: [NSRange] = []
    ) {
        guard storage.length > 0 else { return }
        let window = scope ?? NSRange(location: 0, length: storage.length)
        guard window.length > 0 else { return }
        // Touch only what differs: each run added to or removed from a long
        // document's storage shifts every run after it.
        let wanted = RangeSet.subtracting(
            RangeSet.normalized(RangeSet.intersecting(excluding, window)),
            from: RangeSet.normalized(RangeSet.intersecting(hidden, window)))
        var marked: [NSRange] = []
        storage.enumerateAttribute(.drHidden, in: window) { value, range, _ in
            if value != nil { marked.append(range) }
        }
        marked = RangeSet.normalized(marked)
        let stale = RangeSet.subtracting(wanted, from: marked)
        let missing = RangeSet.subtracting(marked, from: wanted)
        guard !stale.isEmpty || !missing.isEmpty else { return }
        storage.beginEditing()
        for range in stale { storage.removeAttribute(.drHidden, range: range) }
        for range in missing { storage.addAttribute(.drHidden, value: true, range: range) }
        storage.endEditing()
    }
}

final class LayoutMapBuilder {
    /// TextKit 2 elements keep source-length ranges even when Markdown syntax
    /// is visually omitted. Hidden runs become zero-width word joiners here;
    /// the logical map used by marker policy still collapses them for semantic
    /// selection and reveal decisions.
    func layoutDisplayMap(
        from logical: DisplayMap, paragraphs: ParagraphIndex, storage: NSTextStorage?
    ) -> DisplayMap {
        let logicalSubstitutions = logical.substitutions
        if logicalSubstitutions.allSatisfy(\.isHidden) {
            return logical.stylingHiddenMarkersFromSource()
        }
        let substitutions = logicalSubstitutions.map { layoutSubstitution($0, storage: storage) }
        return DisplayMap(paragraphs: paragraphs, substitutions: substitutions)
    }

    func layoutSubstitution(_ substitution: DisplaySubstitution, storage: NSTextStorage?) -> DisplaySubstitution {
        guard !substitution.isHidden,
              let replacement = substitution.replacement,
              replacement.length < substitution.sourceRange.length,
              replacement.attribute(.attachment, at: 0, effectiveRange: nil) != nil else {
            guard substitution.isHidden else { return substitution }
            return .sourceStyledHidden(substitution.sourceRange)
        }
        let fillerCount = substitution.sourceRange.length - replacement.length
        let layoutReplacement = NSMutableAttributedString(attributedString: replacement)
        layoutReplacement.append(
            layoutFiller(length: fillerCount, styledLike: substitution.sourceRange.location, in: storage)
        )
        return DisplaySubstitution(
            sourceRange: substitution.sourceRange,
            displayLength: substitution.sourceRange.length,
            replacement: layoutReplacement,
            preservesSourceOffsets: true
        )
    }

    /// Reading those attributes with `storage.attributes(at:)` and handing them
    /// to `NSAttributedString(string:attributes:)` bridges one attribute
    /// dictionary out of Objective-C and straight back into it, per hidden
    /// marker, on every keystroke.  On a 5,000-line document that round trip
    /// measured as most of the keystroke budget, and it buys nothing:
    /// `attributedSubstring` hands back the storage's own dictionary without
    /// bridging, and `replaceCharacters` extends the first replaced character's
    /// attributes over the whole replacement.
    private func layoutFiller(length: Int, styledLike offset: Int, in storage: NSTextStorage?) -> NSAttributedString {
        let joiners = wordJoiners(length)
        guard let storage, offset >= 0, offset < storage.length else {
            return NSAttributedString(string: joiners)
        }
        let styled = NSMutableAttributedString(
            attributedString: storage.attributedSubstring(from: NSRange(location: offset, length: 1))
        )
        styled.replaceCharacters(in: NSRange(location: 0, length: 1), with: joiners)
        return styled
    }

    private var wordJoinerRuns: [Int: String] = [:]

    private func wordJoiners(_ length: Int) -> String {
        if let cached = wordJoinerRuns[length] { return cached }
        let run = String(repeating: "\u{2060}", count: max(0, length))
        wordJoinerRuns[length] = run
        return run
    }
}
