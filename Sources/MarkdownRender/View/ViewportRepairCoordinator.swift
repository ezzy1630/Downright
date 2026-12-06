import Foundation
import MarkdownCore

/// Which part of the content height a resize pass settles. Internal so the
/// repair coordinator can drive the document-scope pass.
enum ContentLayoutScope {
    case viewport
    case document
}

/// Caret/selection snapshot a mouse-selection presentation replays when the
/// drag ends. Internal so the repair coordinator can own the storage.
struct CaretPresentation {
    let caret: Int?
    let selections: [NSRange]
}

/// Mouse-selection presentation state captured at mouse-down, ahead of the
/// generation that will apply it. Internal so the repair coordinator can own
/// the storage alongside the rest of the viewport state.
struct MouseSelectionPresentation {
    let caretPresentation: CaretPresentation
    let viewportAnchor: MarkdownTextView.ViewportAnchor
    let updateGeneration: Int
    let sourceFocus: SourceFocus
    var clickCount: Int
    var timestamp: TimeInterval
}

/// Owns the text view's viewport-repair state machine: the generation
/// counters that cancel late async repairs, pending resize requests and
/// anchors, shrink-repair deferral, local-edit camera locks, and the path
/// existence cache. The view keeps the repair behaviors and reaches this
/// state through computed forwards under the names it always had.
@MainActor
final class ViewportRepairCoordinator {
    weak var owner: MarkdownTextView?

    var pathExistence: [PathToken: Bool] = [:]

    var resizeGeneration: UInt = 0
    /// Cancels late AppKit caret-camera repairs when a newer parse commit or
    /// deliberate user navigation supersedes them.
    var viewportRepairGeneration: UInt = 0
    /// Chrome repairs may survive edits, but never a different source buffer.
    var documentPresentationGeneration: UInt = 0

    var pendingResizeRequest: ContentResizeRequest?
    var resizeWorkItem: DispatchWorkItem?
    var pendingResizeAnchor: MarkdownTextView.ViewportAnchor?
    /// The anchor the last mode switch restored, and where restoring it last
    /// left the camera.
    var modeSwitchAnchor: (anchor: MarkdownTextView.ViewportAnchor, clipY: CGFloat)?
    var pendingResizeViewportY: CGFloat?

    /// One-shot camera lock for semantic controls such as checkboxes. Their
    /// edit changes source bytes but is not a navigation request.
    var nextDocumentUpdateViewportY: CGFloat?
    var resizeNeedsRepair = false

    /// A frame shrink was deferred because the viewport was pinned to the
    /// bottom (shrinking there would clamp the clip view and drop the page).
    /// A one-shot main-queue repair settles it with an explicit source
    /// anchor; the scroll observer remains a fallback for a user-initiated
    /// move.
    var pendingShrinkRepair = false
    var pendingShrinkRepairWorkItem: DispatchWorkItem?
    var applyingPendingShrinkRepair = false

    /// A local edit should leave the caret in charge of the camera while its
    /// asynchronous parse result catches up.
    var shouldFollowCaretAfterLocalEdit = false
    /// Camera captured before the local storage mutation. `didChangeText()`
    /// may ask AppKit to reveal the caret before the parse result arrives, so
    /// capturing in `update(document:dirty:)` is already too late: it would
    /// faithfully preserve the accidental scroll. The offset is projected
    /// across the edit and carried into the parse commit instead.
    var localEditViewportAnchor: MarkdownTextView.ViewportAnchor?
    var mouseSelectionPresentation: MouseSelectionPresentation?

    /// A new source buffer supersedes every pending camera repair and
    /// resize: cancel the work, drop the anchors, bump the generations so
    /// late callbacks no-op.
    func discardPreviousDocumentCameraRepairs() {
        mouseSelectionPresentation = nil
        documentPresentationGeneration &+= 1
        owner?.interruptAnimatedScroll()
        resizeGeneration &+= 1
        resizeWorkItem?.cancel()
        resizeWorkItem = nil
        pendingResizeRequest = nil
        pendingResizeAnchor = nil
        pendingResizeViewportY = nil
        resizeNeedsRepair = false
        pendingShrinkRepairWorkItem?.cancel()
        pendingShrinkRepairWorkItem = nil
        pendingShrinkRepair = false
        localEditViewportAnchor = nil
        nextDocumentUpdateViewportY = nil
        shouldFollowCaretAfterLocalEdit = false
        viewportRepairGeneration &+= 1
    }

    func deferShrinkRepair() {
        pendingShrinkRepair = true
        guard pendingShrinkRepairWorkItem == nil else { return }
        let workItem = DispatchWorkItem { [weak self, weak owner] in
            guard let self, let owner else { return }
            self.pendingShrinkRepairWorkItem = nil
            guard self.pendingShrinkRepair else { return }
            self.pendingShrinkRepair = false
            self.applyingPendingShrinkRepair = true
            owner.resizeToFitContent(layoutScope: .document)
            self.applyingPendingShrinkRepair = false
        }
        pendingShrinkRepairWorkItem = workItem
        DispatchQueue.main.async(execute: workItem)
    }
}
