import AppKit
import drdownright
import MarkdownCore
import MarkdownRender

private final class FloatingOverlayHostView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }
}

final class SiblingSearchCancellationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool { lock.withLock { cancelled } }

    func cancel() {
        lock.withLock { cancelled = true }
    }
}

@MainActor
final class DocumentWindowController: NSWindowController {
    let markdownDocument = MarkdownDocument()
    var mode: RenderMode = .live

    var onClose: (() -> Void)?
    var onDocumentOpen: (() -> Void)?
    var onRestoreFailure: ((Error, URL) -> Void)?
    var onRestoreBuilt: ((URL) -> Void)?

    /// A document restored from the session that has not been shown yet. Its
    /// window holds a place in its tab group with the document's name and
    /// nothing else; the interface is built and the file read the first time
    /// the window becomes key or visible. A session of eighty documents must
    /// not cost eighty TextKit surfaces before the first one appears.
    private(set) var pendingRestore: URL?

    /// The document's file, whether it has been read yet or not.
    var documentURL: URL? { markdownDocument.url ?? pendingRestore }
    var focusOpenDocument: ((URL) -> DocumentWindowController?)?

    var primaryContainer: MarkdownContainerView!
    var splitContainer: MarkdownContainerView?
    var splitViewContainer: ThemedSplitView?

    let breadcrumbView = BreadcrumbView()
    let densityGutterView = DensityGutterView()
    var statusBarView: DocumentStatusBarView!
    let activityIndicator = ActivityIndicatorView()

    var taskPanel: TaskPanelView?
    var findBar: FindBarView?
    var conflictBar: ConflictBarView?
    var changeSummaryBar: ChangeSummaryBarView?
    var changeSummaryTopConstraint: NSLayoutConstraint?
    var changeSummaryDismissWorkItem: DispatchWorkItem?
    var searchResults: SearchResultsPanelView?
    var siblingSearchActive: Bool {
        searchResults != nil
            && searchInspector != nil
            && findBar != nil
            && scanner != nil
            && inspectorHost?.selectedSection == .search
            && floatingSurface?.isDismissing == false
    }
    var searchInspector: SearchInspectorView?
    var historyInspector: HistoryInspectorView?
    var inspectorHost: InspectorHostView?
    private(set) var floatingSurface: FloatingPanelSurface?
    private var floatingPanelWindow: FloatingPanelWindow?
    var isTaskPanelFloating: Bool { isInspectorShowing(.tasks) }

    func isInspectorShowing(_ section: InspectorSection) -> Bool {
        floatingSurface?.isDismissing == false && inspectorHost?.selectedSection == section
    }
    private var floatingSurfaceFrame = NSRect.zero
    private var floatingControlAnchorFrame = NSRect.zero
    private weak var floatingFocusRestoreView: NSView?
    private var floatingPresentationNeedsFocus = false
    private var floatingDismissViewportRepairs: [() -> Void] = []
    private var floatingResizeToken: NSObjectProtocol?
    private var floatingActivationObserver: NSObjectProtocol?
    var frontMatterEditor: FrontMatterEditorView?
    var assetDoctorPanel: AssetDoctorView?
    var tidySheetWindow: NSWindow?
    var tableEditorWindow: NSWindow?
    private var auxiliaryWindows: [NSWindowController] = []

    /// Held for as long as the share sheet is up.  `NSSharingServicePicker`
    /// does not retain itself, and a picker released at the end of the
    /// command's stack frame takes its popover with it before the user can
    /// pick anything.
    var sharingPicker: NSSharingServicePicker?
    var localAIPanel: LocalAIPanelView?
    lazy var localAIProvider: LocalAIProvider = AppleOnDeviceAIProvider()
    lazy var localAICoordinator = LocalAILatestWinsController(provider: localAIProvider)
    var visualDebuggerPanel: VisualDebuggerView?
    var visualDebuggerThemeObservation: ThemeObservation?
    var reviewPanel: ReviewPanelView?
    var reviewPanelLocalOnly = false
    lazy var reviewStore: LocalReviewSidecarStore = LocalReviewSidecarStore()
    var healthPanel: DocumentHealthView?
    var renderTargetsPanel: RenderTargetsView?
    lazy var trustStore: TrustStore = TrustStore.shared
    var trustPrompt: TrustPromptView?
    var pendingTrustAction: (() -> Void)?
    var trustThemeObservation: ThemeObservation?
    var commandPaletteWindow: NSPanel?
    var quickOpenProviders: [any QuickOpenProvider] = []
    lazy var speechCoordinator: SpeechCoordinator = {
        let coordinator = SpeechCoordinator()
        coordinator.delegate = self
        return coordinator
    }()
    var speechSourceRange = NSRange(location: 0, length: 0)
    var workspaceIndex: WorkspaceIndex?
    var workspaceSidebar: WorkspaceSidebarView?
    var chosenWorkspaceRoot: WorkspaceRoot?
    var workspaceSearch: MultiFileSearchSession?
    var workspaceGraph: WorkspaceLinkGraph = .empty

    var verticalTabs: VerticalTabsView?
    var verticalTabsObserver: DocumentTabObserver?
    var verticalTabsButton: ToolbarActionButton?
    var verticalTabsDrag: VerticalTabsSettings?

    private(set) var rootView: NSView!
    let documentArea = NSLayoutGuide()
    private(set) var documentAreaLeading: NSLayoutConstraint!
    private(set) var documentAreaTrailing: NSLayoutConstraint!
    var barStack: NSStackView!
    private var windowSplitController: NSSplitViewController!
    /// A surface must never become an arbitrary child of the split view. On
    /// macOS 26 that makes the glass compositor treat the panes as detached
    /// siblings and the document can disappear behind the material. The
    /// overlay is a separate lane above the split, still inside the window's
    /// glass stage, so the split keeps ownership of its panes.
    private var floatingOverlayHost: FloatingOverlayHostView!

    var scanner: SiblingScanner? {
        didSet {
            guard oldValue !== scanner else { return }
            oldValue?.onChange = nil
            let scannerID = scanner.map(ObjectIdentifier.init)
            scanner?.onChange = { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self,
                          self.scanner.map(ObjectIdentifier.init) == scannerID
                    else { return }
                    self.siblingSearchScannerDidChange()
                }
            }
            siblingSearchScannerDidChange()
        }
    }
    var pathResolver: PathResolver?
    private var resolvesPathTokens = Preferences.shared.values.resolvePathTokens
    private var isClearingDisabledPathState = false
    let findSession = FindSession()
    let jumpHistory = JumpHistory()
    var activeStyleSheet = DocumentWindowController.makeStyleSheet(
        theme: ThemeStore.shared.current,
        appearance: NSApp.effectiveAppearance
    )
    private var themeObservation: ThemeObservation?
    let progressRing = TaskProgressRing()
    private var isPinned = false
    private(set) var focusModeApplied = false
    private var discardChangesOnClose = false
    private var implicitSaveSuppressed = false
    private var focusDimmingViews: [FocusDimmingView] = []
    private var isSynchronizingPanes = false
    private var pendingInitialRestoreOffset: Int?
    private var deferredInitialRestoreOffset: Int?
    /// AppKit expands the old native selection while the shared storage is
    /// replaced during an open. That storage callback is a lifecycle side
    /// effect, not a user selection; ignore it until the new document's saved
    /// selection has been restored on the first laid-out frame.
    var isOpeningDocument = false
    private var initialRestoreViewportY: CGFloat?
    private var initialRestoreUserScrollGeneration: UInt?
    private var initialRestoreGeneration: UInt = 0
    var isFocusModeEnabled: Bool { Preferences.shared.values.focusMode }
    var pendingConflict: MarkdownDocument.Conflict?
    weak var toolbarPresentationControl: ToolbarPresentationControl?
    lazy var presentationSwipe = PresentationSwipeCoordinator(
        host: PresentationSwipeCoordinator.Host(
            panes: { [weak self] in self?.documentPanes ?? [] },
            reduceMotion: { [weak self] in self?.activeStyleSheet.reduceMotion ?? true },
            selectedSegment: { [weak self] in self?.presentationSegment ?? 0 },
            setSegment: { [weak self] segment in
                self?.setPresentationSegment(segment)
            },
            trackRail: { [weak self] position in
                self?.toolbarPresentationControl?.trackSwipe(position: position)
            },
            settleRail: { [weak self] segment in
                self?.toolbarPresentationControl?.settleSwipe(at: segment)
            }
        )
    )
    lazy var scrollZoom = ScrollZoomCoordinator(
        host: ScrollZoomCoordinator.Host(
            stepTextSize: { [weak self] steps in
                self?.adjustTextSize(by: CGFloat(steps))
            },
            stepDetail: { [weak self] steps in
                guard let self, steps != 0 else { return }
                let command: Command = steps > 0 ? .zoomIn : .zoomOut
                for _ in 0..<abs(steps) { self.perform(command) }
            }
        )
    )
    lazy var historySwipe = HistorySwipeCoordinator(
        host: HistorySwipeCoordinator.Host(
            panes: { [weak self] in self?.documentPanes ?? [] },
            styleSheet: { [weak self] in self?.activeStyleSheet ?? .current },
            canMove: { [weak self] direction in
                guard let self else { return false }
                switch direction {
                case .back: return self.jumpHistory.canGoBack
                case .forward: return self.jumpHistory.canGoForward
                }
            },
            takePage: { [weak self] in self?.presentationSwipe.cancelInFlight() },
            move: { [weak self] direction in
                switch direction {
                case .back: self?.goBack()
                case .forward: self?.goForward()
                }
            }
        )
    )
    lazy var documentScrollGestures = ScrollGestureChain([
        scrollZoom, historySwipe, presentationSwipe,
    ])
    weak var toolbarDocumentIdentityView: ToolbarDocumentIdentityView?
    weak var toolbarFindButton: ToolbarActionButton?
    var toolbarGlassBand: ToolbarGlassBand?
    weak var toolbarOverflowButton: ToolbarMenuButton?
    var updateStatusPill: UpdateStatusPill?

    private var lastBreadcrumbHeadingIndex: Int = .min

    private var derivedUIRefreshWorkItem: DispatchWorkItem?
    private var findRefreshWorkItem: DispatchWorkItem?
    private var findQueryWorkItem: DispatchWorkItem?
    private var findSelectionScope: NSRange?
    private var exitingFindBar: FindBarView?
    private var exitingSearchInspector: SearchInspectorView?
    private var findBarExitGeneration = 0
    private var cachedMetricsDocumentID: ObjectIdentifier?
    private var cachedSectionMetrics: [ReadingMetrics] = []
    private var cachedWordCount = 0
    private var autosaveWorkItem: DispatchWorkItem?
    var saveRecoveryAlert: NSAlert?

    private static func makeStyleSheet(theme: Theme, appearance: NSAppearance, profile: ReaderProfile? = nil) -> StyleSheet {
        var configuredTheme = theme
        configuredTheme.typography = Preferences.shared.effectiveTypography
        if let profile {
            let scaledSize = configuredTheme.typography.bodySize * profile.typographyScale.value
            configuredTheme.typography.bodySize = max(10, min(28, scaledSize))
            configuredTheme.typography.measureCharacters = profile.measureCharacters
        }
        return StyleSheet(
            theme: configuredTheme,
            appearance: appearance,
            reduceMotionOverride: profile?.motionPreference == .reduced ? true : nil
        )
    }

    func rebuildStyleSheet(theme: Theme) {
        activeStyleSheet = Self.makeStyleSheet(
            theme: theme,
            appearance: window?.effectiveAppearance ?? NSApp.effectiveAppearance,
            profile: markdownDocument.state.readerProfile
        )
        applyStyleSheet()
    }

    private var renderConfiguration: MarkdownRenderConfiguration {
        MarkdownRenderConfiguration(
            showInvisibles: Preferences.shared.values.showInvisibles,
            revealPolicy: Preferences.shared.values.revealMarkersAtAllCursors ? .allCursors : .primaryCaret,
            typographicSubstitution: Preferences.shared.values.typographicSubstitution,
            typewriterScrolling: Preferences.shared.values.typewriterScrolling,
            reflowHardWrappedParagraphs: Preferences.shared.values.reflowHardWrappedParagraphs,
            preserveSoftLineBreaks: Preferences.shared.values.preserveSoftLineBreaks,
            keepTablesRendered: Preferences.shared.values.keepTablesRendered,
            codeCollapseThreshold: Preferences.shared.values.codeBlockCollapseThreshold,
            largeFileThresholdMegabytes: Preferences.shared.values.largeFileThresholdMegabytes
        )
    }

    private static let initialContentSize = NSSize(width: 1020, height: 728)

    private static func makeWindow() -> DocumentWindow {
        let window = DocumentWindow(
            contentRect: NSRect(origin: .zero, size: Self.initialContentSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        // AppKit's window-transform animations cannot settle in a source host
        // without NSApplication.run(); they can exhaust its dispatch workers.
        // A running application retains the normal native animation policy.
        if NSApp?.isRunning != true { window.animationBehavior = .none }
        window.tabbingMode = .preferred
        // Session restoration is owned by DocumentStateStore. AppKit window
        // archives can resurrect obsolete toolbar item views across releases.
        window.isRestorable = false
        window.minSize = NSSize(width: 520, height: 400)
        return window
    }

    private static func cascade(_ window: NSWindow) {
        if let screen = window.screen ?? NSScreen.main {
            _ = window.cascadeTopLeft(from: NSPoint(x: screen.visibleFrame.minX + 80, y: screen.visibleFrame.maxY - 60))
        } else {
            window.center()
        }
    }

    convenience init() {
        let window = Self.makeWindow()
        self.init(window: window)
        window.applyThemeAppearance(for: ThemeStore.shared.current)
        window.backgroundColor = activeStyleSheet.background
        window.delegate = self
        // Chrome and size first, while the window is empty. Either one lays
        // out everything already in the window.
        buildToolbar()
        window.setContentSize(Self.initialContentSize)
        buildInterface()
        window.setContentSize(Self.initialContentSize)
        Self.cascade(window)
        wireDocument()
        observeTheme()
        installVerticalTabs()
    }

    /// A restored document that is named in its window but not built; see
    /// `pendingRestore`.
    convenience init(restoring url: URL, mode: RenderMode) {
        let window = Self.makeWindow()
        self.init(window: window)
        pendingRestore = url
        self.mode = mode.normalizedForEditing
        window.applyThemeAppearance(for: ThemeStore.shared.current)
        window.backgroundColor = activeStyleSheet.background
        window.setContentSize(Self.initialContentSize)
        Self.cascade(window)
        window.title = url.lastPathComponent
        window.subtitle = url.deletingLastPathComponent().lastPathComponent
        window.representedURL = url
        window.delegate = self
    }

    /// Builds a restored document the first time it is shown, keeping the
    /// frame its window was restored with. Returns false when the file could
    /// not be read; the window is then closed and `onRestoreFailure` reports
    /// it, so a file that went missing is never shown as an empty document.
    @discardableResult
    func buildRestoredDocumentIfNeeded() -> Bool {
        guard let url = pendingRestore, let window else { return true }
        pendingRestore = nil
        let frame = window.frame
        window.applyThemeAppearance(for: ThemeStore.shared.current)
        window.backgroundColor = activeStyleSheet.background
        buildToolbar()
        buildInterface()
        window.setFrame(frame, display: false)
        wireDocument()
        observeTheme()
        installVerticalTabs()
        do {
            try open(url, mode: mode)
            onRestoreBuilt?(url)
            return true
        } catch {
            onRestoreFailure?(error, url)
            window.close()
            return false
        }
    }

    func open(_ url: URL, mode: RenderMode, linkData: Data? = nil, load: DocumentLoad? = nil) throws {
        isOpeningDocument = true
        defer { isOpeningDocument = false }
        let previousProfile = markdownDocument.state.readerProfile
        try markdownDocument.open(url, linkData: linkData, load: load) {
            resetTransientChrome()
            implicitSaveSuppressed = false
            setSplitView(false)
        }
        reviewPanelLocalOnly = linkData != nil
        if markdownDocument.state.readerProfile != previousProfile {
            refreshReaderProfilePresentation()
        }
        prepareReaderProfilePicker()
        clearStaleFullDocumentSelectionIfNeeded()
        let requestedMode = mode.normalizedForEditing
        self.mode = requestedMode

        pathResolver = PathResolver(documentURL: url)
        configureLocalAssetAccess(for: primaryContainer.textView, documentURL: url)

        window?.title = url.lastPathComponent
        window?.subtitle = url.deletingLastPathComponent().lastPathComponent
        window?.representedURL = url
        applyMode(requestedMode)
        applyRenderConfiguration()
        primaryContainer.textView.zoomLevel = markdownDocument.state.zoomLevel
        primaryContainer.textView.foldedHeadingSlugs = markdownDocument.state.foldedHeadings
        primaryContainer.textView.update(
            document: markdownDocument.lastParse,
            dirty: .wholesale,
            preservingSelection: false
        )
        // AppKit keeps the old text view's native selection while the shared
        // storage is replaced. That selection belongs to the previous file,
        // not to this open operation; the deferred restore below will apply
        // this document's persisted caret/selection after the first frame.
        primaryContainer.textView.setSourceSelectedRanges([
            NSRange(location: 0, length: 0)
        ])
        primaryContainer.wantsLayer = true
        primaryContainer.alphaValue = activeStyleSheet.reduceMotion ? 1 : 0
        primaryContainer.layer?.setAffineTransform(CGAffineTransform(translationX: 0, y: -6))
        Motion.run(
            reduceMotion: activeStyleSheet.reduceMotion,
            duration: Motion.quick,
            changes: { _ in
                self.primaryContainer.animator().alphaValue = 1
                self.primaryContainer.layer?.setAffineTransform(.identity)
            }
        )

        scheduleDerivedUIRefresh(immediate: true)
        setSplitView(markdownDocument.state.splitViewEnabled)
        rebuildSiblingScanner(for: url)
        if let bar = visibleFindBar, !siblingSearchActive {
            runFind(bar.currentQuery, scrollToMatch: false)
        }
        applyFocusMode(Preferences.shared.values.focusMode, animated: false)

        // Paint a deterministic first frame. Apply a saved deep offset only
        // after the document surface has had a chance to establish its TextKit
        // viewport; restoring it during the first layout pass can otherwise
        // produce a blank surface until the first user scroll.
        initialRestoreGeneration &+= 1
        let restoreGeneration = initialRestoreGeneration
        initialRestoreViewportY = primaryContainer.scrollView.contentView.bounds.origin.y
        initialRestoreUserScrollGeneration = primaryContainer.textView.userScrollGeneration
        pendingInitialRestoreOffset = 0
        deferredInitialRestoreOffset = markdownDocument.restoredOffset()
        DispatchQueue.main.async { [weak self] in
            guard self?.initialRestoreGeneration == restoreGeneration else { return }
            self?.restoreInitialReadingPositionIfReady()
        }
    }

    private func clearStaleFullDocumentSelectionIfNeeded() {
        let length = markdownDocument.storage.length
        guard length > 0,
              markdownDocument.state.selectionLocation <= 0,
              markdownDocument.state.selectionLength >= length,
              let documentURL = markdownDocument.url
        else { return }
        markdownDocument.state.selectionLocation = 0
        markdownDocument.state.selectionLength = 0
        DocumentStateStore.shared.save(markdownDocument.state, for: documentURL)
    }

    func resetTransientChrome() {
        presentationSwipe.cancelInFlight(finishingSwitch: false)
        derivedUIRefreshWorkItem?.cancel()
        cancelFindWork()
        cancelSiblingSearch()
        autosaveWorkItem?.cancel()
        cachedMetricsDocumentID = nil
        cachedSectionMetrics = []
        cachedWordCount = 0

        stopSpeaking()
        findSession.clear()
        setFindSelectionScope(nil)
        clearFindHighlights()
        findBar?.statusText = ""
        dismissConflictBar()
        dismissChangeSummary()
    }

    private func restoreInitialReadingPositionIfReady() {
        guard let restored = pendingInitialRestoreOffset, window?.isVisible == true else { return }
        guard let clip = primaryContainer?.scrollView.contentView else { return }
        let readerScrolled = initialRestoreUserScrollGeneration.map {
            $0 != primaryContainer.textView.userScrollGeneration
        } ?? false
        if readerScrolled
            || (initialRestoreViewportY.map { abs(clip.bounds.origin.y - $0) > 24 } ?? false) {
            pendingInitialRestoreOffset = nil
            deferredInitialRestoreOffset = nil
            initialRestoreViewportY = nil
            initialRestoreUserScrollGeneration = nil
            return
        }
        pendingInitialRestoreOffset = nil

        window?.layoutIfNeeded()
        rootView.layoutSubtreeIfNeeded()
        primaryContainer.layoutSubtreeIfNeeded()
        primaryContainer.textView.resizeToFitContent()

        // TextKit 2 can defer the first rendering surface when the initial
        // bounds jump straight into a deep, restored section. Prime the
        // document once at the top before applying the saved position. This
        // stays off-screen, but makes the first visible frame deterministic.
        primaryContainer.textView.scroll(toOffset: 0, position: .top, animated: false)
        primaryContainer.textView.prepareForDisplay()
        primaryContainer.textView.displayIfNeeded()
        primaryContainer.textView.scroll(toOffset: restored, position: .top, animated: false)
        primaryContainer.textView.prepareForDisplay()
        primaryContainer.textView.needsDisplay = true
        primaryContainer.scrollView.contentView.needsDisplay = true
        initialRestoreViewportY = clip.bounds.origin.y
        updateBreadcrumbAndGutter()

        let selection = NSRange(
            location: min(markdownDocument.state.selectionLocation, markdownDocument.storage.length),
            length: 0
        )
        let available = markdownDocument.storage.length - selection.location
        primaryContainer.textView.setSourceSelectedRanges([
            NSRange(location: selection.location, length: min(markdownDocument.state.selectionLength, available))
        ])
        window?.makeFirstResponder(primaryContainer.textView)
        switch markdownDocument.unreadChanges {
        case .none:
            break
        case .marked:
            presentUnreadChanges()
        case .previousVersionUnavailable(let reason):
            showChangeSummary(reason == .corrupt
                ? L10n.tr("Changed since you last read it — the previous version is damaged")
                : L10n.tr("Changed since you last read it — the previous version is no longer available"))
        }
        dumpLayoutIfRequested()

        let expectedAfterFirstRestore = initialRestoreViewportY ?? clip.bounds.origin.y
        let restoreGeneration = initialRestoreGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.initialRestoreGeneration == restoreGeneration,
                  abs(clip.bounds.origin.y - expectedAfterFirstRestore) <= 0.5
            else { return }
            self.primaryContainer.textView.scroll(toOffset: restored, position: .top, animated: false)
            self.primaryContainer.textView.prepareForDisplay()
            self.primaryContainer.textView.displayIfNeeded()
            self.primaryContainer.scrollView.contentView.displayIfNeeded()
            self.initialRestoreViewportY = clip.bounds.origin.y
        }

        guard let deferred = deferredInitialRestoreOffset, deferred > 0 else { return }
        deferredInitialRestoreOffset = nil
        let expectedBeforeDeferredRestore = initialRestoreViewportY ?? clip.bounds.origin.y
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.initialRestoreGeneration == restoreGeneration,
                  self.window?.isVisible == true,
                  abs(clip.bounds.origin.y - expectedBeforeDeferredRestore) <= 0.5
            else { return }
            self.window?.layoutIfNeeded()
            self.primaryContainer.layoutSubtreeIfNeeded()
            self.primaryContainer.textView.scroll(toOffset: deferred, position: .top, animated: false)
            self.primaryContainer.textView.prepareForDisplay()
            self.primaryContainer.textView.displayIfNeeded()
            self.primaryContainer.scrollView.contentView.displayIfNeeded()
            self.initialRestoreViewportY = clip.bounds.origin.y
            self.updateBreadcrumbAndGutter()
        }
    }

    func dumpLayoutIfRequested() {
        guard ProcessInfo.processInfo.environment["DOWNRIGHT_DEBUG_LAYOUT"] != nil else { return }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        if ProcessInfo.processInfo.environment["DOWNRIGHT_DEBUG_FIND"] != nil,
           findBar == nil
        {
            showFindBar(replace: false)
            findBar?.alphaValue = 1
            findBar?.layer?.setAffineTransform(.identity)
        }
        if ProcessInfo.processInfo.environment["DOWNRIGHT_DEBUG_PANELS"] != nil {
            if taskPanel == nil { toggleTaskPanel() }
        }
        window?.layoutIfNeeded()
        rootView.layoutSubtreeIfNeeded()
        let lines = [
            "window       \(window?.frame ?? .zero)",
            "contentView  \(window?.contentView?.frame ?? .zero)",
            "rootView     \(rootView.frame)",
            "barStack     \(barStack.frame)  arranged=\(barStack.arrangedSubviews.count)",
            "container    \(primaryContainer.frame)",
            "  scrollView \(primaryContainer.scrollView.frame)",
            "  clipView   \(primaryContainer.scrollView.contentView.frame)",
            "  docView    \(primaryContainer.scrollView.documentView?.frame ?? .zero)",
            "  textView   \(primaryContainer.textView.frame)",
            "  container  \(primaryContainer.textView.textContainer?.size ?? .zero)",
            "  insets     \(primaryContainer.scrollView.contentInsets)",
            "breadcrumb   \(breadcrumbView.frame)  fitting=\(breadcrumbView.fittingSize)",
            "gutter       \(densityGutterView.frame)  fitting=\(densityGutterView.fittingSize)",
            "storage      \(markdownDocument.storage.length) chars",
            "clipBounds   \(primaryContainer.scrollView.contentView.bounds)",
            "tvInContainer \(primaryContainer.textView.convert(primaryContainer.textView.bounds, to: primaryContainer))",
            "scrollBG     \(primaryContainer.scrollView.backgroundColor) drawsBG=\(primaryContainer.scrollView.drawsBackground)",
            "tvBG         \(primaryContainer.textView.styleSheet.background) / \(primaryContainer.textView.backgroundColor)",
            "tvDrawsBG    \(primaryContainer.textView.drawsBackground)",
            "measureWidth \(primaryContainer.textView.styleSheet.measureWidth)",
        ]
        FileHandle.standardError.write(Data(("\n--- Downright layout ---\n" + lines.joined(separator: "\n") + "\n").utf8))

        if let toolbar = window?.toolbar {
            for item in toolbar.items {
                let view = item.view
                FileHandle.standardError.write(Data((
                    "toolbar \(item.itemIdentifier.rawValue) "
                    + "view=\(String(describing: type(of: view))) "
                    + "frame=\(view?.frame ?? .zero) "
                    + "intrinsic=\(view?.intrinsicContentSize ?? .zero) "
                    + "hidden=\(view?.isHidden ?? false)\n"
                ).utf8))
            }
        }

        if let host = inspectorHost {
            var lines = [
                "inspector    host=\(host.frame) safeArea=\(host.safeAreaInsets) "
                + "selected=\(String(describing: host.selectedSection))",
            ]
            for sub in host.subviews {
                lines.append(
                    "  \(type(of: sub)) frame=\(sub.frame) "
                    + "hidden=\(sub.isHidden) alpha=\(sub.alphaValue)"
                )
            }
            FileHandle.standardError.write(Data((lines.joined(separator: "\n") + "\n").utf8))
        }

        guard let directory = ProcessInfo.processInfo.environment["DOWNRIGHT_DEBUG_CAPTURE"] else { return }

        // The titlebar, traffic lights and toolbar are drawn by the window's
        // frame view, not by our content view, so a capture of the content
        // alone shows the document without any of the chrome around it.
        if let frameView = window?.contentView?.superview,
           frameView.bounds.width > 0, frameView.bounds.height > 0,
           let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) {
            frameView.cacheDisplay(in: frameView.bounds, to: rep)
            if let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: directory).appendingPathComponent("window.png"))
            }
        }

        for (name, view) in [("root", rootView!), ("container", primaryContainer as NSView),
                             ("scroll", primaryContainer.scrollView as NSView),
                             ("clip", primaryContainer.scrollView.contentView as NSView),
                             ("textview", primaryContainer.textView as NSView)] {
            guard view.bounds.width > 0, view.bounds.height > 0,
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
            view.cacheDisplay(in: view.bounds, to: rep)
            guard let png = rep.representation(using: .png, properties: [:]) else { continue }
            try? png.write(to: URL(fileURLWithPath: directory).appendingPathComponent("\(name).png"))
        }
        FileHandle.standardError.write(Data("captured to \(directory)\n".utf8))
    }

    private func buildInterface() {
        primaryContainer = MarkdownContainerView(storage: markdownDocument.storage)
        primaryContainer.textView.plantUMLRenderer = LocalPlantUMLRenderer()
        primaryContainer.textView.markdownDelegate = self
        wireKeyEventHandler(primaryContainer.textView)
        primaryContainer.styleSheet = activeStyleSheet
        primaryContainer.topAccessory = breadcrumbView
        primaryContainer.topAccessoryOverlaysContent = false
        primaryContainer.leadingAccessory = densityGutterView
        breadcrumbView.delegate = self
        breadcrumbView.onZoomChange = { [weak self] level in
            self?.setSharedZoom(level)
        }
        breadcrumbView.styleSheet = activeStyleSheet
        densityGutterView.delegate = self
        densityGutterView.styleSheet = activeStyleSheet
        progressRing.styleSheet = activeStyleSheet
        toolbarPresentationControl?.styleSheet = activeStyleSheet

        rootView = DocumentRootView(backgroundColor: activeStyleSheet.background)
        let toolbarGlassBand = ToolbarGlassBand(styleSheet: activeStyleSheet)
        self.toolbarGlassBand = toolbarGlassBand
        barStack = NSStackView()
        barStack.orientation = .vertical
        barStack.spacing = 0
        barStack.distribution = .fill
        barStack.alignment = .centerX

        statusBarView = DocumentStatusBarView(styleSheet: activeStyleSheet)
        statusBarView.isVisible = Preferences.shared.values.showStatusBar

        rootView.addLayoutGuide(documentArea)
        documentAreaLeading = documentArea.leadingAnchor.constraint(equalTo: rootView.leadingAnchor)
        documentAreaTrailing = documentArea.trailingAnchor.constraint(equalTo: rootView.trailingAnchor)
        for view in [toolbarGlassBand, primaryContainer, barStack, statusBarView] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            rootView.addSubview(view)
        }
        barStack.edgeInsets = NSEdgeInsets(top: 14, left: 0, bottom: 0, right: 0)

        let documentController = NSViewController()
        documentController.view = rootView

        let split = NSSplitViewController()
        let document = NSSplitViewItem(viewController: documentController)
        split.addSplitViewItem(document)
        windowSplitController = split
        installFloatingOverlayHost()
        installFloatingSurfaceRetargeting()

        NSLayoutConstraint.activate([
            documentAreaLeading,
            documentAreaTrailing,
            documentArea.topAnchor.constraint(equalTo: rootView.topAnchor),
            documentArea.bottomAnchor.constraint(equalTo: rootView.bottomAnchor),

            primaryContainer!.leadingAnchor.constraint(equalTo: documentArea.leadingAnchor),
            primaryContainer.trailingAnchor.constraint(equalTo: documentArea.trailingAnchor),
            primaryContainer.topAnchor.constraint(equalTo: barStack.bottomAnchor),
            primaryContainer.bottomAnchor.constraint(equalTo: statusBarView.topAnchor),

            statusBarView.leadingAnchor.constraint(equalTo: documentArea.leadingAnchor),
            statusBarView.trailingAnchor.constraint(equalTo: documentArea.trailingAnchor),
            statusBarView.bottomAnchor.constraint(equalTo: rootView.bottomAnchor),

            barStack.leadingAnchor.constraint(equalTo: documentArea.leadingAnchor),
            barStack.trailingAnchor.constraint(equalTo: documentArea.trailingAnchor),
            barStack.topAnchor.constraint(equalTo: rootView.safeAreaLayoutGuide.topAnchor),

            toolbarGlassBand.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            toolbarGlassBand.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            toolbarGlassBand.topAnchor.constraint(equalTo: rootView.topAnchor),
            toolbarGlassBand.bottomAnchor.constraint(equalTo: rootView.safeAreaLayoutGuide.topAnchor),
        ])
    }

    private func installFloatingOverlayHost() {
        guard let hostWindow = window, let split = windowSplitController else { return }

        // Installing a content view resizes the window to it, so it starts at
        // the size the window already has.
        let stage = NSView(frame: NSRect(origin: .zero, size: hostWindow.contentView?.frame.size ?? .zero))
        stage.wantsLayer = false
        let splitView = split.view
        splitView.translatesAutoresizingMaskIntoConstraints = false
        let overlay = FloatingOverlayHostView()
        overlay.wantsLayer = false
        overlay.translatesAutoresizingMaskIntoConstraints = false

        let holder = NSViewController()
        holder.view = stage
        holder.addChild(split)
        floatingOverlayHost = overlay

        if #available(macOS 26.0, *) {
            // Document pixels and floating glass share one native container.
            // The overlay remains inside its content host so AppKit composes
            // NSGlassEffectView against the document below it.
            let glassStage = NSView()
            glassStage.addSubview(splitView)
            glassStage.addSubview(overlay)
            NSLayoutConstraint.activate([
                splitView.leadingAnchor.constraint(equalTo: glassStage.leadingAnchor),
                splitView.trailingAnchor.constraint(equalTo: glassStage.trailingAnchor),
                splitView.topAnchor.constraint(equalTo: glassStage.topAnchor),
                splitView.bottomAnchor.constraint(equalTo: glassStage.bottomAnchor),
                overlay.leadingAnchor.constraint(equalTo: glassStage.leadingAnchor),
                overlay.trailingAnchor.constraint(equalTo: glassStage.trailingAnchor),
                overlay.topAnchor.constraint(equalTo: glassStage.topAnchor),
                overlay.bottomAnchor.constraint(equalTo: glassStage.bottomAnchor),
            ])
            let container = NSGlassEffectContainerView()
            container.translatesAutoresizingMaskIntoConstraints = false
            container.contentView = glassStage
            stage.addSubview(container)
            NSLayoutConstraint.activate([
                container.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
                container.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
                container.topAnchor.constraint(equalTo: stage.topAnchor),
                container.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
            ])
        } else {
            stage.addSubview(splitView)
            stage.addSubview(overlay)
            NSLayoutConstraint.activate([
                splitView.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
                splitView.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
                splitView.topAnchor.constraint(equalTo: stage.topAnchor),
                splitView.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
                overlay.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
                overlay.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
                overlay.topAnchor.constraint(equalTo: stage.topAnchor),
                overlay.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
            ])
        }
        hostWindow.contentViewController = holder
    }

    private func installFloatingSurfaceRetargeting() {
        guard window != nil else { return }
        floatingResizeToken = NotificationCenter.default.addObserver(
            forName: NSWindow.didResizeNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refitFloatingSurface()
            }
        }
    }

    private func buildToolbar() {
        let toolbar = NSToolbar(identifier: "DownrightToolbar.v11")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.sizeMode = .regular
        toolbar.centeredItemIdentifier = Self.modeItem
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
        toolbar.isVisible = true
        window?.toolbar = toolbar
        window?.toolbarStyle = .unified
        window?.titleVisibility = .hidden
    }

    private func wireDocument() {
        NotificationCenter.default.addObserver(
            self, selector: #selector(projectFindSelectionAcrossEdit(_:)),
            name: NSTextStorage.willProcessEditingNotification, object: markdownDocument.storage
        )
        markdownDocument.onWillApplyEdits = { [weak self] edits in
            guard let self else { return }
            for pane in self.documentPanes {
                pane.textView.prepareForExternalDocumentEdits(edits)
            }
        }
        markdownDocument.onReparse = { [weak self] parsed, dirty in
            guard let self else { return }
            if self.splitContainer != nil {
                for pane in self.documentPanes { pane.textView.prepareForSharedDocumentUpdate() }
            }
            self.primaryContainer.textView.update(document: parsed, dirty: dirty)
            self.splitContainer?.textView.update(document: parsed, dirty: dirty)
            self.synchronizePanes(from: self.primaryContainer.textView)
            if Preferences.shared.values.resolvePathTokens {
                self.pathResolver?.warm(parsed.pathTokens.map(\.token)) { [weak self] in
                    guard let self else { return }
                    for pane in self.documentPanes {
                        pane.textView.invalidatePathExistenceCache()
                    }
                    self.primaryContainer.textView.refreshPathExistence()
                    self.splitContainer?.textView.needsDisplay = true
                }
            } else if self.isClearingDisabledPathState {
                self.clearDisabledPathState()
            }
            self.scheduleDerivedUIRefresh()
            self.scheduleFindRefresh()
        }
        markdownDocument.onParseActivity = { [weak self] busy in
            busy ? self?.activityIndicator.begin() : self?.activityIndicator.end()
        }
        markdownDocument.onExternalEvent = { [weak self] event in self?.handleExternalEvent(event) }
        markdownDocument.onSourceEdit = { [weak self] in self?.scheduleAutosave() }
        markdownDocument.onDirtyChanged = { [weak self] dirty in
            self?.window?.isDocumentEdited = dirty
            if dirty { self?.scheduleAutosave() }
        }
        markdownDocument.onPresentationStateChanged = { [weak self] state in
            self?.toolbarDocumentIdentityView?.documentState = state
            self?.conflictBar?.canTakeTheirs = state.externalReadFailure == nil
        }
        markdownDocument.onWillApplyUndoRedo = { [weak self] in
            guard let self else { return }
            for pane in self.documentPanes {
                pane.textView.preserveViewportAcrossUndoRedo()
            }
            self.refitFloatingSurfaceAfterContentChange()
        }
        markdownDocument.onReviewFailure = { [weak self] error in
            self?.presentOperationError(L10n.tr("Couldn’t save review progress"), error: error)
        }
        markdownDocument.onSaveFailure = { [weak self] error in
            self?.presentSaveError(error)
        }
        markdownDocument.currentTopOffsetProvider = { [weak self] in
            self?.containerTextView.topVisibleOffset ?? 0
        }
        markdownDocument.prepareForExternalReplacement = { [weak self] positions in
            let restores: [() -> Void] = self?.documentPanes.map { pane in
                let view = pane.textView
                let ranges = view.sourceSelectedRanges.map(positions.range)
                var anchor = view.captureViewportAnchor()
                anchor.offset = positions.offset(anchor.offset)
                return { [weak view] in
                    view?.setSourceSelectedRanges(ranges, preservingEditCaret: true)
                    view?.preserveReadingPositionOnNextUpdate(anchor)
                }
            } ?? []
            return { restores.forEach { $0() } }
        }
        markdownDocument.onExternalWriteActivity = { [weak self] busy in
            busy ? self?.activityIndicator.begin() : self?.activityIndicator.end()
        }
        markdownDocument.onFileRenamed = { [weak self] newURL in
            self?.adoptRenamedFile(newURL)
        }
        markdownDocument.changes.onChange = { [weak self] in self?.refreshChangeDecorations() }
    }

    private func observeTheme() {
        themeObservation = ThemeStore.shared.observe { [weak self] theme in
            guard let self, let window = self.window else { return }
            window.applyThemeAppearance(for: theme)
            self.rebuildStyleSheet(theme: theme)
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(preferencesDidChange),
            name: Preferences.didChange, object: nil
        )
        // NSWorkspace posts this on its own centre, not the default one.
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(accessibilityDisplayOptionsDidChange),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil
        )
    }

    @objc private func accessibilityDisplayOptionsDidChange() {
        rebuildStyleSheet(theme: ThemeStore.shared.current)
    }

    @objc private func preferencesDidChange() {
        let shouldResolvePathTokens = Preferences.shared.values.resolvePathTokens
        let pathResolutionChanged = shouldResolvePathTokens != resolvesPathTokens
        resolvesPathTokens = shouldResolvePathTokens
        window?.applyThemeAppearance(for: ThemeStore.shared.current)
        rebuildStyleSheet(theme: ThemeStore.shared.current)
        applyFocusMode(Preferences.shared.values.focusMode, animated: true)
        applyStatusBarPreference()
        rebuildSiblingScannerIfFoldersChanged()
        if pathResolutionChanged {
            refreshPathResolutionPreference(enabled: shouldResolvePathTokens)
        }
    }

    private func refreshPathResolutionPreference(enabled: Bool) {
        pathResolver?.invalidate()
        for pane in documentPanes {
            pane.textView.invalidatePathExistenceCache()
        }
        guard enabled else {
            isClearingDisabledPathState = true
            clearDisabledPathState()
            return
        }
        isClearingDisabledPathState = false
        pathResolver?.warm(markdownDocument.lastParse.pathTokens.map(\.token)) { [weak self] in
            guard let self, self.resolvesPathTokens else { return }
            for pane in self.documentPanes {
                pane.textView.invalidatePathExistenceCache()
            }
            self.primaryContainer.textView.refreshPathExistence()
            self.splitContainer?.textView.needsDisplay = true
        }
    }

    private func clearDisabledPathState() {
        guard !resolvesPathTokens else {
            isClearingDisabledPathState = false
            return
        }
        for pane in documentPanes {
            pane.textView.invalidatePathExistenceCache()
        }
        primaryContainer.textView.refreshPathExistence { [weak self] in
            guard let self, !self.resolvesPathTokens else { return }
            self.isClearingDisabledPathState = false
            self.splitContainer?.textView.needsDisplay = true
        }
    }

    func applyStatusBarPreference() {
        statusBarView.isVisible = Preferences.shared.values.showStatusBar
    }

    private func adoptRenamedFile(_ newURL: URL) {
        window?.title = newURL.lastPathComponent
        window?.subtitle = newURL.deletingLastPathComponent().lastPathComponent
        window?.representedURL = newURL
        configureLocalAssetAccess(for: primaryContainer.textView, documentURL: newURL)
        if let splitContainer {
            configureLocalAssetAccess(for: splitContainer.textView, documentURL: newURL)
        }
        pathResolver = PathResolver(documentURL: newURL)
        rebuildSiblingScanner(for: newURL)
        dismissConflictBar()
        showChangeSummary("Renamed to \(newURL.lastPathComponent)")
    }

    /// Sibling search is the only thing that lists or watches the folder, so a
    /// window has no scanner until that search first opens.
    func makeSiblingScannerIfNeeded() {
        guard scanner == nil, let url = markdownDocument.url else { return }
        scanner = SiblingScanner(
            documentURL: url,
            extraDirectories: Preferences.shared.values.siblingScanDirectories
        )
    }

    /// Points an existing scanner at the file and folders that are now current.
    private func rebuildSiblingScanner(for url: URL) {
        guard scanner != nil else { return }
        scanner = SiblingScanner(
            documentURL: url,
            extraDirectories: Preferences.shared.values.siblingScanDirectories
        )
    }

    /// Without this, editing the extra-folder list in Settings would do
    /// nothing until the document was reopened.
    private func rebuildSiblingScannerIfFoldersChanged() {
        guard let scanner, let url = markdownDocument.url,
              scanner.extraDirectories != Preferences.shared.values.siblingScanDirectories
        else { return }
        rebuildSiblingScanner(for: url)
    }

    func applyStyleSheet() {
        primaryContainer.styleSheet = activeStyleSheet
        splitContainer?.styleSheet = activeStyleSheet
        splitViewContainer?.styleSheet = activeStyleSheet
        breadcrumbView.styleSheet = activeStyleSheet
        densityGutterView.styleSheet = activeStyleSheet
        statusBarView.styleSheet = activeStyleSheet
        verticalTabs?.styleSheet = activeStyleSheet
        verticalTabsButton?.styleSheet = activeStyleSheet
        progressRing.styleSheet = activeStyleSheet
        taskPanel?.styleSheet = activeStyleSheet
        floatingSurface?.styleSheet = activeStyleSheet
        findBar?.styleSheet = activeStyleSheet
        searchInspector?.styleSheet = activeStyleSheet
        historyInspector?.styleSheet = activeStyleSheet
        conflictBar?.styleSheet = activeStyleSheet
        changeSummaryBar?.styleSheet = activeStyleSheet
        (inspectorHost?.content(for: .context) as? PassageReviewView)?.styleSheet = activeStyleSheet
        searchResults?.styleSheet = activeStyleSheet
        frontMatterEditor?.styleSheet = activeStyleSheet
        assetDoctorPanel?.styleSheet = activeStyleSheet
        inspectorHost?.styleSheet = activeStyleSheet
        (inspectorHost?.content(for: .readerProfiles) as? ReaderProfilePickerView)?.styleSheet = activeStyleSheet
        (inspectorHost?.content(for: .context) as? DocumentLensView)?.styleSheet = activeStyleSheet
        (rootView as? DocumentRootView)?.backgroundColor = activeStyleSheet.background
        toolbarGlassBand?.styleSheet = activeStyleSheet
        toolbarPresentationControl?.styleSheet = activeStyleSheet
        window?.backgroundColor = activeStyleSheet.background
        applyRenderConfiguration()
    }

    private func applyRenderConfiguration() {
        let configuration = renderConfiguration
        for pane in documentPanes where pane.textView.configuration != configuration {
            pane.textView.configuration = configuration
        }
    }

    func applyMode(_ newMode: RenderMode) {
        let newMode = newMode.normalizedForEditing
        mode = newMode
        for pane in documentPanes where pane.textView.mode != newMode {
            if !activeStyleSheet.reduceMotion, pane.textView.window != nil {
                pane.textView.wantsLayer = true
                pane.textView.layer?.removeAnimation(forKey: "mode-crossfade")
                let transition = CATransition()
                transition.type = .fade
                transition.duration = Motion.standard
                transition.timingFunction = Motion.timing(.decelerate)
                pane.textView.layer?.add(transition, forKey: "mode-crossfade")
            }
            pane.textView.mode = newMode
        }
        markdownDocument.state.mode = .live
        refreshSourceFocusToolbar()
        window?.toolbar?.validateVisibleItems()
    }

    var documentPanes: [MarkdownContainerView] {
        [primaryContainer, splitContainer].compactMap { $0 }
    }

    func synchronizePanes(
        from source: MarkdownTextView,
        selection: Bool = false,
        viewport: Bool = false
    ) {
        guard splitContainer != nil, !isSynchronizingPanes else { return }
        isSynchronizingPanes = true
        defer { isSynchronizingPanes = false }

        let sharedSelection = selection ? source.sourceSelectedRanges : nil
        let sharedAnchor = viewport
            ? (source.inFlightScrollDestinationAnchor() ?? source.captureViewportAnchor())
            : nil
        for pane in documentPanes where pane.textView !== source {
            let textView = pane.textView
            if textView.configuration != source.configuration { textView.configuration = source.configuration }
            if textView.mode != source.mode { textView.mode = source.mode }
            if textView.zoomLevel != source.zoomLevel { textView.zoomLevel = source.zoomLevel }
            if textView.foldedHeadingSlugs != source.foldedHeadingSlugs {
                textView.foldedHeadingSlugs = source.foldedHeadingSlugs
            }
            if textView.sourceFocus != source.sourceFocus {
                switch source.sourceFocus {
                case .none:
                    textView.clearSourceFocus()
                case .document:
                    textView.focusEntireSource()
                case .scoped(let range):
                    textView.focusSource(in: range)
                }
            }
            if let sharedSelection {
                textView.setSourceSelectedRanges(sharedSelection)
            }
            if let sharedAnchor {
                textView.restoreReadingPosition(sharedAnchor)
            }
        }
        markdownDocument.state.zoomLevel = source.zoomLevel
        markdownDocument.state.foldedHeadings = source.foldedHeadingSlugs
    }

    func setSharedZoom(_ level: ZoomLevel) {
        let source = containerTextView
        source.zoomLevel = level
        synchronizePanes(from: source)
        markdownDocument.state.zoomLevel = level
        breadcrumbView.zoomLevel = level
        announceTransientStatus(zoomAnnouncement(level))
    }

    private func zoomAnnouncement(_ level: ZoomLevel) -> String {
        switch level {
        case .h1: return L10n.tr("Top level — top-level headings")
        case .h2: return L10n.tr("Two levels — headings through level two")
        case .headings: return L10n.tr("Headings — all headings")
        case .skeleton: return L10n.tr("Skeleton — headings, first sentences, artifacts")
        case .everything: return L10n.tr("Everything — all content visible")
        }
    }

    func setSharedFolds(_ folded: Set<String>, from source: MarkdownTextView? = nil) {
        let source = source ?? containerTextView
        source.foldedHeadingSlugs = folded
        synchronizePanes(from: source)
        markdownDocument.state.foldedHeadings = folded
    }

    func scheduleDerivedUIRefresh(immediate: Bool = false) {
        derivedUIRefreshWorkItem?.cancel()
        if immediate {
            refreshDerivedUI()
            return
        }
        let work = DispatchWorkItem { [weak self] in self?.refreshDerivedUI() }
        derivedUIRefreshWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    private func scheduleFindRefresh() {
        guard let bar = visibleFindBar else {
            clearFindHighlights()
            return
        }
        guard !currentFindQuery.isEmpty, findQueryWorkItem == nil else { return }
        findRefreshWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self, weak bar] in
            guard let self, let bar, self.visibleFindBar === bar else { return }
            self.findRefreshWorkItem = nil
            guard self.findQueryWorkItem == nil else { return }
            self.updateFindSessionAsync(
                self.currentFindQuery.resolvingScope(self.findSelectionScope),
                preservingCurrentMatch: true,
                revealingMatches: false,
                scrollToMatch: false,
                refreshSiblings: false
            )
        }
        findRefreshWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04, execute: work)
    }

    func scheduleFindQuery(_ query: FindQuery, from bar: FindBarView) {
        guard visibleFindBar === bar else { return }
        cancelFindWork()
        stageSiblingSearch(for: query)
        guard !query.isEmpty else {
            runFind(query)  // clearing the field must take effect immediately
            return
        }
        let revision = markdownDocument.revision
        let work = DispatchWorkItem { [weak self, weak bar] in
            guard let self, let bar, self.visibleFindBar === bar else { return }
            self.findQueryWorkItem = nil
            let scrollToMatch = self.markdownDocument.revision == revision
            self.updateFindSessionAsync(
                query.resolvingScope(self.findSelectionScope),
                preservingCurrentMatch: !scrollToMatch,
                revealingMatches: scrollToMatch,
                scrollToMatch: scrollToMatch,
                refreshSiblings: true
            )
        }
        findQueryWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: work)
    }

    private func cancelFindWork() {
        findRefreshWorkItem?.cancel()
        findRefreshWorkItem = nil
        findQueryWorkItem?.cancel()
        findQueryWorkItem = nil
        findSession.cancelPendingSearch()
    }

    private func scheduleAutosave() {
        implicitSaveSuppressed = false
        guard Preferences.shared.values.autosaveEnabled,
              markdownDocument.url != nil else { return }
        autosaveWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.autosaveIfNeeded() }
        autosaveWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: work)
    }

    // The user can turn autosave off after typing. Both the idle timer
    // and an occlusion change must consult the live policy, and neither
    // may write a provisional IME candidate from either pane.
    func autosaveIfNeeded() {
        guard !implicitSaveSuppressed, Preferences.shared.values.autosaveEnabled,
              markdownDocument.url != nil, markdownDocument.isDirty,
              !documentPanes.contains(where: { $0.textView.hasMarkedText() }) else { return }
        _ = markdownDocument.saveIfNeeded()
    }

    func markdownTextViewDidFinishComposition(_ view: MarkdownTextView) {
        guard markdownDocument.isDirty, !implicitSaveSuppressed else { return }
        scheduleAutosave()
    }

    func refreshDerivedUI() {
        let parsed = markdownDocument.lastParse
        let source = containerTextView
        let metrics = sectionMetrics(for: parsed)
        if let taskPanel, isTaskPanelFloating {
            taskPanel.update(tasks: parsed.tasks, headings: parsed.headings)
            refitFloatingSurface()
        }
        frontMatterEditor?.document = parsed
        if let assetDoctorPanel { configureAssetDoctor(assetDoctorPanel) }
        if isInspectorShowing(.context) { refreshDocumentLens() }
        refreshDiagnosticsPanels()
        refreshVisualDebuggerIfVisible()
        refreshReviewPanelIfVisible()
        refreshPassageReview()
        let completedTasks = parsed.tasks.reduce(into: 0) { count, task in
            if task.isChecked { count += 1 }
        }
        progressRing.progress = (done: completedTasks, total: parsed.tasks.count)
        refreshToolbarSelectionState()

        refreshDensityBands(metrics: metrics)
        lastBreadcrumbHeadingIndex = .min
        refreshBreadcrumb()
        markdownDocument.state.zoomLevel = source.zoomLevel
        markdownDocument.state.foldedHeadings = source.foldedHeadingSlugs
        updateFocusDimmingViews()
    }

    private func sectionMetrics(for parsed: ParsedDocument) -> [ReadingMetrics] {
        let id = ObjectIdentifier(parsed.root)
        if cachedMetricsDocumentID == id { return cachedSectionMetrics }
        let metrics = Metrics.sectionMetrics(parsed)
        cachedMetricsDocumentID = id
        cachedSectionMetrics = metrics
        cachedWordCount = metrics.reduce(0) { $0 + $1.words }
        if cachedWordCount == 0, parsed.length > 0 {
            cachedWordCount = markdownDocument.text.split(whereSeparator: { $0.isWhitespace }).count
        }
        return metrics
    }

    func noteVisibleChangeMarks() {
        let view = containerTextView
        let visible = view.enclosingScrollView?.documentVisibleRect ?? view.visibleRect
        let origin = view.textContainerOrigin
        let top = view.topVisibleOffset
        let bottom = view.sourceOffset(
            at: NSPoint(x: origin.x + 1, y: max(visible.maxY - 1, visible.minY))
        )
        markdownDocument.changes.noteVisibleRange(
            NSRange(location: min(top, bottom), length: abs(bottom - top))
        )
        toolbarDocumentIdentityView?.hasExternalChanges = markdownDocument.changes.unreadCount > 0
    }

    func refreshDensityBands(metrics: [ReadingMetrics]? = nil) {
        primaryContainer.refreshMarginNotes()
        splitContainer?.refreshMarginNotes()
        let parsed = markdownDocument.lastParse
        _ = metrics ?? sectionMetrics(for: parsed)
        let wordCount = cachedWordCount
        let readMinutes = max(1, (wordCount + 199) / 200)
        densityGutterView.metricsSummary = L10n.tr("%lld words · %lld min read", wordCount, readMinutes)
        statusBarView.hasFileURL = markdownDocument.url != nil
        densityGutterView.bands = DensityGutterView.bands(
            for: parsed, changes: [], searchHits: primaryContainer.textView.searchHits
        )
        let length = CGFloat(max(1, parsed.length))
        let source = containerTextView
        let current = visibleHeadingIndex(at: source.topVisibleOffset)
        densityGutterView.outlineEntries = parsed.headings.enumerated().map { index, heading in
            DensityOutlineEntry(
                title: heading.title,
                level: heading.level,
                fraction: CGFloat(heading.range.location) / length,
                isCurrent: index == current
            )
        }
        densityGutterView.needsDisplay = true
    }

    func refreshBreadcrumb() {
        breadcrumbView.zoomLevel = containerTextView.zoomLevel
        let offset = containerTextView.topVisibleOffset
        let headings = markdownDocument.lastParse.headings
        let resolved = visibleHeadingIndex(at: offset)
        let cacheKey = resolved ?? -1
        guard cacheKey != lastBreadcrumbHeadingIndex else { return }
        lastBreadcrumbHeadingIndex = cacheKey
        guard var index = resolved ?? headings.indices.first else {
            breadcrumbView.trail = []
            return
        }
        var trail: [(index: Int, title: String, level: Int)] = []
        while true {
            let heading = headings[index]
            trail.insert((index, heading.title, heading.level), at: 0)
            guard let parent = heading.parentIndex else { break }
            index = parent
        }
        breadcrumbView.trail = trail
    }

    func visibleHeadingIndex(at offset: Int) -> Int? {
        let headings = markdownDocument.lastParse.headings
        var low = 0
        var high = headings.count
        while low < high {
            let middle = (low + high) / 2
            if headings[middle].range.location <= offset {
                low = middle + 1
            } else {
                high = middle
            }
        }
        return low > 0 ? low - 1 : nil
    }

    func refreshChangeDecorations() {
        // Highlights belong to the active review, never to casual reading.
        if passagePanel == nil || markdownDocument.changes.isEmpty { clearPassageHighlight() }
        scheduleDerivedUIRefresh()
    }

    func markChangesReviewed() {
        guard !markdownDocument.changes.isEmpty else { return }
        let count = markdownDocument.changes.count
        markdownDocument.changes.clear()
        dismissChangeSummary()
        toolbarDocumentIdentityView?.hasExternalChanges = false
        announceTransientStatus(
            count == 1
                ? L10n.tr("Marked 1 change as reviewed")
                : L10n.tr("Marked %lld changes as reviewed", count)
        )
    }

    private func handleExternalEvent(_ event: MarkdownDocument.ExternalEvent) {
        switch event {
        case .applied(let hunks):
            refreshChangeDecorations()
            pathResolver?.invalidate()
            scheduleFindRefresh()
            guard !hunks.isEmpty else { return }
            toolbarDocumentIdentityView?.hasExternalChanges = true
            showChangeSummary()

        case .conflict(let conflict):
            refreshPassageReview()
            toolbarDocumentIdentityView?.hasExternalChanges = true
            pendingConflict = conflict
            showConflictBar(
                conflict.changedBlockCount == 1
                    ? L10n.tr("Changed on disk — 1 block")
                    : L10n.tr("Changed on disk — %lld blocks", conflict.changedBlockCount)
            )

        case .conflictResolved:
            refreshPassageReview()
            dismissConflictBar()
            toolbarDocumentIdentityView?.hasExternalChanges = markdownDocument.changes.unreadCount > 0

        case .fileRemoved:
            refreshPassageReview()
            toolbarDocumentIdentityView?.documentState = .init(
                phase: .changedOnDisk, provenance: nil, detail: L10n.tr("File missing")
            )
            showConflictBar(L10n.tr("File was moved or deleted"), situation: .missing)

        case .fileRestored:
            dismissConflictBar()
        }
    }

    private func presentUnreadChanges() {
        guard markdownDocument.changes.unreadCount > 0 else { return }
        showChangeSummary()
        refreshChangeDecorations()
    }

    private var changeSummaryTopInset: CGFloat { 14 }

    func refreshChangeSummaryTopInset() {
        changeSummaryTopConstraint?.constant = changeSummaryTopInset
    }

    func showChangeSummary(_ message: String? = nil) {
        changeSummaryDismissWorkItem?.cancel()
        if changeSummaryBar == nil {
            let bar = ChangeSummaryBarView()
            bar.delegate = self
            bar.styleSheet = activeStyleSheet
            changeSummaryBar = bar
            bar.translatesAutoresizingMaskIntoConstraints = false
            rootView.addSubview(bar, positioned: .above, relativeTo: nil)
            let top = bar.topAnchor.constraint(
                equalTo: rootView.safeAreaLayoutGuide.topAnchor,
                constant: changeSummaryTopInset
            )
            changeSummaryTopConstraint = top
            NSLayoutConstraint.activate([
                top,
                bar.trailingAnchor.constraint(equalTo: rootView.trailingAnchor, constant: -16),
            ])
        }
        refreshChangeSummaryTopInset()
        changeSummaryBar?.configure(
            message: message,
            summary: ChangeSummaryBarView.Summary(
                marks: markdownDocument.changes.unreadMarks,
                documentLength: markdownDocument.text.utf16.count
            )
        )
        rootView.needsLayout = true
        rootView.layoutSubtreeIfNeeded()
        animateChangeSummaryInIfNeeded()
        if changeSummaryBar?.isHovered != true { scheduleChangeSummaryDismissal() }
    }

    func showConflictBar(_ message: String, situation: ConflictBarView.Situation = .changed) {
        if conflictBar == nil {
            let bar = ConflictBarView()
            bar.delegate = self
            bar.styleSheet = activeStyleSheet
            conflictBar = bar
            barStack.addArrangedSubview(bar)
            bar.widthAnchor.constraint(equalTo: barStack.widthAnchor).isActive = true
        }
        conflictBar?.situation = situation
        conflictBar?.message = message
        conflictBar?.canTakeTheirs = markdownDocument.presentationState.externalReadFailure == nil
        rootView.needsLayout = true
    }

    func dismissConflictBar() {
        if let conflictBar {
            barStack.removeArrangedSubview(conflictBar)
            conflictBar.removeFromSuperview()
        }
        conflictBar = nil
        pendingConflict = nil
        rootView.needsLayout = true
    }

    func dismissChangeSummary() {
        changeSummaryDismissWorkItem?.cancel()
        changeSummaryDismissWorkItem = nil
        if let changeSummaryBar {
            changeSummaryBar.removeFromSuperview()
        }
        changeSummaryBar = nil
        rootView.needsLayout = true
    }

    func scheduleChangeSummaryDismissal() {
        changeSummaryDismissWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.animateChangeSummaryOut() }
        changeSummaryDismissWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: work)
    }

    private func animateChangeSummaryInIfNeeded() {
        guard let bar = changeSummaryBar else { return }
        bar.layer?.removeAllAnimations()
        guard !activeStyleSheet.reduceMotion, let layer = bar.layer else {
            bar.alphaValue = 1
            return
        }

        let transform = CAKeyframeAnimation(keyPath: "transform")
        transform.values = [
            CATransform3DMakeScale(0.72, 0.82, 1),
            CATransform3DMakeScale(1.04, 0.96, 1),
            CATransform3DIdentity,
        ]
        transform.keyTimes = [0, 0.64, 1]
        transform.timingFunctions = [
            CAMediaTimingFunction(name: .easeOut),
            CAMediaTimingFunction(name: .easeInEaseOut),
        ]
        transform.duration = 0.42

        let opacity = CABasicAnimation(keyPath: "opacity")
        opacity.fromValue = 0
        opacity.toValue = 1
        opacity.duration = 0.20
        layer.add(transform, forKey: "change-toast-materialize")
        layer.add(opacity, forKey: "change-toast-fade-in")
        bar.alphaValue = 1
    }

    private func animateChangeSummaryOut() {
        guard let bar = changeSummaryBar else { return }
        changeSummaryDismissWorkItem = nil
        guard !activeStyleSheet.reduceMotion, let layer = bar.layer else {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.16
                bar.animator().alphaValue = 0
            } completionHandler: { [weak self] in
                Task { @MainActor in self?.dismissChangeSummary() }
            }
            return
        }

        let group = CAAnimationGroup()
        let transform = CAKeyframeAnimation(keyPath: "transform")
        transform.values = [
            CATransform3DIdentity,
            CATransform3DMakeScale(1.03, 0.94, 1),
            CATransform3DMakeScale(0.62, 0.74, 1),
        ]
        transform.keyTimes = [0, 0.30, 1]
        let opacity = CABasicAnimation(keyPath: "opacity")
        opacity.fromValue = 1
        opacity.toValue = 0
        group.animations = [transform, opacity]
        group.duration = 0.34
        group.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        group.isRemovedOnCompletion = false
        group.fillMode = .forwards
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in self?.dismissChangeSummary() }
        layer.add(group, forKey: "change-toast-dematerialize")
        CATransaction.commit()
    }

    deinit {
        if let floatingResizeToken {
            NotificationCenter.default.removeObserver(floatingResizeToken)
        }
    }

    private func presentFloatingSurface(_ surface: FloatingPanelSurface) {
        guard let window, let target = window.contentView else { return }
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
        child.appearance = ChromeGlass.materialAppearance(activeStyleSheet)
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
                self.refreshToolbarSelectionState()
            }
        }
        let sourceAnchor = floatingSourceAnchor(in: window)
        floatingControlAnchorFrame = sourceAnchor.frame
        let sourceFrame = window.convertToScreen(sourceAnchor.frame)
        if morphsFromControl {
            progressRing.alphaValue = 0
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
                surface.startAnchorPresentation()
                DispatchQueue.main.asyncAfter(deadline: .now() + Motion.deliberate * 0.58) {
                    [weak self, weak surface] in
                    guard let self, let surface, self.floatingSurface === surface else { return }
                    self.revealProgressRing()
                    surface.playMorphArrivalDetails()
                }
            }
        } else {
            surface.presentFromSliver(animated: !activeStyleSheet.reduceMotion)
            if !activeStyleSheet.reduceMotion {
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + Motion.floatingContentRevealLead
                ) { [weak self, weak surface] in
                    guard let self, let surface, self.floatingSurface === surface else { return }
                    surface.playMorphArrivalDetails()
                }
            }
            focusFloatingSurface(surface)
        }
        refreshToolbarSelectionState()
    }

    private func dismissFloatingSurface() {
        guard let surface = floatingSurface else {
            removeFloatingSurface()
            return
        }
        if usesFloatingControlMorph, let window, floatingControlAnchorFrame.width > 1,
           floatingControlAnchorFrame.height > 1 {
            let source = window.convertToScreen(floatingControlAnchorFrame)
            surface.dismissToAnchor(source, animated: true)
            return
        }
        surface.dismissToSliver(animated: !activeStyleSheet.reduceMotion)
    }

    private var usesFloatingControlMorph: Bool {
        guard let window else { return false }
        return !activeStyleSheet.reduceMotion && window.isVisible && window.screen != nil
    }

    private func revealProgressRing() {
        guard !activeStyleSheet.reduceMotion else {
            progressRing.alphaValue = 1
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Motion.quick
            context.timingFunction = Motion.timing(.easeOut)
            progressRing.animator().alphaValue = 1
        }
    }

    private func removeFloatingSurface() {
        if let documentWindow = window as? DocumentWindow {
            documentWindow.floatingSurface = nil
            documentWindow.onFloatingOutsideMouseDown = nil
            documentWindow.onFloatingCancel = nil
        }
        if let floatingActivationObserver {
            NotificationCenter.default.removeObserver(floatingActivationObserver)
            self.floatingActivationObserver = nil
        }
        floatingPanelWindow?.orderOut(nil)
        if let parent = window, let child = floatingPanelWindow {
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
        if let workspace = removeWorkspaceSidebar() {
            inspectorHost?.removeContent(workspace, section: .context)
        }
        viewportRepairs.forEach { $0() }
    }

    private func floatingDestinationAnchor(in window: NSWindow) -> NSRect {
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

    private func floatingSourceAnchor(in window: NSWindow) -> Motion.MorphAnchor {
        let destination = floatingDestinationAnchor(in: window)
        let side = TaskProgressRing.morphSide
        if progressRing.window === window {
            let ring = progressRing.convert(progressRing.bounds, to: nil)
            return Motion.MorphAnchor(
                frame: NSRect(
                    x: ring.midX - side / 2,
                    y: ring.midY - side / 2,
                    width: side,
                    height: side
                ),
                cornerRadius: side / 2,
                tint: activeStyleSheet.accent.withAlphaComponent(0.10)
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
            tint: activeStyleSheet.accent.withAlphaComponent(0.10)
        )
    }

    private func floatingHeightCap(in target: NSView, for surface: FloatingPanelSurface) -> CGFloat {
        let availableHeight = max(0, target.bounds.height - target.safeAreaInsets.top)
        let fraction = surface.prefersFullHeight ? 1 : FloatingPanelSurface.Top.windowHeightFraction
        let ceiling = availableHeight - 2 * PanelMetrics.floatingMargin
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
            x: target.bounds.width + documentAreaTrailing.constant - width - margin,
            y: y,
            width: width,
            height: height
        )
    }

    private func screenFrame(_ frame: NSRect, in view: NSView, window: NSWindow) -> NSRect {
        window.convertToScreen(view.convert(frame, to: nil))
    }

    private func refitFloatingSurface(animated: Bool = true) {
        guard let surface = floatingSurface, !surface.isDismissing,
              let window, let target = window.contentView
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

    func refitFloatingSurfaceAfterContentChange() {
        refitFloatingSurface()
    }

    private func focusFloatingSurface(_ surface: FloatingPanelSurface) {
        guard let panelWindow = surface.window else { return }
        panelWindow.makeKey()
        if let host = surface.content as? InspectorHostView {
            host.focusForPresentation()
        } else {
            panelWindow.makeFirstResponder(surface.content)
        }
    }

    private func restoreFloatingPanelWindow() {
        guard let surface = floatingSurface,
              let panelWindow = floatingPanelWindow,
              panelWindow.parent === window,
              surface.window === panelWindow,
              !surface.isDismissing else { return }
        panelWindow.orderFrontRegardless()
        if !panelWindow.isKeyWindow { panelWindow.makeKey() }
    }

    private func restoreFloatingFocusAndClose() {
        guard floatingSurface != nil else { return }
        closeInspector()
    }

    func toggleTaskPanel() {
        if isTaskPanelFloating {
            closeTaskPanel()
            return
        }
        showInInspector(ensureTaskPanel(), section: .tasks)
    }

    private func ensureTaskPanel() -> TaskPanelView {
        if let taskPanel { return taskPanel }
        let panel = TaskPanelView()
        panel.delegate = self
        panel.styleSheet = activeStyleSheet
        panel.onContentSizeChange = { [weak self] in self?.refitFloatingSurface() }
        panel.onImmediateContentSizeChange = { [weak self] in
            self?.refitFloatingSurface(animated: false)
        }
        panel.onClose = { [weak self] in self?.closeTaskPanel() }
        taskPanel = panel
        return panel
    }

    /// Route this at the document controller because AppKit resolves menu
    /// equivalents before the focused table receives key events.
    func handleNewDocumentCommand() -> Bool {
        guard isTaskPanelFloating, let taskPanel else { return false }
        taskPanel.beginNewTaskForCommand()
        return true
    }

    func closeTaskPanel() {
        guard taskPanel != nil else { return }
        progressRing.isActive = false
        closeInspector()
        refreshToolbarSelectionState()
    }

    func installTrailing(_ view: NSView, title: String? = nil) {
        showInInspector(view, section: .context, title: title)
    }

    func dismissTrailing(_ view: NSView) {
        inspectorHost?.removeContent(view, section: .context)
        if inspectorHost?.hasContent != true { closeInspector() }
        else { refreshToolbarSelectionState() }
    }

    func showInInspector(_ view: NSView, section: InspectorSection, title: String? = nil) {
        if floatingSurface?.isDismissing == true {
            removeFloatingSurface()
        }
        let host: InspectorHostView
        if let inspectorHost { host = inspectorHost }
        else {
            let created = InspectorHostView()
            created.styleSheet = activeStyleSheet
            created.onClose = { [weak self] in
                self?.closeInspector()
            }
            created.onSelectionChange = { [weak self] section in
                self?.inspectorSelectionDidChange(section)
            }
            created.contentProvider = { [weak self] section in
                self?.makeInspectorContent(for: section)
            }
            inspectorHost = created
            host = created
        }
        let opening = floatingSurface == nil
        if opening {
            floatingFocusRestoreView = window?.firstResponder as? NSView
            prepareReaderProfilePicker()
        }
        let selectionChanged = host.selectedSection != section
        if section == .context, let workspaceSidebar, workspaceSidebar !== view {
            removeWorkspaceSidebar()
        }
        if passagePanel != nil, !(view is PassageReviewView) { clearPassageHighlight() }
        host.setContent(view, section: section, title: title)
        if !selectionChanged { refreshInspectorContent(for: section) }

        if opening {
            let surface = FloatingPanelSurface(styleSheet: activeStyleSheet, content: host)
            surface.onClose = { [weak self] in self?.closeInspector() }
            presentFloatingSurface(surface)
        } else if let surface = floatingSurface {
            if !selectionChanged { refitFloatingSurface() }
            focusFloatingSurface(surface)
        }
        progressRing.isActive = isTaskPanelFloating
        refreshToolbarSelectionState()
    }

    private func makeInspectorContent(for section: InspectorSection) -> NSView? {
        switch section {
        case .tasks: ensureTaskPanel()
        case .history: ensureHistoryInspector()
        case .readerProfiles: makeReaderProfilePicker()
        case .context: makeDocumentLensPanel()
        case .search: nil
        }
    }

    private func refreshInspectorContent(for section: InspectorSection?) {
        switch section {
        case .tasks:
            let parsed = markdownDocument.lastParse
            taskPanel?.update(tasks: parsed.tasks, headings: parsed.headings)
        case .history:
            historyInspector?.versions = markdownDocument.versions()
        case .context:
            refreshDocumentLens()
        case .readerProfiles:
            readerProfilePicker?.reloadSavedProfiles()
        case .search, nil:
            break
        }
    }

    private func inspectorSelectionDidChange(_ section: InspectorSection?) {
        if section != .context { clearPassageHighlight() }
        else if let panel = passagePanel { refreshPassageReview(index: panel.preview?.index, navigate: false) }
        refreshInspectorContent(for: section)
        progressRing.isActive = isTaskPanelFloating
        refreshToolbarSelectionState()
        cancelSiblingSearch()
        if let bar = visibleFindBar, searchInspector != nil {
            runFind(bar.currentQuery, scrollToMatch: false)
        } else if section != .search, let bar = searchInspector?.findBar {
            suspendFindPresentation(bar)
        }
        if section != nil { refitFloatingSurface() }
    }

    func closeInspector(restoringFocus: Bool = true) {
        if passagePanel != nil { clearPassageHighlight() }
        cancelSiblingSearch()
        guard floatingSurface != nil else {
            refreshToolbarSelectionState()
            return
        }
        if let bar = visibleFindBar, searchInspector != nil {
            suspendFindPresentation(bar)
        }
        progressRing.isActive = false
        floatingDismissViewportRepairs = documentPanes.map { $0.textView.makeViewportRepair() }
        let restore = floatingFocusRestoreView
        dismissFloatingSurface()
        if restoringFocus {
            window?.makeKey()
            if let restore, restore.window === window {
                window?.makeFirstResponder(restore)
            } else {
                window?.makeFirstResponder(primaryContainer.textView)
            }
        }
        floatingFocusRestoreView = nil
        refreshToolbarSelectionState()
    }

    func retainTimeline(_ controller: NSWindowController) {
        auxiliaryWindows.append(controller)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(auxiliaryWindowWillClose(_:)),
            name: NSWindow.willCloseNotification,
            object: controller.window
        )
    }

    @objc private func auxiliaryWindowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        NotificationCenter.default.removeObserver(
            self, name: NSWindow.willCloseNotification, object: window
        )
        auxiliaryWindows.removeAll { $0.window === window }
    }

    var visibleFindBar: FindBarView? {
        guard searchInspector != nil else { return findBar }
        guard inspectorHost?.selectedSection == .search,
              floatingSurface?.isDismissing == false else { return nil }
        return findBar
    }

    private func selectionForFind() -> NSRange? {
        guard findBar == nil || (window?.isKeyWindow == true && window?.firstResponder is MarkdownTextView)
        else { return nil }
        let range = containerTextView.sourceSelectedRange
        guard range.length > 0, range.upperBound <= markdownDocument.storage.length else { return nil }
        return range
    }

    private func setFindSelectionScope(_ scope: NSRange?) {
        findSelectionScope = scope
        findBar?.selectionScope = scope
    }

    @objc private func projectFindSelectionAcrossEdit(_ note: Notification) {
        guard let scope = findSelectionScope,
              let storage = note.object as? NSTextStorage,
              storage.editedMask.contains(.editedCharacters) else { return }
        let changed = storage.editedRange
        let delta = storage.changeInLength
        let oldEnd = changed.upperBound - delta
        if oldEnd <= scope.location {
            setFindSelectionScope(NSRange(location: scope.location + delta, length: scope.length))
        } else if changed.location >= scope.upperBound {
            return
        } else if changed.location >= scope.location, oldEnd <= scope.upperBound,
                  scope.length + delta > 0 {
            setFindSelectionScope(NSRange(location: scope.location, length: scope.length + delta))
        } else {
            setFindSelectionScope(nil)
        }
    }

    func showFindBar(replace: Bool, queryAfterFocus: FindQuery? = nil) {
        let previousBar = visibleFindBar
        let selection = selectionForFind()
        let scope = selection ?? (previousBar == nil ? nil : findSelectionScope)
        let requestedQuery = queryAfterFocus ?? previousBar?.currentQuery ?? FindQuery()
        if let exiting = exitingFindBar {
            findBarExitGeneration &+= 1
            retire(exiting)
            if let inspector = exitingSearchInspector,
               inspectorHost?.content(for: .search) === inspector {
                inspectorHost?.removeContent(section: .search)
                if inspectorHost?.hasContent != true {
                    closeInspector(restoringFocus: false)
                }
            }
            exitingFindBar = nil
            exitingSearchInspector = nil
        }
        let viewportRepairs = queryAfterFocus?.isEmpty != false
            ? documentPanes.map { $0.textView.makeViewportRepair() }
            : []
        defer { viewportRepairs.forEach { $0() } }
        let retainedSiblingResults = searchResults
        if searchInspector != nil {
            dismissFindBar()
            if searchResults == nil { searchResults = retainedSiblingResults }
        }

        let bar: FindBarView
        if let findBar {
            bar = findBar
        } else {
            let created = FindBarView(styleSheet: activeStyleSheet, presentation: .bar)
            created.delegate = self
            findBar = created
            created.prepareForLiquidEntrance()
            created.translatesAutoresizingMaskIntoConstraints = false
            rootView.addSubview(created, positioned: .above, relativeTo: nil)
            let width = created.widthAnchor.constraint(equalToConstant: FindBarDensity.barWidth)
            width.priority = .defaultHigh
            NSLayoutConstraint.activate([
                width,
                created.widthAnchor.constraint(
                    lessThanOrEqualTo: documentArea.widthAnchor,
                    constant: -2 * PanelMetrics.inset
                ),
                created.centerXAnchor.constraint(equalTo: documentArea.centerXAnchor),
                created.topAnchor.constraint(
                    equalTo: rootView.safeAreaLayoutGuide.topAnchor,
                    constant: 14
                ),
            ])
            bar = created
            created.wantsLayer = true
            window?.contentView?.layoutSubtreeIfNeeded()
            let source = toolbarFindButton.map {
                $0.convert(NSPoint(x: $0.bounds.midX, y: $0.bounds.midY), to: nil)
            }
            created.playLiquidEntrance(fromWindowPoint: source)
        }

        bar.showsReplace = replace
        setFindSelectionScope(scope)
        bar.setQuery(requestedQuery, selectionScope: scope)
        bar.focusSearchField(selectAll: false)
        bar.setQueryText(requestedQuery.text, notify: false)
        let queryRevision = bar.queryRevision
        runFind(requestedQuery.resolvingScope(scope), scrollToMatch: queryAfterFocus?.isEmpty == false)
        // AppKit may seed the field once more as first responder activation
        // settles. Reassert the field text only while this invocation still
        // owns it, so an edit or a second Find command wins.
        DispatchQueue.main.async { [weak self, weak bar] in
            guard let self, let bar, self.visibleFindBar === bar,
                  bar.window != nil, bar.queryRevision == queryRevision else { return }
            bar.window?.layoutIfNeeded()
            guard self.visibleFindBar === bar, bar.queryRevision == queryRevision else { return }
            if bar.currentQuery.text != requestedQuery.text {
                bar.setQueryText(requestedQuery.text, notify: false)
            }
        }
        refreshToolbarSelectionState()
    }

    func showFindInspector(replace: Bool) {
        let selection = selectionForFind()
        let transferredQuery = searchInspector == nil ? visibleFindBar?.currentQuery : nil
        let previousScope = findSelectionScope
        let retainedSiblingResults = searchResults
        if searchInspector == nil, findBar != nil {
            dismissFindBar()
            if searchResults == nil { searchResults = retainedSiblingResults }
        }

        let inspector: SearchInspectorView
        if let searchInspector { inspector = searchInspector }
        else {
            let created = SearchInspectorView(styleSheet: activeStyleSheet)
            created.findBar.delegate = self
            searchInspector = created
            findBar = created.findBar
            inspector = created
        }
        let scope = selection ?? (transferredQuery != nil ? previousScope : inspector.findBar.selectionScope)
        setFindSelectionScope(scope)
        if let transferredQuery {
            inspector.findBar.setQuery(transferredQuery, selectionScope: scope)
        }
        inspector.showsReplace = replace
        showInInspector(inspector, section: .search)
        inspector.findBar.focusSearchField()
    }

    func dismissFindBar() {
        cancelSiblingSearch()
        guard let leaving = findBar else { return }

        findBarExitGeneration &+= 1
        let generation = findBarExitGeneration
        let leavingInspector = searchInspector
        exitingFindBar = leaving
        exitingSearchInspector = leavingInspector

        findBar = nil
        searchInspector = nil
        suspendFindPresentation(leaving)
        leaving.prepareForLiquidExit()

        let finish = { [weak self, weak leaving, weak leavingInspector] in
            guard let self, let leaving else { return }
            self.finishFindBarDismissal(
                leaving,
                inspector: leavingInspector,
                generation: generation
            )
        }
        if activeStyleSheet.reduceMotion || leaving.superview == nil {
            finish()
        } else {
            animateFindBarExit(leaving, completion: finish)
        }
    }

    private func animateFindBarExit(_ bar: FindBarView, completion: @escaping () -> Void) {
        guard let layer = bar.layer else {
            completion()
            return
        }
        let transform = CAKeyframeAnimation(keyPath: "transform")
        let destination = findBarSourceTransform(for: bar)
        transform.values = [
            layer.presentation()?.transform ?? CATransform3DIdentity,
            CATransform3DConcat(
                CATransform3DMakeTranslation(0, 2, 0),
                CATransform3DMakeScale(0.985, 0.98, 1)
            ),
            destination,
        ]
        transform.keyTimes = [0, 0.24, 1]
        transform.timingFunctions = [Motion.timing(.easeOut), Motion.timing(.structural)]
        let opacity = CAKeyframeAnimation(keyPath: "opacity")
        opacity.values = [layer.presentation()?.opacity ?? 1, 0.8, 0]
        opacity.keyTimes = [0, 0.28, 1]
        opacity.timingFunctions = [Motion.timing(.easeOut), Motion.timing(.structural)]
        let group = CAAnimationGroup()
        group.animations = [transform, opacity]
        group.duration = Motion.deliberate
        CATransaction.begin()
        CATransaction.setCompletionBlock(completion)
        layer.opacity = 0
        layer.add(group, forKey: "find-bar-exit")
        CATransaction.commit()
    }

    private func finishFindBarDismissal(
        _ bar: FindBarView,
        inspector: SearchInspectorView?,
        generation: Int
    ) {
        guard generation == findBarExitGeneration, exitingFindBar === bar else { return }
        // Removing the focused search field can make AppKit reveal the live
        // editor selection. Capture at the last exit frame, not when dismissal
        // starts, so any scrolling during the animation remains intentional.
        let panes = documentPanes
        let viewportRepairs = panes.map { $0.textView.makeViewportRepair() }
        let viewportXs = panes.map { $0.scrollView.contentView.bounds.origin.x }
        let restoreHorizontalPosition = {
            for (pane, x) in zip(panes, viewportXs) {
                let clip = pane.scrollView.contentView
                clip.scroll(to: NSPoint(x: x, y: clip.bounds.origin.y))
                pane.scrollView.reflectScrolledClipView(clip)
            }
        }
        defer {
            viewportRepairs.forEach { $0() }
            restoreHorizontalPosition()
        }
        retire(bar)
        if let inspector,
           exitingSearchInspector === inspector,
           inspectorHost?.content(for: .search) === inspector {
            inspectorHost?.removeContent(section: .search)
            if inspectorHost?.hasContent != true { closeInspector(restoringFocus: false) }
        }
        if exitingSearchInspector === inspector { exitingSearchInspector = nil }
        if findBar == nil, searchInspector == nil {
            searchResults = nil
        }
        exitingFindBar = nil
        refreshToolbarSelectionState()
    }

    private func findBarSourceTransform(for bar: FindBarView) -> CATransform3D {
        guard let button = toolbarFindButton,
              button.window === bar.window,
              bar.bounds.width > 1,
              bar.bounds.height > 1
        else {
            return CATransform3DConcat(
                CATransform3DMakeTranslation(0, 9, 0),
                CATransform3DMakeScale(0.93, 0.84, 1)
            )
        }
        let source = button.convert(
            NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil
        )
        let destination = bar.convert(
            NSPoint(x: bar.bounds.midX, y: bar.bounds.midY), to: nil
        )
        let scaleX = max(0.28, min(0.34, button.bounds.width / bar.bounds.width))
        let scaleY = max(0.78, min(0.94, button.bounds.height / bar.bounds.height))
        return CATransform3DConcat(
            CATransform3DMakeTranslation(
                source.x - destination.x,
                source.y - destination.y,
                0
            ),
            CATransform3DMakeScale(scaleX, scaleY, 1)
        )
    }

    private func retire(_ bar: FindBarView) {
        bar.removeFromSuperview()
        bar.alphaValue = 1
        bar.layer?.removeAllAnimations()
        bar.layer?.transform = CATransform3DIdentity
        bar.layer?.setAffineTransform(.identity)
    }

    var currentFindQuery: FindQuery { findSession.query }

    func applyFindQuery(_ query: FindQuery) {
        setFindSelectionScope(query.scope)
        runFind(query)
    }

    private func updateFindSession(_ query: FindQuery, preservingCurrentMatch: Bool = false) {
        findSession.update(
            query: query, in: markdownDocument.text, caret: containerTextView.topVisibleOffset,
            preservingCurrentMatch: preservingCurrentMatch
        )
    }

    private func updateFindSessionAsync(
        _ query: FindQuery,
        preservingCurrentMatch: Bool,
        revealingMatches: Bool,
        scrollToMatch: Bool,
        refreshSiblings: Bool
    ) {
        let searchedText = markdownDocument.text
        findSession.updateAsync(
            query: query, in: searchedText, caret: containerTextView.topVisibleOffset,
            preservingCurrentMatch: preservingCurrentMatch
        ) { [weak self] applied in
            guard let self, applied else { return }
            guard self.markdownDocument.text.utf16.elementsEqual(searchedText.utf16) else {
                self.scheduleFindRefresh()
                return
            }
            if scrollToMatch || self.visibleFindBar != nil {
                self.presentFindResults(revealingMatches: revealingMatches)
            }
            if scrollToMatch, let match = self.findSession.currentMatch {
                self.revealFindMatch(match, animated: false)
            }
        }
        if refreshSiblings {
            refreshSiblingSearch(for: query)
        }
    }

    private func presentFindResults(revealingMatches: Bool) {
        for pane in documentPanes {
            pane.textView.setSearchHits(findSession.matches, revealingMatches: revealingMatches)
            pane.textView.currentSearchHit = findSession.currentMatch
        }
        visibleFindBar?.statusText = findSession.statusText
        visibleFindBar?.isQueryValid = FindEngine.isValid(currentFindQuery)
        refreshDensityBands()
    }

    private func clearFindHighlights() {
        for pane in documentPanes {
            pane.textView.searchHits = []
            pane.textView.currentSearchHit = nil
        }
    }

    private func suspendFindPresentation(_ bar: FindBarView) {
        cancelFindWork()
        if bar.currentQuery != currentFindQuery {
            updateFindSession(bar.currentQuery, preservingCurrentMatch: true)
        }
        clearFindHighlights()
        refreshDensityBands()
    }

    func runFind(_ query: FindQuery, scrollToMatch: Bool = true) {
        cancelFindWork()
        updateFindSession(query, preservingCurrentMatch: !scrollToMatch)
        if scrollToMatch || visibleFindBar != nil {
            presentFindResults(revealingMatches: scrollToMatch)
        }
        refreshSiblingSearch(for: query)
        if scrollToMatch, let match = findSession.currentMatch {
            revealFindMatch(match, animated: false)
        }
    }

    func advanceFind(forward: Bool) {
        let query = visibleFindBar?.currentQuery ?? currentFindQuery.resolvingScope(findSelectionScope)
        guard !query.isEmpty else { return }
        let queryWasPending = findQueryWorkItem != nil
        cancelFindWork()
        updateFindSession(query, preservingCurrentMatch: true)
        if queryWasPending { refreshSiblingSearch(for: query) }
        let match = findSession.advance(forward: forward)
        if let match { recordJump(to: match.location, label: "Search hit") }
        if visibleFindBar != nil { presentFindResults(revealingMatches: true) }
        else {
            for pane in documentPanes { pane.textView.currentSearchHit = match }
        }
        guard let match else { return }
        revealFindMatch(match, animated: true)
    }

    private func revealFindMatch(_ match: NSRange, animated: Bool) {
        prepareForExplicitNavigation()
        let source = containerTextView
        // After an edit TextKit may still estimate the lines above a distant hit.
        // Resolve the height within the renderer's layout budget before choosing the scroll target.
        if let rect = source.rect(forOffset: match.location), !source.visibleRect.intersects(rect) {
            source.resizeToFitContent()
        }
        source.scroll(toOffset: match.location, position: .center, animated: animated)
        synchronizePanes(from: source, viewport: true)
    }

    func readingHistoryEntry(label: String) -> JumpHistory.Entry {
        markdownDocument.ensureParsedCurrent()
        let offset = containerTextView.topVisibleOffset
        return JumpHistory.Entry(
            url: markdownDocument.url, offset: offset, label: label,
            anchor: ScrollAnchoring.anchor(for: offset, in: markdownDocument.currentParse())
        )
    }

    func recordJump(to offset: Int, label: String) {
        jumpHistory.record(
            from: readingHistoryEntry(label: "Reading position"),
            to: JumpHistory.Entry(
                url: markdownDocument.url, offset: offset, label: label,
                anchor: ScrollAnchoring.anchor(for: offset, in: markdownDocument.currentParse())
            )
        )
    }

    func cancelInitialReadingRestore() {
        initialRestoreGeneration &+= 1
        pendingInitialRestoreOffset = nil
        deferredInitialRestoreOffset = nil
        initialRestoreViewportY = nil
        initialRestoreUserScrollGeneration = nil
    }

    func prepareForExplicitNavigation() {
        let needsInitialGeometry = pendingInitialRestoreOffset != nil || deferredInitialRestoreOffset != nil
        cancelInitialReadingRestore()
        guard needsInitialGeometry else { return }
        window?.layoutIfNeeded()
        rootView.layoutSubtreeIfNeeded()
        for pane in documentPanes {
            pane.layoutSubtreeIfNeeded()
            pane.textView.resizeToFitContent()
        }
    }

    func jump(to offset: Int, label: String, animated: Bool = true) {
        recordJump(to: offset, label: label)
        prepareForExplicitNavigation()
        let source = containerTextView
        source.scroll(toOffset: offset, position: .visible, animated: animated)
        synchronizePanes(from: source, viewport: true)
        refreshBreadcrumb()
    }

    private func restoreHistoryEntry(_ entry: JumpHistory.Entry) -> Bool {
        let changesDocument = entry.url.map { url in
            markdownDocument.url.map { !FileIdentity.sameFile($0, url) } ?? true
        } ?? false
        let destination: DocumentWindowController
        if changesDocument, let url = entry.url {
            guard let opened = openInPlace(url, recordingHistory: false) else { return false }
            destination = opened
        } else {
            destination = self
        }
        destination.restoreHistoryAnchor(entry, changesDocument: changesDocument)
        return destination === self
    }

    private func restoreHistoryAnchor(_ entry: JumpHistory.Entry, changesDocument: Bool) {
        markdownDocument.ensureParsedCurrent()
        prepareForExplicitNavigation()
        let offset = entry.anchor.map { ScrollAnchoring.offset(for: $0, in: markdownDocument.currentParse()) }
            ?? entry.offset
        let source = containerTextView
        source.scroll(toOffset: offset, position: .top, animated: false)
        synchronizePanes(from: source, viewport: changesDocument)
    }

    func goBack() {
        jumpHistory.updateCurrent(readingHistoryEntry(label: "Reading position"))
        _ = jumpHistory.goBack(accept: restoreHistoryEntry)
    }

    func goForward() {
        jumpHistory.updateCurrent(readingHistoryEntry(label: "Reading position"))
        _ = jumpHistory.goForward(accept: restoreHistoryEntry)
    }

    func setSplitView(_ enabled: Bool) {
        if (splitContainer != nil) != enabled { toggleSplitView() }
    }

    func toggleSplitView() {
        presentationSwipe.cancelInFlight()
        if let split = splitViewContainer {
            // Preserve the pane the user was actually working in. Removing a
            // focused split pane without handing its caret and camera back to
            // the primary leaves the window with no text first responder, so
            // the next native key command appears to do nothing.
            let active = containerTextView
            let anchor = active.captureViewportAnchor()
            synchronizePanes(from: active, selection: true)
            focusDimmingViews.removeAll { view in
                if view.superview === splitContainer {
                    view.removeFromSuperview()
                    return true
                }
                return false
            }
            primaryContainer.removeFromSuperview()
            split.removeFromSuperview()
            splitViewContainer = nil
            splitContainer = nil
            primaryContainer.translatesAutoresizingMaskIntoConstraints = false
            rootView.addSubview(primaryContainer)
            NSLayoutConstraint.activate([
                primaryContainer.leadingAnchor.constraint(equalTo: documentArea.leadingAnchor),
                primaryContainer.trailingAnchor.constraint(equalTo: documentArea.trailingAnchor),
                primaryContainer.topAnchor.constraint(equalTo: barStack.bottomAnchor),
                primaryContainer.bottomAnchor.constraint(equalTo: statusBarView.topAnchor),
            ])
            rootView.layoutSubtreeIfNeeded()
            primaryContainer.textView.resizeToFitContent()
            primaryContainer.textView.restoreReadingPosition(anchor)
            markdownDocument.state.splitViewEnabled = false
            window?.makeFirstResponder(primaryContainer.textView)
            return
        }

        let source = containerTextView
        let sourceAnchor = source.captureViewportAnchor()
        let second = MarkdownContainerView(
            storage: markdownDocument.storage,
            styleSheet: activeStyleSheet,
            sharingPresentationOf: source
        )
        second.textView.markdownDelegate = self
        wireKeyEventHandler(second.textView)
        configureLocalAssetAccess(for: second.textView, documentURL: markdownDocument.url)
        second.textView.setSourceSelectedRanges(source.sourceSelectedRanges)
        second.textView.changeMarks = source.changeMarks
        splitContainer = second

        let split = ThemedSplitView(
            styleSheet: activeStyleSheet,
            minimumPaneLength: RenderMetrics.minimumProseWidth + RenderMetrics.codeBleed
                + RenderMetrics.gutterWidth + RenderMetrics.revealSlack
        )
        split.translatesAutoresizingMaskIntoConstraints = false

        primaryContainer.removeFromSuperview()
        primaryContainer.translatesAutoresizingMaskIntoConstraints = true
        second.translatesAutoresizingMaskIntoConstraints = true
        split.addArrangedSubview(primaryContainer)
        split.addArrangedSubview(second)
        rootView.addSubview(split)
        NSLayoutConstraint.activate([
            split.leadingAnchor.constraint(equalTo: documentArea.leadingAnchor),
            split.trailingAnchor.constraint(equalTo: documentArea.trailingAnchor),
            split.topAnchor.constraint(equalTo: barStack.bottomAnchor),
            split.bottomAnchor.constraint(equalTo: statusBarView.topAnchor),
        ])
        rootView.layoutSubtreeIfNeeded()
        split.setPosition(max(1, split.bounds.width / 2), ofDividerAt: 0)
        // A detached text view has no viewport geometry, so scrolling it before
        // `addArrangedSubview` silently lands at the document start. Establish
        // the final pane widths first, then restore the source-space reading
        // position the user was at when they opened the split.
        split.layoutSubtreeIfNeeded()
        second.textView.resizeToFitContent()
        second.textView.restoreReadingPosition(sourceAnchor)
        splitViewContainer = split
        markdownDocument.state.splitViewEnabled = true
        if isFocusModeEnabled { installFocusDimmingView(in: second) }
        synchronizePanes(from: source)
    }

    private func installFocusDimmingView(in container: MarkdownContainerView) {
        guard !focusDimmingViews.contains(where: { $0.superview === container }) else { return }
        let overlay = FocusDimmingView()
        overlay.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(overlay, positioned: .above, relativeTo: nil)
        NSLayoutConstraint.activate([
            overlay.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            overlay.topAnchor.constraint(equalTo: container.topAnchor),
            overlay.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        overlay.alphaValue = activeStyleSheet.reduceMotion ? 1 : 0
        focusDimmingViews.append(overlay)
        Motion.run(reduceMotion: activeStyleSheet.reduceMotion, duration: Motion.quick) { _ in
            overlay.alphaValue = 1
        }
    }

    private func removeFocusDimmingViews(animated: Bool) {
        let views = focusDimmingViews
        focusDimmingViews.removeAll()
        let finish = {
            views.forEach { $0.removeFromSuperview() }
        }
        guard animated, !activeStyleSheet.reduceMotion else {
            finish()
            return
        }
        Motion.run(reduceMotion: false, duration: Motion.quick) { _ in
            views.forEach { $0.alphaValue = 0 }
        } completion: {
            finish()
        }
    }

    func updateFocusDimmingViews() {
        guard isFocusModeEnabled, !focusDimmingViews.isEmpty else { return }
        for overlay in focusDimmingViews {
            guard let container = overlay.superview else { continue }
            let textView = container.subviews.compactMap { $0 as? NSScrollView }
                .first?.documentView as? MarkdownTextView
            guard let textView else { continue }
            overlay.highlightRect = focusRect(for: textView, in: container)
        }
        focusDimmingViews.forEach { $0.needsDisplay = true }
    }

    private func focusRect(for textView: MarkdownTextView, in container: NSView) -> NSRect? {
        let storage = markdownDocument.text as NSString
        guard storage.length > 0 else { return nil }
        let offset = min(max(0, textView.sourceSelectedRange.location), storage.length - 1)
        let paragraph = storage.paragraphRange(for: NSRange(location: offset, length: 0))
        guard let start = textView.rect(forOffset: paragraph.location) else { return nil }
        let end = textView.rect(forOffset: max(paragraph.location, paragraph.upperBound - 1)) ?? start
        return textView.convert(start.union(end).insetBy(dx: -8, dy: -4), to: container)
    }

    @discardableResult
    func confirmPendingChangesBeforeClose(
        markDiscardForWindowClose: Bool,
        presentPrompt: @MainActor (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }
    ) -> Bool {
        discardChangesOnClose = false
        autosaveWorkItem?.cancel()
        guard markdownDocument.isDirty, markdownDocument.url != nil else { return true }

        let alert = NSAlert()
        alert.messageText = L10n.tr("Save changes to %@?", markdownDocument.displayName)
        alert.informativeText = L10n.tr("Your changes will be lost if you don't save them.")
        alert.addButton(withTitle: L10n.tr("Save"))
        alert.addButton(withTitle: L10n.tr("Discard"))
        alert.addButton(withTitle: L10n.tr("Cancel"))
        switch presentPrompt(alert) {
        case .alertFirstButtonReturn:
            return saveDocument()
        case .alertSecondButtonReturn:
            discardChangesOnClose = markDiscardForWindowClose
            implicitSaveSuppressed = true
            if !markDiscardForWindowClose {
                markdownDocument.discardUnsavedChanges()
                if pendingConflict != nil { dismissConflictBar() }
            }
            return true
        default:
            return false
        }
    }

    @discardableResult
    func documentWillClose() -> Bool {
        // An unbuilt document has nothing to save and no surface to tear down.
        guard pendingRestore == nil else { return true }
        guard discardChangesOnClose || !markdownDocument.isDirty || saveDocument() else { return false }
        discardChangesOnClose = false
        presentationSwipe.cancelInFlight(finishingSwitch: false)
        stopSpeaking()
        derivedUIRefreshWorkItem?.cancel()
        cancelFindWork()
        cancelSiblingSearch()
        autosaveWorkItem?.cancel()
        removeFocusDimmingViews(animated: false)
        removeFloatingSurface()
        let selection = primaryContainer.textView.sourceSelectedRange
        markdownDocument.state.selectionLocation = selection.location
        markdownDocument.state.selectionLength = selection.length
        markdownDocument.state.splitViewEnabled = splitViewContainer != nil
        markdownDocument.close()
        themeObservation?.cancel()
        NotificationCenter.default.removeObserver(self)
        return true
    }

    var isWindowPinned: Bool { isPinned }

    func togglePin() {
        isPinned.toggle()
        window?.level = isPinned ? .floating : .normal
    }

    func toggleFocusMode() {
        Preferences.shared.update { $0.focusMode.toggle() }
    }

    func applyFocusMode(_ enabled: Bool, animated: Bool) {
        if enabled {
            if !focusModeApplied {
                focusModeApplied = true
            }
            closeTaskPanel()
            window?.toolbar?.isVisible = false
            toolbarGlassBand?.isHidden = true
            densityGutterView.isHidden = true
            breadcrumbView.isHidden = true
            refreshChangeSummaryTopInset()
            documentPanes.forEach { installFocusDimmingView(in: $0) }
            updateFocusDimmingViews()
        } else {
            guard focusModeApplied else {
                window?.toolbar?.isVisible = true
                toolbarGlassBand?.isHidden = false
                densityGutterView.isHidden = false
                breadcrumbView.isHidden = markdownDocument.state.readerProfile?.chromeDensity == .compact
                refreshChangeSummaryTopInset()
                return
            }
            removeFocusDimmingViews(animated: animated)
            window?.toolbar?.isVisible = true
            toolbarGlassBand?.isHidden = false
            densityGutterView.isHidden = false
            breadcrumbView.isHidden = markdownDocument.state.readerProfile?.chromeDensity == .compact
            refreshChangeSummaryTopInset()
            focusModeApplied = false
        }
        refreshVerticalTabs(animated: false)
        refreshToolbarSelectionState()
    }
}

extension DocumentWindowController: NSWindowDelegate {
    func windowDidBecomeKey(_ notification: Notification) {
        guard buildRestoredDocumentIfNeeded() else { return }
        restoreInitialReadingPositionIfReady()
        restoreFloatingPanelWindow()
        refreshToolbarSelectionState()
    }

    func windowDidResignKey(_ notification: Notification) {
    }

    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? {
        markdownDocument.undoManager
    }

    func windowDidResize(_ notification: Notification) {
        guard pendingRestore == nil else { return }
        presentationSwipe.cancelInFlight()
        historySwipe.cancelInFlight()
        updateFocusDimmingViews()
        refreshVerticalTabs(animated: false)
        refitFloatingSurface()
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        guard pendingRestore == nil else { return }
        if !isFocusModeEnabled { window?.toolbar?.isVisible = true }
        resettleDocumentSurface()
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        guard pendingRestore == nil else { return }
        if !isFocusModeEnabled { window?.toolbar?.isVisible = true }
        resettleDocumentSurface()
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        guard pendingRestore == nil else { return }
        resettleDocumentSurface()
    }

    func windowDidChangeBackingProperties(_ notification: Notification) {
        guard pendingRestore == nil else { return }
        resettleDocumentSurface()
    }

    /// TextKit 2 lays out lazily against a viewport it is told about.  A
    /// full-screen transition or a de-miniaturise hands the view a new bounds
    /// without a scroll gesture, so the viewport controller can be left
    /// holding fragments for geometry that no longer exists — which is how a
    /// window comes back from the Dock, or out of full screen, showing a blank
    /// or half-drawn page while the breadcrumb still names the right heading.
    /// A native scroll fixes it, which is precisely the tell that the layout
    /// pass, not the offset, is what went stale.
    private func resettleDocumentSurface() {
        rootView.layoutSubtreeIfNeeded()
        for pane in documentPanes {
            pane.layoutSubtreeIfNeeded()
            pane.textView.resizeToFitContent()
            pane.textView.prepareForDisplay()
            pane.textView.needsDisplay = true
            pane.scrollView.contentView.needsDisplay = true
        }
        updateBreadcrumbAndGutter()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        confirmPendingChangesBeforeClose(markDiscardForWindowClose: true)
    }

    func windowWillClose(_ notification: Notification) {
        defer { onClose?() }
        _ = documentWillClose()
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard window?.occlusionState.contains(.visible) == false else {
            // A restored tab that came on screen without becoming key.
            buildRestoredDocumentIfNeeded()
            return
        }
        guard pendingRestore == nil else { return }
        autosaveIfNeeded()
    }
}

@MainActor
private final class FocusDimmingView: NSView {
    var highlightRect: NSRect?

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(rect: bounds)
        if let highlightRect {
            let cutout = NSBezierPath(roundedRect: highlightRect, xRadius: 6, yRadius: 6)
            path.append(cutout)
            path.windingRule = .evenOdd
        }
        NSColor.black.withAlphaComponent(0.18).setFill()
        path.fill()
    }
}

private final class DocumentRootView: NSView {
    var backgroundColor: NSColor {
        didSet { needsDisplay = true }
    }

    init(backgroundColor: NSColor) {
        self.backgroundColor = backgroundColor
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) {
        backgroundColor = .windowBackgroundColor
        super.init(coder: coder)
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        backgroundColor.setFill()
        dirtyRect.fill()
    }
}
