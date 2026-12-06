import AppKit

/// Owns panel presentation state for one document window: the inspector host,
/// the floating surface and its window, and the focus/dismissal bookkeeping
/// around them. The controller owns the document and the text surface; this
/// presenter owns how panels arrive and leave. The floating morph animation
/// bodies stay on the controller for now and are reached through `owner`.
@MainActor
final class PanelPresenter {
    weak var owner: DocumentWindowController?

    var inspectorHost: InspectorHostView?
    /// The floating Tasks surface (§8.5's floating clause): the one panel
    /// that pours out of the toolbar edge and hangs over the document
    /// instead of docking in the split. Kept for as long as it is on screen;
    /// torn down on dismissal.
    var floatingSurface: FloatingPanelSurface?
    /// Transparent boundary that lets the native panel glass sample the
    /// document while keeping the surface out of the document's glass group.
    var floatingPanelWindow: FloatingPanelWindow?
    /// The surface's resting frame in screen space, remembered so a retarget
    /// can still aim after the dismissal hands the glass off early.
    var floatingSurfaceFrame = NSRect.zero
    /// Toolbar-space origin captured before the surface begins moving.
    /// Dismissal uses this same geometry, so an in-flight toolbar relayout can
    /// never redirect the panel sideways.
    var floatingControlAnchorFrame = NSRect.zero
    /// The responder that was active before a floating surface opened. It is
    /// restored before the original outside click is delivered, so a dismiss
    /// never costs the document caret.
    weak var floatingFocusRestoreView: NSView?
    /// A spring settle is also emitted for content-driven refits. Only the
    /// opening flight is allowed to move first responder into the panel.
    var floatingPresentationNeedsFocus = false
    /// Camera repairs finish when the panel's own spring reports its settled
    /// state, not after a guessed wall-clock interval.
    var floatingDismissViewportRepairs: [() -> Void] = []
    /// Keeps the settled or travelling surface fitted during a live resize.
    var floatingResizeToken: NSObjectProtocol?
    var floatingActivationObserver: NSObjectProtocol?

    deinit {
        if let floatingResizeToken {
            NotificationCenter.default.removeObserver(floatingResizeToken)
        }
        if let floatingActivationObserver {
            NotificationCenter.default.removeObserver(floatingActivationObserver)
        }
    }

    /// `title` names the surface after the command that opened it; without one
    /// the header keeps the section's generic name.
    func installTrailing(_ view: NSView, title: String? = nil) {
        // The title must be in place before the surface measures its header:
        // with Tasks mounted, the switcher hides a generic title row but not
        // a command name, and a title set afterwards left the body 22pt short.
        showInInspector(view, section: .context, title: title)
    }

    func dismissTrailing(_ view: NSView) {
        inspectorHost?.removeContent(view, section: .context)
        if inspectorHost?.hasContent != true { closeInspector() }
        else { owner?.refreshToolbarSelectionState() }
    }

    func showInInspector(_ view: NSView, section: InspectorSection, title: String? = nil) {
        guard let owner else { return }
        // A close can still be springing toward the toolbar when the command
        // is invoked again. That surface will remove itself on arrival, so it
        // cannot safely host the reopened panel; retire it and create a fresh
        // surface whose lifecycle belongs to this presentation.
        if floatingSurface?.isDismissing == true {
            owner.removeFloatingSurface()
        }
        let host: InspectorHostView
        if let inspectorHost { host = inspectorHost }
        else {
            let created = InspectorHostView()
            // The host is chrome like any panel and has to be born in the
            // document's theme; it used to be styled only on the next theme
            // change, so a window opened under a non-default theme drew its
            // inspector header in the default one until something moved.
            created.styleSheet = owner.activeStyleSheet
            created.onClose = { [weak self] in
                self?.closeInspector()
            }
            created.onSelectionChange = { [weak self] section in
                self?.inspectorSelectionDidChange(section)
            }
            inspectorHost = created
            host = created
        }
        if floatingSurface == nil {
            floatingFocusRestoreView = owner.window?.firstResponder as? NSView
            host.setContent(view, section: section, title: title)
            let surface = FloatingPanelSurface(styleSheet: owner.activeStyleSheet, content: host)
            surface.onClose = { [weak self] in self?.closeInspector() }
            owner.presentFloatingSurface(surface)
        } else {
            // Switching sections reuses the same glass body and header. The
            // document never enters a split-view resize path.
            host.setContent(view, section: section, title: title)
            floatingSurface?.layoutSubtreeIfNeeded()
            owner.refitFloatingSurface()
            owner.focusFloatingSurface(floatingSurface!)
        }
        if section == .tasks { owner.progressRing.isActive = true }
        owner.refreshToolbarSelectionState()
    }

    func inspectorSelectionDidChange(_ section: InspectorSection?) {
        guard let owner else { return }
        owner.cancelSiblingSearch()
        if let bar = owner.visibleFindBar, owner.searchInspector != nil {
            owner.runFind(bar.currentQuery, scrollToMatch: false)
        } else if section != .search, let bar = owner.searchInspector?.findBar {
            owner.suspendFindPresentation(bar)
        }
    }

    /// Closing is the arrival run backwards: the panel folds up toward the
    /// toolbar control that opened it, and only then does the pane give its
    /// width back to the document.  Collapsing first would make the panel
    /// vanish and the text jump in the same frame, which is the snap this
    /// replaces.
    func closeInspector(restoringFocus: Bool = true) {
        guard let owner else { return }
        owner.cancelSiblingSearch()
        guard floatingSurface != nil else {
            owner.refreshToolbarSelectionState()
            return
        }
        if let bar = owner.visibleFindBar, owner.searchInspector != nil {
            owner.suspendFindPresentation(bar)
        }
        owner.progressRing.isActive = false
        floatingDismissViewportRepairs = owner.documentPanes.map { $0.textView.makeViewportRepair() }
        let restore = floatingFocusRestoreView
        owner.dismissFloatingSurface()
        if restoringFocus {
            owner.window?.makeKey()
            if let restore, restore.window === owner.window {
                owner.window?.makeFirstResponder(restore)
            } else {
                owner.window?.makeFirstResponder(owner.primaryContainer.textView)
            }
        }
        floatingFocusRestoreView = nil
        owner.refreshToolbarSelectionState()
    }
}
