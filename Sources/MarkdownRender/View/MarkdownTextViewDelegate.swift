import AppKit
import MarkdownCore

public enum ScrollPosition: Sendable {
    case top, center
    case visible
}

public struct ContextTarget {
    public enum Kind {
        case heading(Int)
        case codeBlock(NSRange)
        case pathToken(PathToken)
        case image(String)
        case link(String)
        case table(NSRange)
        case selection
        case plain
    }

    public var kind: Kind
    public var sourceRange: NSRange
    public var hitOffset: Int?

    public init(kind: Kind, sourceRange: NSRange, hitOffset: Int? = nil) {
        self.kind = kind
        self.sourceRange = sourceRange
        self.hitOffset = hitOffset
    }
}

public struct DocumentDrop {
    public let pasteboard: NSPasteboard
    public let sourceOffset: Int

    public init(pasteboard: NSPasteboard, sourceOffset: Int) {
        self.pasteboard = pasteboard
        self.sourceOffset = sourceOffset
    }
}

@MainActor
public protocol MarkdownTextViewDelegate: AnyObject {
    func markdownTextView(_ view: MarkdownTextView, didActivateLink destination: String, at range: NSRange, modifiers: NSEvent.ModifierFlags)
    func markdownTextView(_ view: MarkdownTextView, didActivateImage source: String, at range: NSRange)
    func markdownTextView(_ view: MarkdownTextView, didActivateFrontMatterAt range: NSRange)
    func markdownTextViewCanEditFrontMatter(_ view: MarkdownTextView) -> Bool
    func markdownTextView(_ view: MarkdownTextView, didActivatePathToken token: PathToken, at range: NSRange)
    func markdownTextView(_ view: MarkdownTextView, didToggleCheckboxAtMarkOffset offset: Int)
    func markdownTextView(_ view: MarkdownTextView, didActivateHeadingAnchor headingIndex: Int, modifiers: NSEvent.ModifierFlags)
    func markdownTextView(_ view: MarkdownTextView, didRequestHeadingLevel level: Int?, headingIndex: Int)
    func markdownTextView(_ view: MarkdownTextView, wantsContextMenuFor target: ContextTarget) -> NSMenu?
    func markdownTextView(_ view: MarkdownTextView, pathExistsFor token: PathToken) -> Bool
    func markdownTextViewShouldHandleSelectionChange(_ view: MarkdownTextView) -> Bool
    func markdownTextViewDidChangeSelection(_ view: MarkdownTextView)
    func markdownTextViewDidFinishComposition(_ view: MarkdownTextView)
    func markdownTextViewDidScroll(_ view: MarkdownTextView)
    func markdownTextView(_ view: MarkdownTextView, didChangeSourceFocus focus: SourceFocus)
    func markdownTextView(_ view: MarkdownTextView, didEdit range: NSRange, delta: Int)
    func markdownTextView(_ view: MarkdownTextView, didNavigateTo destination: Int)
    func markdownTextView(_ view: MarkdownTextView, didRequestTextSizeSteps steps: Int)
    func markdownTextViewDidRequestSmartTextZoom(_ view: MarkdownTextView)
    func markdownTextView(_ view: MarkdownTextView, shouldClaimScrollGesture event: NSEvent) -> Bool
    func markdownTextView(_ view: MarkdownTextView, canAcceptDrop drop: DocumentDrop) -> Bool
    func markdownTextView(_ view: MarkdownTextView, didAcceptDrop drop: DocumentDrop) -> Bool
    func markdownTextView(_ view: MarkdownTextView, wantsQuickLookFor target: ContextTarget) -> Bool
}

public extension MarkdownTextViewDelegate {
    func markdownTextView(_ view: MarkdownTextView, didActivateLink destination: String, at range: NSRange, modifiers: NSEvent.ModifierFlags) {}
    func markdownTextView(_ view: MarkdownTextView, didActivateImage source: String, at range: NSRange) {}
    func markdownTextView(_ view: MarkdownTextView, didActivateFrontMatterAt range: NSRange) {}
    func markdownTextViewCanEditFrontMatter(_ view: MarkdownTextView) -> Bool { false }
    func markdownTextView(_ view: MarkdownTextView, didActivatePathToken token: PathToken, at range: NSRange) {}
    func markdownTextView(_ view: MarkdownTextView, didToggleCheckboxAtMarkOffset offset: Int) {}
    func markdownTextView(_ view: MarkdownTextView, didActivateHeadingAnchor headingIndex: Int, modifiers: NSEvent.ModifierFlags) {}
    func markdownTextView(_ view: MarkdownTextView, didRequestHeadingLevel level: Int?, headingIndex: Int) {}
    func markdownTextView(_ view: MarkdownTextView, wantsContextMenuFor target: ContextTarget) -> NSMenu? { nil }
    func markdownTextView(_ view: MarkdownTextView, pathExistsFor token: PathToken) -> Bool { true }
    func markdownTextViewShouldHandleSelectionChange(_ view: MarkdownTextView) -> Bool { true }
    func markdownTextViewDidChangeSelection(_ view: MarkdownTextView) {}
    func markdownTextViewDidFinishComposition(_ view: MarkdownTextView) {}
    func markdownTextViewDidScroll(_ view: MarkdownTextView) {}
    func markdownTextView(_ view: MarkdownTextView, didChangeSourceFocus focus: SourceFocus) {}
    func markdownTextView(_ view: MarkdownTextView, didEdit range: NSRange, delta: Int) {}
    func markdownTextView(_ view: MarkdownTextView, didNavigateTo destination: Int) {}
    func markdownTextView(_ view: MarkdownTextView, didRequestTextSizeSteps steps: Int) {}
    func markdownTextViewDidRequestSmartTextZoom(_ view: MarkdownTextView) {}
    func markdownTextView(_ view: MarkdownTextView, shouldClaimScrollGesture event: NSEvent) -> Bool { false }
    func markdownTextView(_ view: MarkdownTextView, canAcceptDrop drop: DocumentDrop) -> Bool { false }
    func markdownTextView(_ view: MarkdownTextView, didAcceptDrop drop: DocumentDrop) -> Bool { false }
    func markdownTextView(_ view: MarkdownTextView, wantsQuickLookFor target: ContextTarget) -> Bool { false }
}
