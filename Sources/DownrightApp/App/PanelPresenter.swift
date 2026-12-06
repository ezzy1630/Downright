import AppKit
import MarkdownRender
import QuartzCore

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

    /// The Tasks panel morphs from the toolbar ring and hangs over the
    /// document: travelling glass is aimed at a measured frame instead of a
    /// docked pane. The height is content-driven with a ceiling — the
    /// surface is measured once at the cap (60% of the window's content
    /// height) at its full width, then fitted to the list's own document
    /// height. Offscreen and Reduce Motion presentations use the deterministic
    /// sliver path; visible windows use the ring-to-card vessel.
    ///
    /// Dismissal rule for the floating surface — one panel, one way out, all
    /// listed here so the contract lives in one place: Esc, the header close
    /// button, a second press of the ring, or a click on the document outside
    /// the glass. Ordinary app switching is deliberately not a dismissal;
    /// the surface remains available when the window becomes key again.
    func presentFloatingSurface(_ surface: FloatingPanelSurface) {
        guard let owner, let window = owner.window, let target = window.contentView else { return }
        let morphsFromControl = usesFloatingControlMorph
        let width = min(
            surface.preferredWidth,
            max(200, target.bounds.width - 2 * PanelMetrics.floatingMargin)
        )
        let cap = floatingHeightCap(in: target, for: surface)
        let frame = floatingFrame(for: surface, in: target, width: width, cap: cap)
        let resting = screenFrame(frame, in: target, window: window)
        let sliver = NSRect(
            x: resting.minX,
            y: resting.maxY - FloatingPanelSurface.Top.pourSliverHeight,
            width: resting.width,
            height: FloatingPanelSurface.Top.pourSliverHeight
        )

        // Keep native glass in a transparent child boundary. This gives
        // AppKit a real compositor surface to sample against the document;
        // placing the effect inside the document glass group flattens it.
        let shadowMargin = PanelMetrics.floatingShadowMargin
        let childFrame = resting.insetBy(dx: -shadowMargin, dy: -shadowMargin)
        let child = FloatingPanelWindow(frame: childFrame)
        child.alphaValue = morphsFromControl ? 0 : 1
        child.appearance = ChromeGlass.materialAppearance(owner.activeStyleSheet)
        child.floatingSurface = surface
        child.onOutsideMouseDown = { [weak self] in
            self?.restoreFloatingFocusAndClose()
        }
        let childContent = NSView(frame: NSRect(origin: .zero, size: childFrame.size))
        childContent.autoresizingMask = [.width, .height]
        childContent.clipsToBounds = false
        child.contentView = childContent
        surface.frame = NSRect(
            x: shadowMargin,
            y: shadowMargin,
            width: resting.width,
            height: resting.height
        )
        surface.configureWindowFrames(
            resting: resting,
            sliver: sliver,
            contentHeight: frame.height
        )
        surface.onWindowFrameChange = { [weak child, weak surface] frame in
            guard let child, let surface,
                  frame.origin.x.isFinite, frame.origin.y.isFinite,
                  frame.width.isFinite, frame.height.isFinite,
                  frame.width > 1, frame.height > 1 else { return }
            // Never feed an invalid frame into either the child window or the
            // surface's local shadow inset during activation or resize.
            child.setFrame(
                frame.insetBy(dx: -shadowMargin, dy: -shadowMargin), display: true
            )
            surface.frame = NSRect(
                x: shadowMargin,
                y: shadowMargin,
                width: frame.width,
                height: frame.height
            )
            surface.needsLayout = true
        }
        surface.onFrameSpringSettled = { [weak self, weak surface] in
            guard let self, let surface, self.floatingSurface === surface else { return }
            if surface.isDismissing {
                self.removeFloatingSurface()
            } else if self.floatingPresentationNeedsFocus {
                self.floatingPresentationNeedsFocus = false
                self.focusFloatingSurface(surface)
                self.owner?.refreshToolbarSelectionState()
            }
        }
        let sourceAnchor = floatingSourceAnchor(in: window)
        floatingControlAnchorFrame = sourceAnchor.frame
        let sourceFrame = window.convertToScreen(sourceAnchor.frame)
        if morphsFromControl {
            owner.progressRing.alphaValue = 0
            surface.prepareAnchorPresentation(from: sourceFrame)
        }
        childContent.addSubview(surface)
        surface.layoutSubtreeIfNeeded()
        window.addChildWindow(child, ordered: .above)
        child.orderFront(nil)
        surface.refreshGlassAfterWindowAttach()

        if !morphsFromControl { surface.setRestingFrame(resting) }
        surface.layoutSubtreeIfNeeded()
        floatingSurface = surface
        floatingPanelWindow = child
        floatingPresentationNeedsFocus = morphsFromControl
        if let documentWindow = window as? DocumentWindow {
            documentWindow.floatingSurface = surface
            documentWindow.onFloatingOutsideMouseDown = { [weak self] in
                self?.restoreFloatingFocusAndClose()
            }
            documentWindow.onFloatingCancel = { [weak self] in
                self?.closeInspector()
            }
        }
        floatingActivationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: NSApp,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.restoreFloatingPanelWindow()
            }
        }
        floatingSurfaceFrame = resting
        if morphsFromControl {
            DispatchQueue.main.async { [weak self, weak child, weak surface] in
                guard let self, let child, let surface,
                      self.floatingSurface === surface else { return }
                child.alphaValue = 1
                surface.startAnchorPresentation(animated: true)
                DispatchQueue.main.asyncAfter(deadline: .now() + Motion.deliberate * 0.58) {
                    [weak self, weak surface] in
                    guard let self, let surface, self.floatingSurface === surface else { return }
                    self.revealProgressRing()
                    surface.playMorphArrivalDetails()
                }
            }
        } else {
            surface.presentFromSliver(animated: !owner.activeStyleSheet.reduceMotion)
            if !owner.activeStyleSheet.reduceMotion {
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + Motion.floatingContentRevealLead
                ) { [weak self, weak surface] in
                    guard let self, let surface, self.floatingSurface === surface else { return }
                    surface.playMorphArrivalDetails()
                }
            }
            focusFloatingSurface(surface)
        }
        owner.refreshToolbarSelectionState()
    }

    /// The same surface retreats into the toolbar ring. Offscreen and Reduce
    /// Motion dismissals use the deterministic sliver path.
    func dismissFloatingSurface() {
        guard let surface = floatingSurface else {
            removeFloatingSurface()
            return
        }
        guard let owner else { return }
        if usesFloatingControlMorph, let window = owner.window, floatingControlAnchorFrame.width > 1,
           floatingControlAnchorFrame.height > 1 {
            let source = window.convertToScreen(floatingControlAnchorFrame)
            surface.dismissToAnchor(source, animated: true)
            return
        }
        surface.dismissToSliver(animated: !owner.activeStyleSheet.reduceMotion)
    }

    /// Floating panels own their material transition. Kept as a named policy
    /// while docked inspector morphing remains available elsewhere.
    var usesFloatingControlMorph: Bool {
        guard let owner, let window = owner.window else { return false }
        return !owner.activeStyleSheet.reduceMotion && window.isVisible && window.screen != nil
    }

    /// The ring lends its substance to the outbound flight; as the card's
    /// material becomes legible it takes that substance back — a fade, not
    /// the instant pop a vessel teardown would leave behind.
    func revealProgressRing() {
        guard let owner else { return }
        guard !owner.activeStyleSheet.reduceMotion else {
            owner.progressRing.alphaValue = 1
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Motion.quick
            context.timingFunction = Motion.timing(.easeOut)
            owner.progressRing.animator().alphaValue = 1
        }
    }

    func removeFloatingSurface() {
        guard let owner else { return }
        if let documentWindow = owner.window as? DocumentWindow {
            documentWindow.floatingSurface = nil
            documentWindow.onFloatingOutsideMouseDown = nil
            documentWindow.onFloatingCancel = nil
        }
        if let floatingActivationObserver {
            NotificationCenter.default.removeObserver(floatingActivationObserver)
            self.floatingActivationObserver = nil
        }
        floatingPanelWindow?.orderOut(nil)
        if let parent = owner.window, let child = floatingPanelWindow {
            parent.removeChildWindow(child)
        }
        floatingSurface?.onWindowFrameChange = nil
        floatingSurface?.onFrameSpringSettled = nil
        floatingSurface?.removeFromSuperview()
        let viewportRepairs = floatingDismissViewportRepairs
        floatingDismissViewportRepairs.removeAll(keepingCapacity: true)
        floatingPanelWindow = nil
        floatingSurface = nil
        floatingPresentationNeedsFocus = false
        floatingControlAnchorFrame = .zero
        viewportRepairs.forEach { $0() }
    }

    /// The morph's resting place in window space — the surface's own frame,
    /// or the frame it last rested at once the dismissal hands it off.
    func floatingDestinationAnchor(in window: NSWindow) -> NSRect {
        if let surface = floatingSurface, let target = window.contentView {
            if surface.window != nil, surface.restingWindowFrameForMorph != .zero {
                let frame = window.convertFromScreen(surface.restingWindowFrameForMorph)
                floatingSurfaceFrame = surface.restingWindowFrameForMorph
                return frame
            }
            let width = min(
                surface.preferredWidth,
                max(200, target.bounds.width - 2 * PanelMetrics.floatingMargin)
            )
            let frame = floatingFrame(
                for: surface,
                in: target,
                width: width,
                cap: floatingHeightCap(in: target, for: surface)
            )
            floatingSurfaceFrame = screenFrame(frame, in: target, window: window)
            return target.convert(frame, to: nil)
        }
        return window.convertFromScreen(floatingSurfaceFrame)
    }

    /// The ring-sized source anchor, exactly where the toolbar ring sits.
    /// `owner!.progressRing.convert(to: nil)` is already in window coordinates (it
    /// includes the toolbar), so the anchor is the ring's own frame — using
    /// the content view's top instead puts the flight's origin ~a toolbar
    /// height too low, which is why the card appeared to fly in and out of
    /// empty space below the toolbar rather than out of the ring itself.
    func floatingSourceAnchor(in window: NSWindow) -> Motion.MorphAnchor {
        let destination = floatingDestinationAnchor(in: window)
        let side = TaskProgressRing.morphSide
        if owner!.progressRing.window === window {
            let ring = owner!.progressRing.convert(owner!.progressRing.bounds, to: nil)
            return Motion.MorphAnchor(
                frame: NSRect(
                    x: ring.midX - side / 2,
                    y: ring.midY - side / 2,
                    width: side,
                    height: side
                ),
                cornerRadius: side / 2,
                tint: owner!.activeStyleSheet.accent.withAlphaComponent(0.10)
            )
        }
        return Motion.MorphAnchor(
            frame: NSRect(
                x: destination.maxX - side,
                y: destination.maxY - side,
                width: side,
                height: side
            ),
            cornerRadius: side / 2,
            tint: owner!.activeStyleSheet.accent.withAlphaComponent(0.10)
        )
    }

    /// Re-fits a settled surface to its window: the cap lives on the window,
    /// so a resize moves the ceiling and the body re-clamps (and the list
    /// scrolls instead of overrunning it).  During a flight the retarget path
    /// handles the re-aiming; this is the parked case.
    func floatingHeightCap(in target: NSView, for surface: FloatingPanelSurface) -> CGFloat {
        let availableHeight = max(0, target.bounds.height - target.safeAreaInsets.top)
        let fraction = surface.prefersFullHeight ? 1 : FloatingPanelSurface.Top.windowHeightFraction
        let ceiling = availableHeight - 2 * PanelMetrics.floatingMargin
        // A form whose required controls need more than the fraction may
        // reach further down the window, never past it.
        let required = min(surface.minimumFittedHeight, ceiling)
        return max(
            40,
            min(
                fraction * availableHeight,
                availableHeight
            ) - 2 * PanelMetrics.floatingMargin,
            required
        )
    }

    /// One frame formula for presentation, content refits, and window resize.
    /// `y` is derived from the target's flippedness once, so every path keeps
    /// the top edge under the toolbar and the trailing edge flush.
    func floatingFrame(
        for surface: FloatingPanelSurface,
        in target: NSView,
        width: CGFloat,
        cap: CGFloat
    ) -> NSRect {
        surface.prepareForMeasurement(width: width, height: cap)
        let fitted = surface.fittedContentHeight
        let desired = max(
            fitted,
            FloatingPanelSurface.Top.minimumContentHeight
        )
        let height = min(cap, desired)
        let margin = PanelMetrics.floatingMargin
        let topInset = target.safeAreaInsets.top
        let y = target.isFlipped
            ? topInset + margin
            : target.bounds.height - topInset - height - margin
        return NSRect(
            x: target.bounds.width - width - margin,
            y: y,
            width: width,
            height: height
        )
    }

    func screenFrame(_ frame: NSRect, in view: NSView, window: NSWindow) -> NSRect {
        window.convertToScreen(view.convert(frame, to: nil))
    }

    func refitFloatingSurface(animated: Bool = true) {
        guard let owner, let surface = floatingSurface, !surface.isDismissing,
              let window = owner.window, let target = window.contentView
        else { return }
        let width = min(
            surface.preferredWidth,
            max(200, target.bounds.width - 2 * PanelMetrics.floatingMargin)
        )
        let frame = floatingFrame(
            for: surface,
            in: target,
            width: width,
            cap: floatingHeightCap(in: target, for: surface)
        )
        let resting = screenFrame(frame, in: target, window: window)
        let sliver = NSRect(
            x: resting.minX,
            y: resting.maxY - FloatingPanelSurface.Top.pourSliverHeight,
            width: resting.width,
            height: FloatingPanelSurface.Top.pourSliverHeight
        )
        surface.configureWindowFrames(
            resting: resting,
            sliver: sliver,
            contentHeight: frame.height
        )
        surface.retargetFrame(resting, animated: animated)
        floatingSurfaceFrame = resting
        surface.layoutSubtreeIfNeeded()
    }

    /// Task edits reshape the list's rows; a floating surface re-fits itself
    /// to the new content next turn, once the parse has repopulated the panel.
    /// Internal: the panel delegate lives in a sibling file.
    func refitFloatingSurfaceAfterContentChange() {
        refitFloatingSurface()
    }

    func focusFloatingSurface(_ surface: FloatingPanelSurface) {
        guard let panelWindow = surface.window else { return }
        panelWindow.makeKey()
        if let host = surface.content as? InspectorHostView {
            host.focusForPresentation()
        } else {
            panelWindow.makeFirstResponder(surface.content)
        }
    }

    func restoreFloatingPanelWindow() {
        guard let owner else { return }
        guard let surface = floatingSurface,
              let panelWindow = floatingPanelWindow,
              panelWindow.parent === owner.window,
              surface.window === panelWindow,
              !surface.isDismissing else { return }
        panelWindow.orderFrontRegardless()
        if !panelWindow.isKeyWindow { panelWindow.makeKey() }
    }

    func restoreFloatingFocusAndClose() {
        guard floatingSurface != nil else { return }
        closeInspector()
    }
}
