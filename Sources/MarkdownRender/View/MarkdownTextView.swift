import AppKit
import MarkdownCore

private final class FragmentAccessibilityElement: NSAccessibilityElement {
    weak var textView: MarkdownTextView?
    let sourceOffset: Int
    var onPress: (() -> Bool)?

    init(textView: MarkdownTextView, sourceOffset: Int) {
        self.textView = textView
        self.sourceOffset = sourceOffset
        super.init()
    }

    override func accessibilityFrameInParentSpace() -> NSRect {
        textView?.rect(forOffset: sourceOffset) ?? .zero
    }

    override func accessibilityPerformPress() -> Bool {
        onPress?() ?? false
    }
}

enum ContentResizeRequest: Equatable, Hashable {
    case semantic
    case lineCount
    case scrollRepair
    case viewport
    case immediate
}

enum ContentResizePolicy {
    static let semanticIdleDelay: TimeInterval = 0.080
    static let lineCountIdleDelay: TimeInterval = 0.040

    static func merge(_ current: ContentResizeRequest?, with next: ContentResizeRequest)
        -> ContentResizeRequest {
        guard let current else { return next }
        let rank: [ContentResizeRequest: Int] = [
            .semantic: 0, .scrollRepair: 1, .lineCount: 2, .viewport: 3, .immediate: 4,
        ]
        return rank[next, default: 0] >= rank[current, default: 0] ? next : current
    }

    static func idleDelay(for request: ContentResizeRequest) -> TimeInterval {
        switch request {
        case .semantic: return semanticIdleDelay
        case .lineCount, .scrollRepair: return lineCountIdleDelay
        case .viewport, .immediate: return 0
        }
    }
}

/// One text surface with an editable document view and explicit source view.
///
/// Not a viewer with an edit button and not an editor with a preview pane: a
/// single `NSTextView` on TextKit 2 over a single `NSTextStorage`, with three
/// decoration policies.  Switching modes preserves scroll and selection
/// because nothing is rebuilt — the same layout manager keeps laying out the
/// same bytes with a different set of substitutions.
///
/// Three rules run through the whole file:
///
///  * **Source offsets are the only truth.**  Everything public speaks them.
///    TextKit hands back hybrid offsets (see `DisplayMap`) and every one of
///    them is converted at the boundary, including in the editing path — an
///    unconverted offset used for an insertion is how a WYSIWYG editor
///    corrupts a file, and §3.1 says that must be structurally impossible.
///
///  * **The AppKit layer is owned directly** (§14).  No SwiftUI in the text
///    surface, and no `addRenderingAttribute` for anything dynamic.
///
///  * **Read mode has no insertion caret but every pointer interaction stays
///    live** (§3.2, §5): clicking, selecting, dragging, folding, following
///    links, ticking checkboxes.
public final class MarkdownTextView: NSTextView {


    public weak var markdownDelegate: MarkdownTextViewDelegate?

    /// The metadata card is an edit control only when the host can edit it.
    public var canEditFrontMatter: Bool {
        markdownDelegate?.markdownTextViewCanEditFrontMatter(self) ?? false
    }
    private var textMagnificationAccumulator: CGFloat = 0

    /// Host hook for the command/keybinding layer.  Invoked before the view's
    /// own key handling on every `keyDown`; return `true` to claim the event
    /// (a binding the host resolved and ran).  The host decides the scope from
    /// the view's current editability, so bare read-mode letters only fire when
    /// there is no caret to swallow them (§7.2).
    public var keyEventHandler: ((NSEvent) -> Bool)?

    public private(set) var parsedDocument: ParsedDocument = .empty
    private(set) var firstUnparsedSourceEdit: Int? = 0
    private var pendingPresentationRefresh = false

    /// Instant, and preserves scroll position and selection (§3.2).
    public var mode: RenderMode = .live {
        didSet {
            guard mode != oldValue else { return }
            mouseSelectionPresentation = nil
            let clipY = enclosingScrollView?.contentView.bounds.origin.y
            let anchor = modeSwitchAnchor.flatMap { saved in
                clipY.map { abs($0 - saved.clipY) <= 0.5 } == true ? saved.anchor : nil
            } ?? captureViewportAnchor()
            modeSwitchAnchor = (anchor, clipY ?? 0)
            let selection = sourceSelectedRanges
            if mode == .source {
                sourceFocus = .document
            } else if sourceFocus == .document {
                sourceFocus = .none
            }
            engine.policy = effectivePolicy
            engine.codeCollapseLineCount = configuration.codeCollapseThreshold
            fragmentContext.mode = mode
            fragmentContext.sourceFocusRange = sourceFocus.range
            applyModeChrome()
            rebuildEverything()
            requestContentResize(.viewport, anchor: anchor)
            setSourceSelectedRanges(selection)
            restoreViewport(to: anchor)
            viewportRepairGeneration &+= 1
            let repairGeneration = viewportRepairGeneration
            let repair = { [weak self] in
                guard let self,
                      self.viewportRepairGeneration == repairGeneration else { return }
                self.restoreViewport(to: anchor)
            }
            DispatchQueue.main.async(execute: repair)
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      self.viewportRepairGeneration == repairGeneration else { return }
                self.layoutSubtreeIfNeeded()
                self.prepareVisibleLayout()
                repair()
            }
            markdownDelegate?.markdownTextView(self, didChangeSourceFocus: sourceFocus)
        }
    }

    public var configuration = MarkdownRenderConfiguration() {
        didSet {
            guard configuration != oldValue else { return }
            let anchor = captureViewportAnchor()
            let selection = sourceSelectedRanges
            engine.policy = effectivePolicy
            engine.codeCollapseLineCount = configuration.codeCollapseThreshold
            applyTypographicSubstitution()
            let invisiblesOnly = configuration.showInvisibles != oldValue.showInvisibles
                && configuration.revealPolicy == oldValue.revealPolicy
                && configuration.typographicSubstitution == oldValue.typographicSubstitution
                && configuration.typewriterScrolling == oldValue.typewriterScrolling
                && configuration.reflowHardWrappedParagraphs == oldValue.reflowHardWrappedParagraphs
                && configuration.codeCollapseThreshold == oldValue.codeCollapseThreshold
                && configuration.largeFileThresholdMegabytes == oldValue.largeFileThresholdMegabytes
            if invisiblesOnly {
                applyInvisibles()
                rebuildDisplayMap(fullRefresh: true)
                invalidateAllFragments()
            } else {
                rebuildEverything()
                applyInvisibles()
            }
            requestContentResize(.viewport, anchor: anchor)
            setSourceSelectedRanges(selection)
            restoreViewport(to: anchor)
        }
    }

    /// Transient raw-Markdown visibility.  Never persisted by the render
    /// layer; hosts decide how its toolbar/menu affordance is presented.
    public internal(set) var sourceFocus: SourceFocus = .none

    public var styleSheet: StyleSheet {
        didSet {
            guard preparePresentationRefresh() else { return }
            let anchor = captureViewportAnchor()
            synchronizeStyleSheet()
            let geometryChanged =
                oldValue.lineHeight != styleSheet.lineHeight
                || oldValue.measureWidth != styleSheet.measureWidth
                || oldValue.baselineGrid != styleSheet.baselineGrid
                || oldValue.mathPointSize != styleSheet.mathPointSize
            if geometryChanged {
                rebuildEverything()
            } else {
                restyleAttributesPreservingGeometry()
            }
            requestContentResize(.viewport, anchor: anchor)
        }
    }

    /// §5.2.  A level change is an elision change, nothing more.
    public var zoomLevel: ZoomLevel = .everything {
        didSet {
            guard zoomLevel != oldValue else { return }
            expandedElisionRanges.removeAll(keepingCapacity: true)
            let previousHeight = frame.height
            refreshElision()
            animateStructuralZoomHeight(from: previousHeight)
        }
    }

    public var foldedHeadingSlugs: Set<String> = [] {
        didSet {
            guard foldedHeadingSlugs != oldValue else { return }
            refreshElision()
        }
    }

    /// Setting hits unfolds any heading whose section contains one.
    ///
    /// This is the single deliberate exception to `ElisionPlan`'s "render-time
    /// override, never a state change" rule: a fold is a gesture the user made
    /// and expects to see undone when a match lands inside it (§7.2, §9.4).
    /// Zoom is *not* touched, because zoom is a view of the document rather
    /// than a per-section decision, and `ElisionPlan` forces zoom-elided ranges
    /// visible without disturbing the level.
    public var searchHits: [NSRange] = [] {
        didSet {
            let previous = overlayRanges
            overlayRanges = searchHits
            unfoldHeadingsContaining(searchHits)
            refreshElision()
            reapplyOverlays(invalidating: previous + searchHits, invalidateFragments: false)
        }
    }

    public var currentSearchHit: NSRange? {
        didSet {
            guard currentSearchHit != oldValue else { return }
            reapplyOverlays(invalidating: [oldValue, currentSearchHit].compactMap { $0 })
        }
    }

    /// Source range for the word that Voice speech is reading now.
    public var speechHighlight: NSRange? {
        didSet {
            guard speechHighlight != oldValue else { return }
            reapplyOverlays(invalidating: [oldValue, speechHighlight].compactMap { $0 })
        }
    }

    /// One external change, as the document surface needs to draw it (§8.1).
    ///
    /// `visited` is presentation, not filtering: a change the reader has already
    /// looked at dims but stays on the page, because a review queue that erases
    /// itself as you walk it is not a queue.  `deletedText` is what makes a
    /// deletion drawable at all — the removed bytes are by definition not in the
    /// buffer, so the mark has to carry them.
    public struct ChangeMark {
        public var kind: ChangeKind
        public var range: NSRange
        public var words: [NSRange]
        public var visited: Bool
        public var deletedText: String

        public init(
            kind: ChangeKind,
            range: NSRange,
            words: [NSRange],
            visited: Bool = false,
            deletedText: String = ""
        ) {
            self.kind = kind
            self.range = range
            self.words = words
            self.visited = visited
            self.deletedText = deletedText
        }
    }

    /// Change marks from §8.1.
    public var changeMarks: [ChangeMark] = [] {
        didSet {
            let invalidated = oldValue.map(\.range) + changeMarks.map(\.range)
            reapplyOverlays(invalidating: invalidated)
            gutterRail?.needsDisplay = true
        }
    }

    /// Directory relative image and diagram paths resolve against (§3.4).
    public var documentURL: URL? {
        didSet {
            if documentURL != oldValue { remoteImageLoader = nil }
            fragmentContext.documentURL = documentURL
            inlineImages.documentURL = documentURL
            invalidateAllFragments()
        }
    }

    /// App-side trust hook for local assets outside the document directory.
    /// The renderer only evaluates it; it never presents a prompt while draw
    /// is in progress.
    public var localAssetAuthorizer: ((URL) -> Bool)? {
        didSet {
            fragmentContext.localAssetAuthorizer = localAssetAuthorizer
            inlineImages.localAssetAuthorizer = localAssetAuthorizer
            invalidateAllFragments()
        }
    }

    public var allowsAnimatedImages = true {
        didSet { if allowsAnimatedImages != oldValue { refreshInlineImages() } }
    }
    private var installedPlantUMLRenderer: PlantUMLRendering?
    public var plantUMLRenderer: PlantUMLRendering? {
        get { installedPlantUMLRenderer }
        set {
            installedPlantUMLRenderer = newValue
            fragmentContext.plantUMLRenderer = newValue
            engine.rendersPlantUML = newValue != nil
            rebuildEverything()
        }
    }
    func plantUMLDidRender(in sourceRange: NSRange, source: String, dark: Bool, blockHash: UInt64?, generation: Int) {
        guard preparePresentationRefresh() else { return }
        var ranges = [sourceRange]
        if generation != updateGeneration {
            guard let blockHash, plantUMLRenderer?.cachedImage(source: source, dark: dark) != nil else { return }
            ranges = (plantUMLBlocksByHash[blockHash] ?? []).compactMap { block in
                guard case .codeBlock(_, _, let contentRange) = block.content,
                      parsedDocument.substring(contentRange).utf16.elementsEqual(source.utf16) else { return nil }
                return block.range
            }
        }
        guard !ranges.isEmpty else { return }
        let anchor = captureViewportAnchor()
        ranges.forEach { invalidateFragments(in: $0) }
        requestContentResize(.viewport, anchor: anchor, preservingReadingPosition: true)
    }

    func imageLoadDidFinish(_ payload: FragmentPayload) {
        guard preparePresentationRefresh(),
              fragmentPayload(atSourceOffset: payload.sourceRange.location)?.payload === payload else { return }
        let anchor = captureViewportAnchor()
        contentStorage.performEditingTransaction {
            contentStorage.invalidateElements(in: payload.sourceRange)
            textStorage?.edited(.editedAttributes, range: payload.sourceRange, changeInLength: 0)
        }
        invalidateFragments(in: payload.sourceRange, includingRendering: true)
        requestContentResize(.viewport, anchor: anchor, preservingReadingPosition: true)
    }

    private var installedRemoteImageLoader: RemoteImageLoading?
    public var remoteImageLoader: RemoteImageLoading? {
        get { installedRemoteImageLoader }
        set {
            guard newValue !== installedRemoteImageLoader else { return }
            installedRemoteImageLoader = newValue
            fragmentContext.remoteImageLoader = newValue
            inlineImages.remoteImageLoader = newValue
            engine.loadsRemoteImages = newValue != nil
            refreshInlineImages()
        }
    }
    private let inlineImages = InlineImageContext()
    private var animationOverlays: [Int: AnimatedImagePlaybackView] = [:]
    private var imagePlaybackIntent: Set<Int> = []
    private var inlineRefreshPending = false

    nonisolated func showAnimation(_ image: NSImage, animation: AnimatedImageSource, key: Int, containerRect: CGRect, background: NSColor? = nil, cornerRadius: CGFloat = 0) {
        let generation = MainActor.assumeIsolated { self.updateGeneration }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.updateGeneration == generation, self.mode != .source, self.allowsAnimatedImages else { return }
            let rect = containerRect.offsetBy(dx: self.textContainerOrigin.x, dy: self.textContainerOrigin.y)
            guard rect.intersects(self.visibleRect) else { return }
            self.placeAnimation(image, animation: animation, key: key, rect: rect, background: background ?? self.styleSheet.background, cornerRadius: cornerRadius)
        }
    }

    private func placeAnimation(_ image: NSImage, animation: AnimatedImageSource, key: Int, rect: CGRect, background: NSColor, cornerRadius: CGFloat) {
        if let view = animationOverlays[key], view.animation === animation {
            if view.frame != rect { view.frame = rect }
            view.updateRunning()
            return
        }
        animationOverlays[key]?.removeFromSuperview()
        let view = AnimatedImagePlaybackView(image: image, animation: animation, background: background)
        view.frame = rect
        view.layer?.cornerRadius = cornerRadius
        view.layer?.masksToBounds = true
        addSubview(view)
        animationOverlays[key] = view
        view.playButton.setAccessibilityParent(self)
        if imagePlaybackIntent.contains(key) { view.togglePlayback() }
        publishFragmentAccessibility()
    }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        for case let image as AnimatedImagePlaybackView in subviews.reversed() {
            if let button = image.hitTest(local) { return button }
        }
        return super.hitTest(point)
    }

    private func pruneAnimationOverlays() {
        let offscreen = animationOverlays.filter { !$0.value.frame.intersects(visibleRect) }
        for (key, view) in offscreen {
            if view.wantsPlayback { imagePlaybackIntent.insert(key) }
            else { imagePlaybackIntent.remove(key) }
            view.removeFromSuperview()
            animationOverlays.removeValue(forKey: key)
        }
        if !offscreen.isEmpty { publishFragmentAccessibility() }
    }

    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        pruneAnimationOverlays()
        guard mode != .source, let viewport = markdownLayoutManager.textViewportLayoutController.viewportRange else { return }
        let textKitVisible = NSRange(
            location: contentStorage.offset(from: contentStorage.documentRange.location, to: viewport.location),
            length: contentStorage.offset(from: viewport.location, to: viewport.endLocation))
        let visible = displayMap.sourceRange(forTextKit: textKitVisible)
        for item in inlineImages.animatedItems where visible.contains(offset: item.sourceLocation) {
            guard let animation = item.image.animatedSource,
                  let location = contentStorage.location(contentStorage.documentRange.location, offsetBy: displayMap.textKitOffset(forSource: item.sourceLocation)),
                  let fragment = markdownLayoutManager.textLayoutFragment(for: location) else { continue }
            let attachment = fragment.frameForTextAttachment(at: location)
            guard attachment.width > 0, attachment.height > 0 else { continue }
            showAnimation(item.image, animation: animation, key: item.sourceLocation,
                          containerRect: attachment.offsetBy(dx: fragment.layoutFragmentFrame.minX, dy: fragment.layoutFragmentFrame.minY))
        }
        animationOverlays.values.forEach { $0.updateRunning() }
    }

    private func refreshInlineImages() {
        guard let storage = textStorage, storage.length > 0,
              storage.length == parsedDocument.length,
              storage.string.utf16.elementsEqual(parsedDocument.text.utf16) else { return }
        let anchor = captureViewportAnchor()
        rebuildEverything()
        requestContentResize(.immediate, anchor: anchor, preservingReadingPosition: true)
        restoreViewport(to: anchor)
    }

    private func scheduleInlineImageRefresh() {
        guard !inlineRefreshPending else { return }
        inlineRefreshPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.inlineRefreshPending = false
            self.refreshInlineImages()
        }
    }

    /// Re-evaluate blocked local image fragments after an explicit trust grant.
    /// This is called by user actions, never from a draw callback.
    public func refreshLocalAssets() {
        refreshInlineImages()
        invalidateAllFragments()
        needsDisplay = true
    }

    /// Reveal raw Markdown for a logical selection or block without changing
    /// the presentation of surrounding content.  Scope expands to paragraph
    /// boundaries so TextKit never has one paragraph in two coordinate modes.
    public func focusSource(in requestedRange: NSRange) {
        guard mode != .source, parsedDocument.length > 0 else { return }
        let anchor = captureViewportAnchor()
        let lower = max(0, min(requestedRange.location, parsedDocument.length))
        let upper = max(lower, min(requestedRange.upperBound, parsedDocument.length))
        let first = paragraphIndex.paragraphRange(containing: lower)
        let lastOffset = max(lower, upper - 1)
        let last = paragraphIndex.paragraphRange(containing: lastOffset)
        let expanded = first.union(last)
        guard sourceFocus != .scoped(expanded) else { return }
        sourceFocus = .scoped(expanded)
        fragmentContext.sourceFocusRange = expanded
        refreshSourceAccessibility()
        rebuildEverything()
        requestContentResize(.viewport, anchor: anchor)
        setSourceSelectedRanges([requestedRange])
        NSAccessibility.post(element: self, notification: .announcementRequested,
                             userInfo: [.announcement: "Markdown source editor"])
        markdownDelegate?.markdownTextView(self, didChangeSourceFocus: sourceFocus)
    }

    public func focusEntireSource() {
        guard mode != .source else { return }
        mode = .source
    }

    public func clearSourceFocus() {
        switch sourceFocus {
        case .none:
            return
        case .document:
            mode = .live
        case .scoped:
            let anchor = captureViewportAnchor()
            sourceFocus = .none
            fragmentContext.sourceFocusRange = nil
            refreshSourceAccessibility()
            rebuildEverything()
            requestContentResize(.viewport, anchor: anchor)
            markdownDelegate?.markdownTextView(self, didChangeSourceFocus: sourceFocus)
        }
    }


    let engine: DecorationEngine
    let fragmentContext: FragmentContext
    private let substitution = ParagraphSubstitution()
    private var fragmentProvider: FragmentProvider!
    private let contentStorage: MarkdownContentStorage
    private let markdownLayoutManager: NSTextLayoutManager

    private var baseHiddenRanges: [NSRange] = []
    private var baseDisplayMap: DisplayMap = .identity
    private var baseLayoutMap: DisplayMap = .identity
    var paragraphIndex: ParagraphIndex = .empty
    private var displayMap: DisplayMap = .identity
    private var hardWrapRanges: [NSRange] = []
    private var hardWrapSubstitutions: [DisplaySubstitution] = []
    private var elision: ElisionPlan = .none
    private var expandedElisionRanges: [NSRange] = []

    private var explicitSourceSelection: (source: [NSRange], textKit: [NSValue])?
    private var isApplyingSelection = false
    private var isPerformingSourceEdit = false
    /// Human-scale provenance for the source mutation most recently reported
    /// through `didEdit`. The app reads this synchronously in that callback.
    public internal(set) var lastMutationProvenance = "Edit"
    var shouldFollowCaretAfterLocalEdit = false
    var localEditViewportAnchor: ViewportAnchor?
    var isTrackingMouseSelection = false
    private struct CaretPresentation {
        let caret: Int?
        let selections: [NSRange]
    }
    private struct MouseSelectionPresentation {
        let caretPresentation: CaretPresentation
        let viewportAnchor: ViewportAnchor
        let updateGeneration: Int
        let sourceFocus: SourceFocus
        var clickCount: Int
        var timestamp: TimeInterval
    }
    private var mouseSelectionPresentation: MouseSelectionPresentation?
    var suppressesCaretReveal = false
    private var anchoredParagraph: NSRange?
    private var revealParagraph: NSRange?
    private var elisionWasIdentity = true
    private var overlayRanges: [NSRange] = []
    private var objectChangeMarks: [ChangeMark] = []
    private var fragmentAccessibilityElements: [NSAccessibilityElement] = []
    private var plantUMLBlocksByHash: [UInt64: [MDBlock]] = [:]
    private var pathExistence: [PathToken: Bool] = [:]
    private var pathRefreshGeneration: UInt = 0
    private var codeCollapseOverrides: [Int: Bool] = [:]
    private var invisiblesApplied = false
    private var hoverTracking: NSTrackingArea?
    private var scrollObserver: NSObjectProtocol?
    private var resignKeyObserver: NSObjectProtocol?
    private var pendingResizeRequest: ContentResizeRequest?
    private var resizeWorkItem: DispatchWorkItem?
    var copiedCodeFeedbackWorkItem: DispatchWorkItem?
    private var motionDriver: Motion.SpringDriver?
    var checkboxPulseDisplayLink: CADisplayLink?
    private var resizeGeneration: UInt = 0
    private var viewportRepairGeneration: UInt = 0
    private var documentPresentationGeneration: UInt = 0
    private var pendingResizeAnchor: ViewportAnchor?
    private var modeSwitchAnchor: (anchor: ViewportAnchor, clipY: CGFloat)?
    private var pendingResizeViewportY: CGFloat?
    private var nextDocumentUpdateViewportY: CGFloat?
    private var resizeNeedsRepair = false
    private var appliedSourceFocus: SourceFocus = .none
    private var pendingShrinkRepair = false
    private var pendingShrinkRepairWorkItem: DispatchWorkItem?
    private var applyingPendingShrinkRepair = false
    private var scrollCoalesceWorkItem: DispatchWorkItem?
    private var scrollCoalesceGeneration: UInt = 0

    private var effectivePolicy: DecorationPolicy {
        var policy = mode.policy
        policy.revealsAtCaret = configuration.revealPolicy != .never
        policy.revealsAtAllCursors = configuration.revealPolicy == .allCursors
        return policy
    }

    var pendingResizeRequestForTesting: ContentResizeRequest? { pendingResizeRequest }
    var cachedLayoutElementCountForTesting: Int { contentStorage.cachedElementCountForTesting }
    var lastFragmentInvalidationRangeForTesting: NSRange?
    var hoveredHeadingIndex: Int?
    var foregroundInvalidationHandler: ((NSRect?) -> Void)?
    var hoveredLinkRange: NSRange? {
        didSet {
            if oldValue != hoveredLinkRange { foregroundInvalidationHandler?(nil) }
        }
    }
    var dropInsertionOffset: Int?
    var claimsActiveDrag = false
    var composingParagraph: NSRange?
    var updateGeneration = 0

    weak var gutterRail: GutterRailView?


    public convenience init(frame: NSRect, storage: NSTextStorage) {
        self.init(frame: frame, storage: storage, styleSheet: MarkdownTextView.fallbackStyleSheet())
    }

    public init(
        frame: NSRect, storage: NSTextStorage, styleSheet: StyleSheet,
        sharingPresentationOf source: MarkdownTextView? = nil
    ) {
        if let source {
            self.mode = source.mode
            self.configuration = source.configuration
            self.zoomLevel = source.zoomLevel
            self.foldedHeadingSlugs = source.foldedHeadingSlugs
            self.sourceFocus = source.sourceFocus
        }
        self.styleSheet = styleSheet
        self.engine = DecorationEngine(styleSheet: styleSheet)
        self.fragmentContext = FragmentContext(styleSheet: styleSheet)

        contentStorage = MarkdownContentStorage()
        markdownLayoutManager = NSTextLayoutManager()
        let container = NSTextContainer(size: CGSize(width: styleSheet.measureWidth,
                                                     height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = false
        container.lineFragmentPadding = 0
        markdownLayoutManager.textContainer = container
        contentStorage.addTextLayoutManager(markdownLayoutManager)
        contentStorage.textStorage = storage
        contentStorage.delegate = substitution

        super.init(frame: frame, textContainer: container)
        observeSourceEdits(in: storage)

        fragmentProvider = FragmentProvider(context: fragmentContext)
        markdownLayoutManager.delegate = fragmentProvider
        fragmentContext.textView = self

        isVerticallyResizable = true
        isHorizontallyResizable = false
        autoresizingMask = [.width]
        allowsUndo = true
        isRichText = true
        importsGraphics = false
        usesFontPanel = false
        usesFindBar = false
        drawsBackground = true
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        smartInsertDeleteEnabled = false
        isIncrementalSearchingEnabled = false
        textContainerInset = NSSize(width: RenderMetrics.revealSlack, height: RenderMetrics.verticalInset)
        setAccessibilityElement(true)
        setAccessibilityRole(.textArea)
        setAccessibilityCustomActions([
            NSAccessibilityCustomAction(name: "Open link at caret") { [weak self] in
                self?.activateLinkAtCaret() ?? false
            },
            NSAccessibilityCustomAction(name: "Copy code block") { [weak self] in
                self?.copyCodeBlockForAccessibility() ?? false
            },
        ])

        engine.policy = effectivePolicy
        engine.codeCollapseLineCount = configuration.codeCollapseThreshold
        applyTypographicSubstitution()
        fragmentContext.mode = mode
        applyMeasure()
        applyModeChrome()
        if let source { adoptSharedPresentation(from: source) }
        else { rebuildParagraphIndex() }
    }

    /// Downright never archives its text surface; it is always constructed
    /// programmatically from the storage the document owns.
    public required init?(coder: NSCoder) { nil }

    deinit {
        if let scrollObserver { NotificationCenter.default.removeObserver(scrollObserver) }
        if let resignKeyObserver { NotificationCenter.default.removeObserver(resignKeyObserver) }
        resizeWorkItem?.cancel()
        pendingShrinkRepairWorkItem?.cancel()
        scrollCoalesceWorkItem?.cancel()
        copiedCodeFeedbackWorkItem?.cancel()
        motionDriver?.park()
    }

    /// Used only by the convenience initialiser, so a text view can always be
    /// constructed — in tests, and in the Quick Look extension before the
    /// theme store has resolved anything (§10).
    public static func fallbackStyleSheet() -> StyleSheet {
        StyleSheet(theme: .fallback, appearance: NSAppearance.currentDrawing())
    }


    func attachSharedStorage(_ storage: NSTextStorage, presentationOf source: MarkdownTextView) {
        precondition(storage === source.textStorage)
        let wasApplyingSelection = isApplyingSelection
        isApplyingSelection = true
        defer { isApplyingSelection = wasApplyingSelection }
        contentStorage.performEditingTransaction {
            if let previous = textStorage {
                NotificationCenter.default.removeObserver(self, name: NSTextStorage.willProcessEditingNotification, object: previous)
            }
            contentStorage.textStorage = storage
            observeSourceEdits(in: storage)
            adoptSharedPresentation(from: source)
        }
    }

    private func observeSourceEdits(in storage: NSTextStorage) {
        NotificationCenter.default.addObserver(
            self, selector: #selector(sourceWillProcessEditing(_:)),
            name: NSTextStorage.willProcessEditingNotification, object: storage
        )
    }

    @objc private func sourceWillProcessEditing(_ note: Notification) {
        guard let storage = note.object as? NSTextStorage, storage.editedMask.contains(.editedCharacters) else { return }
        let start = storage.editedRange.location
        firstUnparsedSourceEdit = min(firstUnparsedSourceEdit ?? start, start)
        modeSwitchAnchor = nil
    }

    public func adoptSharedPresentation(from source: MarkdownTextView) {
        guard textStorage === source.textStorage else { return }
        documentURL = source.documentURL
        localAssetAuthorizer = source.localAssetAuthorizer
        parsedDocument = source.parsedDocument
        firstUnparsedSourceEdit = source.firstUnparsedSourceEdit
        installedRemoteImageLoader = source.remoteImageLoader
        installedPlantUMLRenderer = source.plantUMLRenderer
        fragmentContext.plantUMLRenderer = installedPlantUMLRenderer
        engine.rendersPlantUML = installedPlantUMLRenderer != nil
        fragmentContext.remoteImageLoader = installedRemoteImageLoader
        engine.loadsRemoteImages = installedRemoteImageLoader != nil
        inlineImages.remoteImageLoader = installedRemoteImageLoader
        inlineImages.documentURL = source.documentURL
        inlineImages.localAssetAuthorizer = source.localAssetAuthorizer
        inlineImages.maximumSize = source.inlineImages.maximumSize
        inlineImages.displayScale = source.inlineImages.displayScale
        inlineImages.allowsPlayback = allowsAnimatedImages
        inlineImages.animatedItems.removeAll(keepingCapacity: true)
        animationOverlays.values.forEach { $0.removeFromSuperview() }
        animationOverlays.removeAll()
        imagePlaybackIntent.removeAll()
        inlineImages.imageDidArrive = { [weak self] in self?.scheduleInlineImageRefresh() }
        inlineImages.items = source.inlineImages.items
        _ = InlineImageDisplay.substitutions(for: inlineImages.items, context: inlineImages, styleSheet: styleSheet)
        paragraphIndex = source.paragraphIndex
        baseHiddenRanges = source.baseHiddenRanges
        hardWrapRanges = source.hardWrapRanges
        hardWrapSubstitutions = source.hardWrapSubstitutions
        baseDisplayMap = source.baseDisplayMap
        baseLayoutMap = source.baseLayoutMap
        displayMap = source.displayMap
        revealParagraph = source.revealParagraph
        appliedSourceFocus = source.appliedSourceFocus
        elision = source.elision
        elisionWasIdentity = source.elisionWasIdentity
        expandedElisionRanges = source.expandedElisionRanges
        codeCollapseOverrides = source.codeCollapseOverrides
        updateGeneration = max(1, source.updateGeneration)
        fragmentContext.paragraphIndex = paragraphIndex
        fragmentContext.sourceFocusRange = sourceFocus.range
        fragmentContext.caret = source.fragmentContext.caret
        fragmentContext.mathSourcePayload = source.fragmentContext.mathSourcePayload
        fragmentContext.elision = source.fragmentContext.elision
        fragmentContext.cueElision = source.fragmentContext.cueElision
        fragmentContext.collapseOverrides = codeCollapseOverrides
        fragmentContext.frontMatterFields = source.fragmentContext.frontMatterFields
        fragmentContext.documentHasH1 = source.fragmentContext.documentHasH1
        refreshFragmentAccessibility()
        substitution.displayMap = baseDisplayMap
        contentStorage.configure(
            paragraphIndex: paragraphIndex,
            reflowRanges: hardWrapRanges,
            displayMap: displayMap,
            invalidating: nil
        )
        needsLayout = true
        needsDisplay = true
        gutterRail?.reload()
    }

    private func sourceScopes(for dirty: DirtySet) -> [NSRange] {
        guard !dirty.isWholesale, let storage = textStorage else { return [] }
        let whole = NSRange(location: 0, length: storage.length)
        return RangeSet.normalized(dirty.ranges.compactMap { range in
            NSIntersectionRange(range, whole).length > 0 ? NSIntersectionRange(range, whole) : nil
        })
    }

    private func discardPreviousDocumentCameraRepairs() {
        mouseSelectionPresentation = nil
        documentPresentationGeneration &+= 1
        interruptAnimatedScroll()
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

    /// Capture before any peer decorates shared storage: its attribute changes
    /// can invalidate this pane's geometry before `update` gets its turn.
    public func prepareForSharedDocumentUpdate() {
        guard localEditViewportAnchor == nil, nextDocumentUpdateViewportY == nil else { return }
        localEditViewportAnchor = captureViewportAnchor()
    }

    /// Re-decorates only what the AST diff says changed (§3.5).
    ///
    /// A document open deliberately clears the native selection before this
    /// update. AppKit can expand the old caret to the replacement range while
    /// shared storage is being swapped; preserving that range would paint a
    /// false Select All state into the new document.
    public func update(
        document: ParsedDocument,
        dirty: DirtySet,
        preservingSelection: Bool = true
    ) {
        if !preservingSelection { discardPreviousDocumentCameraRepairs() }
        let isInitialUpdate = updateGeneration == 0
        let preservesEditCaret = preservingSelection && !isInitialUpdate && explicitSourceSelection != nil
        let selection = !preservingSelection || isInitialUpdate
            ? [NSRange(location: 0, length: 0)]
            : sourceSelectedRanges
        let explicitViewportAnchor = localEditViewportAnchor
        let anchor = explicitViewportAnchor ?? (preservingSelection
            ? captureViewportAnchor() : ViewportAnchor(offset: 0, gap: 0))
        localEditViewportAnchor = nil
        let lockedViewportY = nextDocumentUpdateViewportY
        nextDocumentUpdateViewportY = nil
        let followsLocalEdit = shouldFollowCaretAfterLocalEdit
        let followsCaret = followsLocalEdit && configuration.typewriterScrolling
        shouldFollowCaretAfterLocalEdit = false
        let currentMode = mode
        let oldParagraphCount = paragraphIndex.starts.count
        let isWholesaleUpdate = isInitialUpdate || dirty.isWholesale
        let refreshesPresentation = pendingPresentationRefresh
        pendingPresentationRefresh = false
        let isFullRefresh = isWholesaleUpdate || refreshesPresentation
        let decorationDirty: DirtySet = isFullRefresh ? .wholesale : dirty
        let dirtyScopes = isFullRefresh ? [] : sourceScopes(for: dirty)
        parsedDocument = document
        firstUnparsedSourceEdit = nil
        if refreshesPresentation { synchronizeStyleSheet() }
        hoveredLinkRange = nil
        updateGeneration &+= 1
        if isWholesaleUpdate {
            pathExistence.removeAll(keepingCapacity: true)
            codeCollapseOverrides.removeAll(keepingCapacity: true)
            fragmentContext.collapseOverrides = codeCollapseOverrides
        }
        fragmentContext.frontMatterFields = (document.frontMatter?.fields ?? []).map { ($0.key, $0.value) }
        fragmentContext.documentHasH1 = document.headings.contains { $0.level == 1 }
        fragmentContext.invalidateDerivedLayout()
        guard let storage = textStorage else { return }
        contentStorage.performEditingTransaction {
            rebuildParagraphIndex()

            engine.decorate(storage, document: document, dirty: decorationDirty)
            applySourcePresentation(scopes: isFullRefresh ? nil : dirtyScopes)
            if configuration.showInvisibles || invisiblesApplied {
                applyInvisibles(scopes: isFullRefresh ? nil : dirtyScopes)
            }
            autoreleasepool { rebuildBaseDisplayMap(document: document) }
            autoreleasepool { refreshElision(rebuildingMap: false) }
            let decoratedScopes = isFullRefresh
                ? []
                : engine.decoratedBounds(for: dirty, in: document, length: storage.length)
            autoreleasepool {
                rebuildDisplayMap(
                    fullRefresh: isFullRefresh,
                    additionalScopes: decoratedScopes,
                    shiftedLayoutStart: dirty.shiftedLayoutStart
                )
            }
            applyOverlays(scopes: isFullRefresh ? nil : decoratedScopes)
            applyPathExistence(scopes: isFullRefresh ? nil : decoratedScopes)
            if isFullRefresh {
                invalidateAllFragments()
            }
        }
        gutterRail?.reload()
        refreshFragmentAccessibility()
        let resizeRequest: ContentResizeRequest
        if isFullRefresh {
            resizeRequest = .immediate
        } else if paragraphIndex.starts.count != oldParagraphCount {
            resizeRequest = .lineCount
        } else {
            resizeRequest = .semantic
        }
        let resizeAnchor = explicitViewportAnchor ?? (lockedViewportY == nil ? anchor : nil)
        let resizeViewportY = explicitViewportAnchor == nil ? lockedViewportY : nil
        requestContentResize(
            resizeRequest,
            anchor: resizeRequest == .immediate || followsCaret ? nil : resizeAnchor,
            viewportY: resizeViewportY,
            preservingReadingPosition: preservingSelection
        )

        if mode != currentMode { mode = currentMode }
        let boundedSelection = selection.map { range -> NSRange in
            let location = min(max(0, range.location), document.length)
            let end = min(max(location, range.upperBound), document.length)
            return NSRange(location: location, length: end - location)
        }
        setSourceSelectedRanges(boundedSelection, preservingEditCaret: preservesEditCaret)
        if !preservingSelection {
            restoreViewport(y: 0)
        } else if let explicitViewportAnchor {
            restoreViewport(to: explicitViewportAnchor)
        } else if let lockedViewportY {
            restoreViewport(y: lockedViewportY)
        } else if !followsCaret {
            restoreViewport(to: anchor)
        }
        viewportRepairGeneration &+= 1
        let viewportGeneration = viewportRepairGeneration
        if (explicitViewportAnchor != nil || followsLocalEdit), !followsCaret {
            let repair = { [weak self] in
                guard let self,
                      self.viewportRepairGeneration == viewportGeneration else { return }
                self.restoreViewport(to: anchor)
            }
            DispatchQueue.main.async(execute: repair)
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      self.viewportRepairGeneration == viewportGeneration else { return }
                self.layoutSubtreeIfNeeded()
                self.prepareVisibleLayout()
                repair()
            }
        }
    }

    private func refreshFragmentAccessibility() {
        plantUMLBlocksByHash.removeAll(keepingCapacity: true)
        guard mode != .source else {
            fragmentAccessibilityElements = []
            setAccessibilityChildren(nil)
            return
        }
        var elements: [NSAccessibilityElement] = []
        parsedDocument.root.walk { block in
            if case .codeBlock(let language, _, _) = block.content,
               PlantUMLFence.accepts(language), plantUMLRenderer != nil {
                plantUMLBlocksByHash[block.subtreeHash, default: []].append(block)
            }
            let descriptor: (label: String, role: NSAccessibility.Role, help: String)? = switch block.content {
            case .table: ("Markdown table", .group, "Rendered markdown table")
            case .mathBlock: ("Display math", .group, "Rendered display math")
            case .mermaid: ("Mermaid diagram", .group, "Rendered mermaid diagram")
            case .codeBlock(let language, _, _) where PlantUMLFence.accepts(language) && plantUMLRenderer != nil:
                ("PlantUML diagram", .group, "Locally rendered PlantUML diagram")
            case .frontMatter where canEditFrontMatter: (
                "Edit document metadata",
                .button,
                "Edit title, author, tags, status, and other front matter"
            )
            case .frontMatter: ("Document metadata", .group, "Rendered front matter")
            default: nil
            }
            guard let descriptor else { return }
            let element = FragmentAccessibilityElement(
                textView: self,
                sourceOffset: block.range.location
            )
            element.setAccessibilityRole(descriptor.role)
            element.setAccessibilityLabel(descriptor.label)
            element.setAccessibilityParent(self)
            element.setAccessibilityHelp(descriptor.help)
            element.setAccessibilityEnabled(true)
            if case .frontMatter = block.content, canEditFrontMatter {
                let range = block.range
                element.onPress = { [weak self] in
                    guard let self else { return false }
                    markdownDelegate?.markdownTextView(self, didActivateFrontMatterAt: range)
                    return true
                }
            }
            elements.append(element)
        }
        fragmentAccessibilityElements = elements
        publishFragmentAccessibility()
    }

    private func publishFragmentAccessibility() {
        let buttons = animationOverlays.keys.sorted().compactMap { animationOverlays[$0]?.playButton }
        let children: [Any] = fragmentAccessibilityElements.map { $0 as Any } + buttons.map { $0 as Any }
        setAccessibilityChildren(children)
    }

    /// Keep the current pixel camera through the next parse/decorate commit.
    /// Used by rendered controls whose mutation must answer in place.
    public func preserveViewportOnNextDocumentUpdate() {
        nextDocumentUpdateViewportY = enclosingScrollView?.contentView.bounds.origin.y
    }

    /// Capture the source camera before a command mutates shared storage.
    /// Unlike a raw clip y-coordinate, the projected anchor survives changed
    /// wrapping and deferred TextKit layout.
    public func prepareForExternalDocumentEdits(_ edits: [TextEdit]) {
        guard let storage = textStorage, !edits.isEmpty else { return }
        var anchor = captureViewportAnchor()
        for edit in edits.sorted(by: { $0.range.location > $1.range.location }) {
            guard edit.range.location >= 0,
                  edit.range.upperBound <= storage.length else { continue }
            anchor = projectViewportAnchor(
                anchor,
                across: edit.range,
                insertedLength: (edit.replacement as NSString).length
            )
        }
        localEditViewportAnchor = anchor
    }

    /// Undo changes both bytes and selection. Capture before `NSUndoManager`
    /// starts, then repair once more on the next run-loop turn after AppKit has
    /// finished making the restored caret visible.
    public func preserveViewportAcrossUndoRedo() {
        guard let viewportY = enclosingScrollView?.contentView.bounds.origin.y else { return }
        nextDocumentUpdateViewportY = viewportY
        contentStorage.suspendCustomLayout()
    }

    /// Returns a one-shot repair for transient chrome changes. TextKit may
    /// resolve estimated geometry when first responder or window layout
    /// changes; a source anchor plus its screen-space gap survives that work,
    /// while preserving only the clip view's raw y-coordinate does not.
    public func makeViewportRepair() -> () -> Void {
        let generation = documentPresentationGeneration
        let visible = enclosingScrollView?.documentVisibleRect ?? visibleRect
        let viewportY = enclosingScrollView?.contentView.bounds.origin.y ?? 0
        let selectionOffset = sourceSelectedRange.location
        let anchor: ViewportAnchor
        if let selectionRect = rect(forOffset: selectionOffset),
           selectionRect.intersects(visible) {
            anchor = captureViewportAnchor(at: selectionOffset)
        } else {
            anchor = captureViewportAnchor()
        }
        return { [weak self] in
            guard let self, self.documentPresentationGeneration == generation else { return }
            self.restoreViewport(to: anchor)
            self.restoreViewport(y: viewportY)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.documentPresentationGeneration == generation else { return }
                self.restoreViewport(to: anchor)
                self.restoreViewport(y: viewportY)
            }
        }
    }

    /// Source-targeted variant for rendered controls. A picker click does not
    /// move the insertion caret, so selection-based repair can anchor an
    /// unrelated off-screen line. Bind the repair to the control's heading.
    public func makeViewportRepair(at sourceOffset: Int) -> () -> Void {
        let generation = documentPresentationGeneration
        let anchor = captureViewportAnchor(at: sourceOffset)
        return { [weak self] in
            guard let self, self.documentPresentationGeneration == generation else { return }
            self.resizeToFitContent()
            self.restoreViewport(to: anchor)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.documentPresentationGeneration == generation else { return }
                self.resizeToFitContent()
                self.restoreViewport(to: anchor)
            }
        }
    }

    private func restoreViewport(y: CGFloat) {
        guard let scrollView = enclosingScrollView else { return }
        let clip = scrollView.contentView
        let contentHeight = max(frame.maxY, clip.bounds.maxY)
        let maxY = max(0, contentHeight - clip.bounds.height)
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: min(max(0, y), maxY)))
        scrollView.reflectScrolledClipView(clip)
    }

    struct ViewportAnchor: Equatable {
        var offset: Int
        var gap: CGFloat
    }

    func captureViewportAnchor() -> ViewportAnchor {
        captureViewportAnchor(at: topVisibleOffset)
    }

    func laidOutViewportAnchor() -> ViewportAnchor? {
        let visible = enclosingScrollView?.documentVisibleRect ?? visibleRect
        let origin = textContainerOrigin
        let sampleY = max(0, visible.minY - origin.y) + 1
        guard let fragment = markdownLayoutManager.textLayoutFragment(for: NSPoint(x: 1, y: sampleY)),
              fragment.state == .layoutAvailable,
              let line = fragment.textLineFragments.first(where: {
                  fragment.layoutFragmentFrame.minY + $0.typographicBounds.maxY > sampleY
              }) else { return nil }
        let start = markdownLayoutManager.offset(
            from: markdownLayoutManager.documentRange.location,
            to: fragment.rangeInElement.location)
        let offset = displayMap.sourceOffset(forTextKit: start + line.characterRange.location)
        let textKitOffset = displayMap.textKitOffset(forSource: offset)
        guard let location = contentStorage.location(
            contentStorage.documentRange.location, offsetBy: textKitOffset),
              let rect = laidOutRect(in: NSTextRange(location: location)) else { return nil }
        return ViewportAnchor(
            offset: offset,
            gap: visible.minY - rect.minY)
    }

    func captureViewportAnchor(at offset: Int) -> ViewportAnchor {
        let visible = enclosingScrollView?.documentVisibleRect ?? visibleRect
        return ViewportAnchor(
            offset: offset,
            gap: rect(forOffset: offset).map { visible.minY - $0.minY } ?? 0
        )
    }

    func restoreViewport(to anchor: ViewportAnchor) {
        guard let scrollView = enclosingScrollView else { return }
        let offset = min(max(0, anchor.offset), parsedDocument.length)
        guard let rect = rect(forOffset: offset) else { return }
        let clip = scrollView.contentView
        defer {
            if modeSwitchAnchor?.anchor == anchor { modeSwitchAnchor?.clipY = clip.bounds.origin.y }
        }
        let contentHeight = max(frame.maxY, clip.bounds.maxY)
        let maxY = max(0, contentHeight - clip.bounds.height)
        let target = clip.convert(NSPoint(x: 0, y: rect.minY + anchor.gap), from: self)
        let y = min(max(0, target.y), maxY)
        guard abs(y - clip.bounds.origin.y) > 0.5 else { return }
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: y))
        scrollView.reflectScrolledClipView(clip)
    }

    func projectViewportAnchor(
        _ anchor: ViewportAnchor, across edit: NSRange, insertedLength: Int
    ) -> ViewportAnchor {
        var projected = anchor
        if anchor.offset >= edit.upperBound {
            projected.offset += insertedLength - edit.length
        } else if anchor.offset > edit.location {
            projected.offset = edit.location + insertedLength
        }
        projected.offset = max(0, projected.offset)
        return projected
    }

    /// Size the document view to the height layout actually used.
    ///
    /// TextKit 2 reports an **estimated** container height until layout has run,
    /// and `NSTextView` sizes its frame from that estimate.  For a document
    /// carrying fragments the estimate runs roughly three times high, which
    /// leaves most of the scroll range pointing at space no text will ever
    /// occupy: scroll into it — or restore a reading position that lands in it
    /// (§8.2) — and the window goes blank while the breadcrumb still names a
    /// perfectly sensible heading, because the *offset* is fine and only the
    /// geometry is wrong.  That failure is indistinguishable from "the renderer
    /// is broken", so it is worth resolving layout to be sure of the number.
    ///
    /// Full-document layout is affordable here because §15 Q4 already routes
    /// files past 5MB to windowed rendering; below that the cost is tens of
    /// milliseconds once per structural change, not per keystroke.
    public func resizeToFitContent() {
        resizeToFitContent(layoutScope: .document)
    }

    /// Resolves the restored viewport before the first frame is shown. TextKit
    /// can have a correct document height while still holding the glyphs at a
    /// deep restored offset lazily; the first keyboard scroll would otherwise
    /// be the thing that makes them appear.
    public func prepareForDisplay() {
        prepareVisibleLayout()
        let visible = enclosingScrollView?.documentVisibleRect ?? visibleRect
        autoreleasepool { display(visible) }
    }

    private func prepareVisibleLayout() {
        let width = frameWidthContainingText
        if width > frame.width + 0.5 {
            setFrameSize(NSSize(width: width, height: frame.height))
        }
        autoreleasepool { synchronizeVisibleLayout() }
    }

    func synchronizeVisibleLayout() {
        guard let layoutManager = textLayoutManager else { return }
        let visible = enclosingScrollView?.documentVisibleRect ?? visibleRect
        let origin = textContainerOrigin
        let viewport = NSRect(
            x: max(0, visible.minX - origin.x),
            y: max(0, visible.minY - origin.y),
            width: max(1, visible.width),
            height: max(1, visible.height)
        )
        layoutManager.ensureLayout(for: viewport)
        layoutManager.textViewportLayoutController.layoutViewport()
        setNeedsDisplay(visible)
        gutterRail?.needsDisplay = true
    }

    private var frameWidthContainingText: CGFloat {
        max(frame.width, (textContainer?.size.width ?? 0) + 2 * textContainerInset.width)
    }

    private enum ContentLayoutScope {
        case viewport
        case document
    }

    private static let eagerLayoutParagraphLimit = 4_000

    private var exceedsEagerLayoutBudget: Bool {
        if let storage = textStorage {
            if storage.length != paragraphIndex.length { return true }
            if storage.length > configuration.largeFileThresholdMegabytes * 1024 * 1024 { return true }
        }
        return paragraphIndex.starts.count > Self.eagerLayoutParagraphLimit
    }

    private func resizeToFitContent(
        layoutScope: ContentLayoutScope,
        preservingReadingPosition: Bool = true
    ) {
        guard let layoutManager = textLayoutManager else { return }
        if case .viewport = layoutScope {
            repairContentHeightFromViewport(using: layoutManager)
            return
        }
        if exceedsEagerLayoutBudget {
            let viewportHeight = enclosingScrollView?.contentView.bounds.height ?? 0
            let estimated = max(
                viewportHeight,
                CGFloat(max(1, paragraphIndex.starts.count)) * styleSheet.lineHeight
                    + textContainerInset.height * 2 + viewportHeight * 0.40
            )
            guard abs(frame.height - estimated) > 0.5 else { return }
            if preservingReadingPosition, estimated < frame.height, viewportIsPinnedToBottom, !applyingPendingShrinkRepair {
                deferShrinkRepair()
                return
            }
            setFrameSize(NSSize(width: frameWidthContainingText, height: estimated),
                         preservingReadingPosition: preservingReadingPosition && estimated < frame.height)
            return
        }
        layoutManager.ensureLayout(for: layoutManager.documentRange)

        let used = layoutManager.usageBoundsForTextContainer
        let viewportHeight = enclosingScrollView?.contentView.bounds.height ?? 0
        let height = max(used.maxY + textContainerInset.height + viewportHeight * 0.40, viewportHeight)
        guard abs(frame.height - height) > 0.5 else { return }
        if preservingReadingPosition, height < frame.height, viewportIsPinnedToBottom, !applyingPendingShrinkRepair {
            deferShrinkRepair()
            return
        }
        setFrameSize(NSSize(width: frameWidthContainingText, height: height), preservingReadingPosition: preservingReadingPosition && height < frame.height)
    }

    private func deferShrinkRepair() {
        pendingShrinkRepair = true
        guard pendingShrinkRepairWorkItem == nil else { return }
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingShrinkRepairWorkItem = nil
            guard self.pendingShrinkRepair else { return }
            self.pendingShrinkRepair = false
            self.applyingPendingShrinkRepair = true
            self.resizeToFitContent(layoutScope: .document)
            self.applyingPendingShrinkRepair = false
        }
        pendingShrinkRepairWorkItem = workItem
        DispatchQueue.main.async(execute: workItem)
    }

    private func setFrameSize(_ size: NSSize, preservingReadingPosition: Bool) {
        guard preservingReadingPosition else {
            setFrameSize(size)
            return
        }
        let anchor = captureViewportAnchor()
        setFrameSize(size)
        restoreViewport(to: anchor)
    }

    private func animateStructuralZoomHeight(from previousHeight: CGFloat) {
        resizeToFitContent(layoutScope: .document)
        let targetHeight = frame.height
        guard abs(targetHeight - previousHeight) > 0.5 else { return }
        guard !styleSheet.reduceMotion else { return }
        wantsLayer = true
        guard let animationLayer = self.layer else { return }
        animationLayer.removeAnimation(forKey: "downrightStructuralZoom")
        let settle = CABasicAnimation(keyPath: "bounds.size.height")
        settle.fromValue = previousHeight
        settle.toValue = targetHeight
        settle.duration = Motion.deliberate
        settle.timingFunction = Motion.timing(.structural)
        animationLayer.add(settle, forKey: "downrightStructuralZoom")
    }

    private var viewportIsPinnedToBottom: Bool {
        guard let scrollView = enclosingScrollView else { return false }
        let slack = max(24, scrollView.contentView.bounds.height * 0.15)
        return scrollView.documentVisibleRect.maxY >= frame.height - slack
    }

    private func repairContentHeightFromViewport(using layoutManager: NSTextLayoutManager) {
        let visible = enclosingScrollView?.documentVisibleRect ?? visibleRect
        let viewportHeight = max(visible.height, enclosingScrollView?.contentView.bounds.height ?? 0)
        guard viewportHeight > 0 else { return }

        let origin = textContainerOrigin
        let viewportBounds = NSRect(
            x: max(0, visible.minX - origin.x),
            y: max(0, visible.minY - origin.y),
            width: max(1, visible.width),
            height: viewportHeight
        )
        layoutManager.ensureLayout(for: viewportBounds)

        let estimated = CGFloat(max(1, paragraphIndex.starts.count)) * styleSheet.lineHeight
            + textContainerInset.height * 2 + viewportHeight * 0.40
        let used = layoutManager.usageBoundsForTextContainer.maxY
            + textContainerInset.height + viewportHeight * 0.40
        let height = max(frame.height, estimated, used, viewportHeight)
        guard height - frame.height > 0.5 else { return }
        setFrameSize(NSSize(width: frameWidthContainingText, height: height))
    }

    private func requestContentResize(
        _ request: ContentResizeRequest,
        anchor: ViewportAnchor? = nil,
        viewportY: CGFloat? = nil,
        preservingReadingPosition: Bool = true
    ) {
        if let anchor { pendingResizeAnchor = anchor }
        if let viewportY { pendingResizeViewportY = viewportY }
        if request == .scrollRepair {
            pendingResizeAnchor = nil
            pendingResizeViewportY = nil
        }
        pendingResizeRequest = ContentResizePolicy.merge(pendingResizeRequest, with: request)
        guard let pending = pendingResizeRequest else { return }

        resizeGeneration &+= 1
        let generation = resizeGeneration
        resizeWorkItem?.cancel()
        resizeWorkItem = nil

        if pending == .immediate {
            pendingResizeRequest = nil
            let anchor = pendingResizeAnchor
            pendingResizeAnchor = nil
            let viewportY = pendingResizeViewportY
            pendingResizeViewportY = nil
            resizeNeedsRepair = false
            resizeToFitContent(layoutScope: .document, preservingReadingPosition: preservingReadingPosition)
            if let anchor {
                interruptAnimatedScroll()
                restoreViewport(to: anchor)
            } else if let viewportY {
                interruptAnimatedScroll()
                restoreViewport(y: viewportY)
            }
            return
        }
        resizeNeedsRepair = true

        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.resizeGeneration == generation else { return }
            self.resizeWorkItem = nil
            guard self.pendingResizeRequest != nil else { return }
            self.pendingResizeRequest = nil
            let anchor = self.pendingResizeAnchor
            self.pendingResizeAnchor = nil
            let viewportY = self.pendingResizeViewportY
            self.pendingResizeViewportY = nil
            self.resizeNeedsRepair = pending == .semantic
            self.resizeToFitContent(
                layoutScope: pending == .semantic ? .viewport : .document,
                preservingReadingPosition: preservingReadingPosition)
            if let anchor {
                self.interruptAnimatedScroll()
                self.restoreViewport(to: anchor)
            } else if let viewportY {
                self.interruptAnimatedScroll()
                self.restoreViewport(y: viewportY)
            }
            if pending == .viewport {
                self.synchronizeVisibleLayout()
            }
        }
        resizeWorkItem = workItem
        let delay = ContentResizePolicy.idleDelay(for: pending)
        if delay == 0 {
            DispatchQueue.main.async(execute: workItem)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
        }
    }

    private func preparePresentationRefresh() -> Bool {
        guard let storage = textStorage,
              storage.length == parsedDocument.length,
              storage.string.utf16.elementsEqual(parsedDocument.text.utf16) else {
            pendingPresentationRefresh = true
            return false
        }
        return true
    }

    private func synchronizeStyleSheet() {
        engine.styleSheet = styleSheet
        fragmentContext.styleSheet = styleSheet
        fragmentContext.invalidateDerivedLayout()
        applyMeasure()
        applyModeChrome()
    }

    private func rebuildEverything() {
        guard preparePresentationRefresh() else { return }
        guard let storage = textStorage else { return }
        contentStorage.performEditingTransaction {
            rebuildParagraphIndex()
            engine.decorate(storage, document: parsedDocument, dirty: .wholesale)
            autoreleasepool { applySourcePresentation() }
            applyInvisibles()
            autoreleasepool { rebuildBaseDisplayMap(document: parsedDocument) }
            autoreleasepool { refreshElision(rebuildingMap: false) }
            autoreleasepool { rebuildDisplayMap(fullRefresh: true) }
            applyOverlays()
            applyPathExistence()
            invalidateAllFragments()
            gutterRail?.reload()
            refreshFragmentAccessibility()
        }
    }

    private func restyleAttributesPreservingGeometry() {
        guard preparePresentationRefresh() else { return }
        guard let storage = textStorage else { return }
        engine.decorate(storage, document: parsedDocument, dirty: .wholesale)
        applySourcePresentation()
        applyOverlays()
        applyPathExistence()
        rebuildBaseDisplayMap(document: parsedDocument)
        rebuildDisplayMap(fullRefresh: true)
        invalidateAllFragments()
        if exceedsEagerLayoutBudget {
            markdownLayoutManager.textViewportLayoutController.layoutViewport()
        } else {
            markdownLayoutManager.ensureLayout(for: markdownLayoutManager.documentRange)
        }
        gutterRail?.reload()
        needsDisplay = true
    }

    private func refreshBaseLayoutMap() {
        baseLayoutMap = layoutDisplayMap(from: baseDisplayMap)
    }

    private func rebuildBaseDisplayMap(document: ParsedDocument) {
        animationOverlays.values.forEach { $0.removeFromSuperview() }
        animationOverlays.removeAll()
        imagePlaybackIntent.removeAll()
        publishFragmentAccessibility()
        inlineImages.allowsPlayback = allowsAnimatedImages
        inlineImages.maximumSize = CGSize(width: max(1, (textContainer?.size.width ?? styleSheet.measureWidth) - RenderMetrics.codeBleed), height: 480)
        inlineImages.displayScale = window?.backingScaleFactor ?? 2
        inlineImages.imageDidArrive = { [weak self] in self?.scheduleInlineImageRefresh() }
        inlineImages.animatedItems.removeAll(keepingCapacity: true)
        let maps = PresentationMaps.base(
            document: document,
            engine: engine,
            styleSheet: styleSheet,
            policy: effectivePolicy,
            excluding: sourceFocus.range,
            reflowHardWrappedParagraphs: configuration.reflowHardWrappedParagraphs,
            text: (textStorage?.string ?? "") as NSString,
            paragraphIndex: paragraphIndex,
            inlineImages: inlineImages,
            joinsHTMLParagraphs: true
        )
        baseHiddenRanges = maps.hidden
        hardWrapRanges = maps.hardWrapRanges
        hardWrapSubstitutions = maps.hardWrapSubstitutions
        baseDisplayMap = maps.logical
        baseLayoutMap = layoutDisplayMap(from: baseDisplayMap)
        displayMap = baseLayoutMap
    }

    private let layoutMapBuilder = LayoutMapBuilder()

    private func layoutDisplayMap(from logical: DisplayMap) -> DisplayMap {
        layoutMapBuilder.layoutDisplayMap(from: logical, paragraphs: paragraphIndex, storage: textStorage)
    }

    private func applySourcePresentation(scopes: [NSRange]? = nil) {
        guard let storage = textStorage, storage.length > 0 else { return }
        let whole = NSRange(location: 0, length: storage.length)

        let target: NSRange
        switch sourceFocus {
        case .none:
            guard appliedSourceFocus != .none else { return }
            let previous = sourcePresentationRange(for: appliedSourceFocus, in: whole)
            if let previous {
                storage.beginEditing()
                storage.removeAttribute(.drSourceFocus, range: previous)
                storage.endEditing()
            }
            appliedSourceFocus = .none
            return
        case .document:
            appliedSourceFocus = .document
            return
        case .scoped(let range):
            let lower = max(0, min(range.location, storage.length))
            let upper = max(lower, min(range.upperBound, storage.length))
            guard upper > lower else { return }
            target = NSRange(location: lower, length: upper - lower)
        }

        let focusChanged = appliedSourceFocus != sourceFocus
        if focusChanged,
           let previous = sourcePresentationRange(for: appliedSourceFocus, in: whole) {
            storage.removeAttribute(.drSourceFocus, range: previous)
        }
        appliedSourceFocus = sourceFocus

        let applicationRanges: [NSRange]
        if focusChanged || scopes == nil {
            applicationRanges = [target]
        } else {
            applicationRanges = RangeSet.normalized((scopes ?? []).compactMap {
                $0.intersection(target)
            })
        }
        guard !applicationRanges.isEmpty else { return }

        storage.beginEditing()
        defer { storage.endEditing() }

        var attributes = styleSheet.monoFontAttributes()
        attributes[.drSourceFocus] = true

        let source = storage.string as NSString
        let paragraphs = RangeSet.normalized(applicationRanges.compactMap { range in
            let lower = source.paragraphRange(for: NSRange(location: range.location, length: 0))
            let upperOffset = max(range.location, range.upperBound - 1)
            let upper = source.paragraphRange(for: NSRange(location: upperOffset, length: 0))
            return lower.union(upper).intersection(target)
        })
        var styleCache: [SourceParagraphSpacing: NSParagraphStyle] = [:]
        func paragraphStyle(_ spacing: SourceParagraphSpacing) -> NSParagraphStyle {
            if let cached = styleCache[spacing] { return cached }
            let style = SourceTypography.paragraphStyle(for: styleSheet).mutableCopy() as! NSMutableParagraphStyle
            style.paragraphSpacingBefore = spacing.before
            style.paragraphSpacing = spacing.after
            let immutable = style.copy() as! NSParagraphStyle
            styleCache[spacing] = immutable
            return immutable
        }

        for range in applicationRanges {
            storage.addAttributes(attributes, range: range)
        }

        for paragraphsRange in paragraphs {
            var cursor = paragraphsRange.location
            while cursor < paragraphsRange.upperBound {
                let paragraph = source.paragraphRange(for: NSRange(location: cursor, length: 0))
                    .intersection(target) ?? NSRange(location: cursor, length: 0)
                guard paragraph.length > 0 else { break }
                let spacing = SourceParagraphSpacing(
                    before: cursor == target.location ? 28 : 0,
                    after: paragraph.upperBound >= target.upperBound ? 8 : 0
                )
                storage.addAttribute(
                    .paragraphStyle, value: paragraphStyle(spacing), range: paragraph
                )
                cursor = paragraph.upperBound
            }
        }
    }

    private struct SourceParagraphSpacing: Hashable {
        let before: CGFloat
        let after: CGFloat
    }

    private func sourcePresentationRange(for focus: SourceFocus, in whole: NSRange) -> NSRange? {
        switch focus {
        case .none:
            return nil
        case .document:
            return whole
        case .scoped(let range):
            return range.intersection(whole)
        }
    }

    func rebuildParagraphIndex() {
        guard let storage = textStorage else { return }
        paragraphIndex = ParagraphIndex(text: storage.string as NSString)
        fragmentContext.paragraphIndex = paragraphIndex
    }

    var currentDisplayMap: DisplayMap { displayMap }

    func paragraphRange(containing offset: Int) -> NSRange {
        paragraphIndex.paragraphRange(containing: offset)
    }

    func refreshDisplayMapForComposition() {
        rebuildDisplayMap()
    }

    func projectDisplayMapAcrossEdit(
        _ edit: NSRange,
        insertedLength: Int,
        oldParagraphs: ParagraphIndex,
        oldHiddenRanges: [NSRange],
        preservesParagraphStructure: Bool
    ) {
        let previousLogicalMap = baseDisplayMap
        let previousLayoutMap = baseLayoutMap
        let oldDisplayObjects = previousLogicalMap.substitutions.filter {
            !$0.isHidden && !$0.isHardWrapReflow
        }
        let oldLayoutSubstitutions = previousLayoutMap.stylesHiddenMarkersFromSource
            ? [] : previousLayoutMap.substitutions
        let projection = SourceEditProjection(
            edit: edit,
            insertedLength: insertedLength,
            oldParagraphs: oldParagraphs
        )
        func projectPresentationRange(_ range: NSRange) -> NSRange? {
            preservesParagraphStructure
                ? projection.projectUnchanged(range)
                : projection.project(range)
        }
        let projectedHidden = oldHiddenRanges.compactMap(projectPresentationRange)
        let projectedDisplayObjects = oldDisplayObjects.compactMap {
            substitution -> DisplaySubstitution? in
            guard let range = projectPresentationRange(substitution.sourceRange) else {
                return nil
            }
            var projected = substitution
            projected.sourceRange = range
            return projected
        }
        let projectedLayoutSubstitutions = oldLayoutSubstitutions.compactMap {
            substitution -> DisplaySubstitution? in
            guard let range = projectPresentationRange(substitution.sourceRange) else {
                return nil
            }
            var projected = substitution
            projected.sourceRange = range
            return projected
        }
        let projectedHardWrapRanges = RangeSet.normalized(
            hardWrapRanges.compactMap {
                projection.projectContainer(
                    $0,
                    preservingStructure: preservesParagraphStructure
                )
            }
        )
        let projectedHardWrapSubstitutions = hardWrapSubstitutions.compactMap {
            substitution -> DisplaySubstitution? in
            guard let range = projection.projectUnchanged(substitution.sourceRange),
                  RangeSet.covers(projectedHardWrapRanges, range.location) else {
                return nil
            }
            var projected = substitution
            projected.sourceRange = range
            return projected
        }

        baseHiddenRanges = projectedHidden
        hardWrapRanges = projectedHardWrapRanges
        hardWrapSubstitutions = projectedHardWrapSubstitutions
        let projectedLogicalSubstitutions = projectedHidden.map(DisplaySubstitution.hide)
            + projectedDisplayObjects
            + projectedHardWrapSubstitutions
        baseDisplayMap = previousLogicalMap.projectingStableTopology(
            paragraphs: paragraphIndex,
            substitutions: projectedLogicalSubstitutions,
            hiddenRanges: projectedHidden
        )
        if previousLayoutMap.stylesHiddenMarkersFromSource {
            baseLayoutMap = baseDisplayMap.stylingHiddenMarkersFromSource()
        } else {
            baseLayoutMap = previousLayoutMap.projectingStableTopology(
                paragraphs: paragraphIndex,
                substitutions: projectedLayoutSubstitutions,
                hiddenRanges: projectedHidden
            )
        }
        displayMap = baseLayoutMap
        substitution.displayMap = baseDisplayMap
        revealParagraph = nil

        guard let storage = textStorage, storage.length > 0 else { return }
        let insertedEnd = min(storage.length, edit.location + insertedLength)
        let first = paragraphIndex.paragraphRange(containing: min(edit.location, storage.length))
        let last = paragraphIndex.paragraphRange(containing: max(edit.location, insertedEnd - 1))
        let affected = first.union(last).intersection(NSRange(location: 0, length: storage.length))
        guard let affected, affected.length > 0 else { return }
        // A length-changing edit moves the NSTextRange of every element after
        // it.  The content-storage cache already drops those shifted elements,
        // but TextKit's layout manager owns a second cache of fragments.  If
        // only `affected` is invalidated, that cache can keep the old suffix
        // while accepting its shifted replacement: both generations then draw
        // at once, producing stacked rows and invalid geometry for viewport
        // restoration.  Preserve the settled prefix, but retire the complete
        // suffix whose source identity changed.  Same-length replacements do
        // not move downstream ranges and remain paragraph-local.
        let layoutAffected = insertedLength == edit.length
            ? affected
            : NSRange(location: affected.location, length: storage.length - affected.location)
        contentStorage.configure(
            paragraphIndex: paragraphIndex,
            reflowRanges: projectedHardWrapRanges,
            displayMap: displayMap,
            invalidating: [layoutAffected]
        )
        storage.beginEditing()
        storage.removeAttribute(.drFragment, range: affected)
        storage.removeAttribute(.drElided, range: affected)
        storage.endEditing()
        applyHiddenAttribute(projectedHidden, scope: affected)
        invalidateFragments(in: layoutAffected)
    }

    func beginSourceEdit() {
        mouseSelectionPresentation = nil
        viewportRepairGeneration &+= 1
        isPerformingSourceEdit = true
        substitution.displayMap = .identity
        contentStorage.suspendCustomLayout()
    }

    func endSourceEdit() {
        isPerformingSourceEdit = false
    }


    private func rebuildDisplayMap(
        fullRefresh: Bool = false,
        additionalScopes: [NSRange] = [],
        shiftedLayoutStart: Int? = nil,
        caretPresentation: CaretPresentation? = nil
    ) {
        let previousMap = displayMap
        let caret = caretPresentation.map(\.caret) ?? (suppressesCaretReveal ? nil : primarySourceCaret)
        let selection = caretPresentation.map(\.selections.first)
            ?? (suppressesCaretReveal ? nil : sourceSelectedRanges.first)
        let previousMathSource = fragmentContext.mathSourcePayload
        fragmentContext.mathSourcePayload = mode == .live ? mathPayload(for: selection, kind: .blockMath) : nil
        let currentMathSource = fragmentContext.mathSourcePayload
        defer {
            if !fullRefresh, previousMathSource !== currentMathSource {
                for payload in [previousMathSource, currentMathSource].compactMap({ $0 }) {
                    guard let range = clampToStorage(payload.sourceRange) else { continue }
                    contentStorage.performEditingTransaction {
                        contentStorage.invalidateElements(in: range)
                        textStorage?.edited(.editedAttributes, range: range, changeInLength: 0)
                    }
                    invalidateFragments(in: range, includingRendering: true)
                }
            }
        }
        var hidden = baseHiddenRanges
        var revealedForAttributes: [NSRange] = []
        var requiresFullHiddenRefresh = false
        var hiddenIsParagraphScoped = false
        var logicalDisplayMap = baseDisplayMap
        let inlineMathSelection = effectivePolicy.revealsAtCaret && (selection?.length ?? 0) > 0
            ? mathPayload(for: selection, kind: .inlineMath)?.sourceRange : nil
        let current = (caret ?? inlineMathSelection?.location).map {
            paragraphIndex.paragraphRange(containing: $0)
        }
        var layoutMap = baseLayoutMap

        if let composing = composingParagraph {
            hidden = hidden.filter { $0.upperBound <= composing.location || $0.location >= composing.upperBound }
            func stillHiding(in map: DisplayMap) -> [DisplaySubstitution] {
                map.substitutions(inParagraphContaining: composing.location).filter { entry in
                    !baseHiddenRanges.contains { hiddenRange in hiddenRange == entry.sourceRange }
                }
            }
            logicalDisplayMap = baseDisplayMap.replacingParagraph(
                containing: composing.location, with: stillHiding(in: baseDisplayMap))
            layoutMap = baseLayoutMap.replacingParagraph(
                containing: composing.location, with: stillHiding(in: baseLayoutMap))
            requiresFullHiddenRefresh = caret == nil
        } else if effectivePolicy.revealsAtCaret {
            let selections = caretPresentation?.selections ?? sourceSelectedRanges
            let revealed = MarkerPolicy.revealedMarkerRanges(
                document: parsedDocument, policy: effectivePolicy,
                caret: caret, selections: selections)
            let revealedMath = caret.map {
                InlineMathDisplay.ranges(in: parsedDocument, touching: $0)
            } ?? [inlineMathSelection].compactMap { $0 }
            let revealedDisplayObjects = revealed + revealedMath
            let isParagraphLocal = current.map { paragraph in
                selections.count <= 1 && revealedDisplayObjects.allSatisfy {
                    $0.location >= paragraph.location && $0.upperBound <= paragraph.upperBound
                }
            } ?? false
            if let paragraph = current, isParagraphLocal {
                if !revealedDisplayObjects.isEmpty {
                    logicalDisplayMap = baseDisplayMap.replacingParagraph(containing: paragraph.location,
                                                                           excluding: revealedDisplayObjects)
                    layoutMap = baseLayoutMap.replacingParagraph(containing: paragraph.location,
                                                                 excluding: revealedDisplayObjects)
                    revealedForAttributes = revealed
                }
                if !fullRefresh, additionalScopes.isEmpty {
                    let affected = [paragraph, revealParagraph].compactMap { $0 }
                    hidden = RangeSet.normalized(affected.flatMap {
                        baseDisplayMap.hiddenRanges(inParagraphContaining: $0.location)
                    })
                    hiddenIsParagraphScoped = true
                }
            } else if !revealedDisplayObjects.isEmpty {
                hidden = subtract(revealed, from: hidden)
                func unrevealed(in map: DisplayMap) -> [DisplaySubstitution] {
                    map.substitutions.filter { entry in
                        !revealedDisplayObjects.contains { $0 == entry.sourceRange }
                    }
                }
                logicalDisplayMap = DisplayMap(
                    paragraphs: paragraphIndex, substitutions: unrevealed(in: baseDisplayMap))
                layoutMap = DisplayMap(
                    paragraphs: paragraphIndex, substitutions: unrevealed(in: baseLayoutMap))
                requiresFullHiddenRefresh = true
            }
        }
        substitution.displayMap = logicalDisplayMap
        displayMap = layoutMap

        let isFullRefresh = fullRefresh || (requiresFullHiddenRefresh && additionalScopes.isEmpty)
        // The caret's paragraph and the one it just left are two *discrete*
        // paragraphs.  Covering them with the single range that spans them —
        // and everything in between — is what made clicking feel broken: click
        // far from the last caret and the sweep below cleared `.drHidden`
        // across every paragraph between the two while `hidden` only carried
        // the endpoints' markers to restore, and `invalidateFragments` threw
        // away resolved layout for the whole span.  TextKit then redrew that
        // span from its own line-height estimates, so the page slid out from
        // under the pointer by hundreds of points — the "screen teleports"
        // jolt — and the raw markers in between stopped being marked hidden.
        //
        // Keep them separate.  `normalized` still fuses the two into one range
        // when the caret only moved to a neighbouring paragraph, so the common
        // case costs exactly what it did before.
        let paragraphs = isFullRefresh ? [] : [revealParagraph, current].compactMap { $0 }
        if !isFullRefresh, additionalScopes.isEmpty, shiftedLayoutStart == nil,
           let current,
           baseDisplayMap.substitutions(inParagraphContaining: current.location).isEmpty,
           revealParagraph.map({
               baseDisplayMap.substitutions(inParagraphContaining: $0.location).isEmpty
           }) ?? true {
            revealParagraph = current
            return
        }
        if !isFullRefresh, additionalScopes.isEmpty, shiftedLayoutStart == nil,
           displayMap.hasSameSubstitutions(as: previousMap) {
            revealParagraph = current
            return
        }
        let touched: [NSRange]
        if hiddenIsParagraphScoped || paragraphs.count < 2 {
            touched = paragraphs
        } else {
            touched = [paragraphs[0].union(paragraphs[1])]
        }
        revealParagraph = current
        let invalidatedScopes = RangeSet.normalized(additionalScopes + touched)
        let shiftedLayout: [NSRange] = shiftedLayoutStart.map { offset in
            let start = paragraphIndex.paragraphRange(containing: offset).location
            return [NSRange(location: start, length: paragraphIndex.length - start)]
        } ?? []
        let layoutScopes = RangeSet.normalized(invalidatedScopes + shiftedLayout)
        contentStorage.configure(
            paragraphIndex: paragraphIndex,
            reflowRanges: hardWrapRanges,
            displayMap: displayMap,
            invalidating: isFullRefresh ? nil : layoutScopes
        )
        if isFullRefresh {
            applyHiddenAttribute(hidden, scope: nil, excluding: revealedForAttributes)
            invalidateFragments(in: nil)
        } else {
            for scope in invalidatedScopes {
                applyHiddenAttribute(hidden, scope: scope, excluding: revealedForAttributes)
            }
            for scope in layoutScopes {
                invalidateFragments(in: scope)
            }
        }
    }

    private func mathPayload(for selection: NSRange?, kind: FragmentKind) -> FragmentPayload? {
        guard let storage = textStorage, let selection, selection.location < storage.length,
              let payload = storage.attribute(.drFragment, at: selection.location,
                                              effectiveRange: nil) as? FragmentPayload,
              payload.kind == kind else { return nil }
        let math = payload.sourceRange
        if selection.length == 0 {
            return selection.location > math.location && selection.location < math.upperBound ? payload : nil
        }
        return selection.location >= math.location && selection.upperBound <= math.upperBound ? payload : nil
    }

    private func applyHiddenAttribute(_ hidden: [NSRange], scope: NSRange?, excluding: [NSRange] = []) {
        guard let storage = textStorage, storage.length > 0 else { return }
        let window = scope.flatMap { clampToStorage($0) } ?? NSRange(location: 0, length: storage.length)
        PresentationMaps.applyHiddenAttribute(hidden, to: storage, scope: window, excluding: excluding)
    }

    private func subtract(_ removed: [NSRange], from ranges: [NSRange]) -> [NSRange] {
        guard !removed.isEmpty else { return ranges }
        var out: [NSRange] = []
        out.reserveCapacity(ranges.count)
        for range in ranges where !removed.contains(where: { $0.location == range.location && $0.length == range.length }) {
            out.append(range)
        }
        return out
    }


    private func refreshElision(rebuildingMap: Bool = true) {
        elision = ElisionPlan.make(
            document: parsedDocument, zoom: zoomLevel,
            foldedHeadingSlugs: foldedHeadingSlugs, searchHits: searchHits,
            caret: primarySourceCaret, selections: expandedElisionRanges)
        fragmentContext.cueElision = elision
        let definitionElisions: [NSRange]
        if effectivePolicy.hidesBlockMarkers {
            let source = (textStorage?.string ?? "") as NSString
            definitionElisions = (
                parsedDocument.linkReferences.values.map(\.range)
                    + parsedDocument.footnotes.values.map(\.range)
            ).map { source.paragraphRange(for: $0) }
        } else {
            definitionElisions = []
        }
        fragmentContext.elision = ElisionPlan(
            elidedRanges: RangeSet.normalized(elision.elidedRanges + definitionElisions),
            forcedVisibleRanges: elision.forcedVisibleRanges
        )
        applyElidedAttribute()
        if rebuildingMap {
            rebuildDisplayMap(fullRefresh: true)
            gutterRail?.reload()
        }
    }

    private func applyElidedAttribute() {
        guard let storage = textStorage, storage.length > 0 else { return }
        let definitionElisions: [NSRange]
        if effectivePolicy.hidesBlockMarkers {
            let source = storage.string as NSString
            definitionElisions = (
                parsedDocument.linkReferences.values.map(\.range)
                    + parsedDocument.footnotes.values.map(\.range)
            ).map { source.paragraphRange(for: $0) }
        } else {
            definitionElisions = []
        }
        let identity = elision.isIdentity && definitionElisions.isEmpty
        defer { elisionWasIdentity = identity }
        if identity && elisionWasIdentity { return }
        let whole = NSRange(location: 0, length: storage.length)
        storage.beginEditing()
        storage.removeAttribute(.drElided, range: whole)
        for range in RangeSet.normalized(elision.elidedRanges + definitionElisions) {
            guard range.upperBound <= storage.length, range.length > 0 else { continue }
            storage.addAttribute(.drElided, value: true, range: range)
        }
        storage.endEditing()
    }

    private func unfoldHeadingsContaining(_ hits: [NSRange]) {
        guard !foldedHeadingSlugs.isEmpty, !hits.isEmpty else { return }
        var unfolded = foldedHeadingSlugs
        for heading in parsedDocument.headings where foldedHeadingSlugs.contains(heading.slug) {
            let body = ElisionPlan.bodyRange(of: heading)
            if hits.contains(where: { $0.location < body.upperBound && body.location < $0.upperBound }) {
                unfolded.remove(heading.slug)
            }
        }
        if unfolded != foldedHeadingSlugs { foldedHeadingSlugs = unfolded }
    }

    func expandElision(at offset: Int) {
        guard let range = elision.range(containing: offset) else { return }
        expandedElisionRanges.append(range)
        refreshElision()
    }


    public func setCodeBlockCollapsed(_ collapsed: Bool, at offset: Int) {
        codeCollapseOverrides[offset] = collapsed
        fragmentContext.collapseOverrides = codeCollapseOverrides
        invalidateAllFragments()
    }

    func isCollapsed(_ payload: FragmentPayload) -> Bool {
        codeCollapseOverrides[payload.sourceRange.location] ?? payload.isCollapsed
    }


    private func reapplyOverlays(invalidating ranges: [NSRange], invalidateFragments: Bool = true) {
        guard let storage = textStorage, !ranges.isEmpty || !overlayRanges.isEmpty else { return }
        let blocks = RangeSet.normalized(ranges.compactMap { clampToStorage($0) })
        if !blocks.isEmpty {
            let dirty = DirtySet(ranges: blocks, isWholesale: false)
            let rewritten = engine.decoratedBounds(
                for: dirty, in: parsedDocument, length: storage.length)
            engine.decorate(storage, document: parsedDocument, dirty: dirty)
            rebuildDisplayMap(additionalScopes: rewritten)
        }
        applyOverlays()
        applyPathExistence()
        refreshBaseLayoutMap()
        if invalidateFragments {
            invalidateAllFragments()
        }
    }

    private func applyOverlays(scopes: [NSRange]? = nil) {
        guard let storage = textStorage, storage.length > 0 else { return }
        guard !searchHits.isEmpty || currentSearchHit != nil || !changeMarks.isEmpty || speechHighlight != nil else {
            overlayRanges = []
            objectChangeMarks = []
            return
        }
        func needsApplication(_ range: NSRange) -> Bool {
            guard let scopes else { return true }
            return scopes.contains { NSIntersectionRange($0, range).length > 0 }
        }
        storage.beginEditing()
        for hit in searchHits {
            guard let range = clampToStorage(hit), needsApplication(range) else { continue }
            storage.addAttribute(.drSearchHit, value: true, range: range)
            tint(styleSheet.searchHit, over: range, in: storage)
            setReadableForeground(over: range, background: styleSheet.searchHit, in: storage)
        }
        if let current = currentSearchHit, let range = clampToStorage(current),
           needsApplication(range) {
            storage.addAttribute(.drCurrentSearchHit, value: true, range: range)
            tint(styleSheet.searchHitCurrent, over: range, in: storage)
            setReadableForeground(over: range, background: styleSheet.searchHitCurrent, in: storage)
        }
        if let spoken = speechHighlight, let range = clampToStorage(spoken),
           needsApplication(range) {
            storage.addAttribute(.drSpeechHighlight, value: true, range: range)
            tint(styleSheet.searchHitCurrent, over: range, in: storage)
            setReadableForeground(over: range, background: styleSheet.searchHitCurrent, in: storage)
        }
        objectChangeMarks = []
        for mark in changeMarks {
            guard let range = clampToStorage(mark.range) else { continue }
            guard needsApplication(range) else {
                if mark.kind != .deleted,
                   glyphBearingRanges(in: range, storage: storage).isEmpty {
                    objectChangeMarks.append(mark)
                }
                continue
            }
            storage.addAttribute(.drChange, value: mark.kind.rawValue, range: range)
            if mark.kind == .deleted {
                storage.addAttribute(.drChangeGhost, value: mark.deletedText, range: range)
                continue
            }
            let unvisitedTintAlpha: CGFloat = 0.18
            let visitedTintAlpha: CGFloat = 0.045
            let alpha: CGFloat = mark.visited ? visitedTintAlpha : unvisitedTintAlpha
            let colour = styleSheet.changeColor(mark.kind).withAlphaComponent(alpha)
            var paintedAnything = false
            for word in mark.words {
                guard let wordRange = clampToStorage(word) else { continue }
                paintedAnything = tint(colour, over: wordRange, in: storage) || paintedAnything
                guard styleSheet.increaseContrast else { continue }
                let underline: NSUnderlineStyle = mark.kind == .inserted
                    ? .single
                    : [.single, .patternDash]
                storage.addAttributes([
                    .underlineStyle: underline.rawValue,
                    .underlineColor: styleSheet.changeColor(mark.kind),
                ], range: wordRange)
            }
            if !paintedAnything {
                objectChangeMarks.append(mark)
            }
        }
        storage.endEditing()
        overlayRanges = searchHits + changeMarks.map(\.range) + [speechHighlight].compactMap { $0 }
    }

    @discardableResult
    private func tint(_ colour: NSColor, over range: NSRange, in storage: NSTextStorage) -> Bool {
        var painted = false
        for visible in glyphBearingRanges(in: range, storage: storage) {
            storage.addAttribute(.backgroundColor, value: colour, range: visible)
            painted = true
        }
        return painted
    }

    private func setReadableForeground(
        over range: NSRange,
        background: NSColor,
        in storage: NSTextStorage
    ) {
        guard let rgb = background.usingColorSpace(.sRGB) else { return }
        let luminance = 0.2126 * rgb.redComponent
            + 0.7152 * rgb.greenComponent
            + 0.0722 * rgb.blueComponent
        let foreground = luminance > 0.55 ? NSColor.black : NSColor.white
        for visible in glyphBearingRanges(in: range, storage: storage) {
            storage.addAttribute(.foregroundColor, value: foreground, range: visible)
        }
    }

    private func glyphBearingRanges(in range: NSRange, storage: NSTextStorage) -> [NSRange] {
        var excluded: [NSRange] = []
        excluded.append(contentsOf: RangeSet.intersecting(baseHiddenRanges, range))
        storage.enumerateAttribute(.drHidden, in: range) { value, subrange, _ in
            if value != nil { excluded.append(subrange) }
        }
        storage.enumerateAttribute(.drFragment, in: range) { value, subrange, _ in
            guard let payload = value as? FragmentPayload, payload.kind.replacesGlyphs else { return }
            excluded.append(subrange)
        }
        guard !excluded.isEmpty else { return [range] }

        var out: [NSRange] = []
        var cursor = range.location
        for gap in RangeSet.normalized(excluded) {
            if gap.location > cursor {
                out.append(NSRange(location: cursor, length: gap.location - cursor))
            }
            cursor = max(cursor, gap.upperBound)
        }
        if cursor < range.upperBound {
            out.append(NSRange(location: cursor, length: range.upperBound - cursor))
        }
        return out
    }

    private func drawDeletedChangeMarks(in dirtyRect: NSRect) {
        let deletions = changeMarks.filter { $0.kind == .deleted }
        guard !deletions.isEmpty, let context = NSGraphicsContext.current?.cgContext else { return }
        let colour = styleSheet.changeColor(.deleted)
        let width: CGFloat = 3
        for mark in deletions {
            guard let rect = rect(forOffset: mark.range.location), rect.intersects(dirtyRect) else { continue }
            let wedge = NSRect(
                x: max(0, rect.minX - width - 2),
                y: rect.minY,
                width: width,
                height: max(4, min(rect.height, styleSheet.lineHeight))
            )
            context.setFillColor(colour.withAlphaComponent(mark.visited ? 0.35 : 0.9).cgColor)
            context.fill(wedge)
        }
    }

    private func drawObjectChangeMarks(in dirtyRect: NSRect) {
        guard !objectChangeMarks.isEmpty, let context = NSGraphicsContext.current?.cgContext else { return }
        let width: CGFloat = 2
        for mark in objectChangeMarks {
            guard let start = rect(forOffset: mark.range.location),
                  let end = rect(forOffset: max(mark.range.location, mark.range.upperBound - 1))
            else { continue }
            let band = NSRect(
                x: max(0, start.minX - width - 6),
                y: start.minY,
                width: width,
                height: max(styleSheet.lineHeight, end.maxY - start.minY)
            )
            guard band.intersects(dirtyRect) else { continue }
            let colour = styleSheet.changeColor(mark.kind)
            context.setFillColor(colour.withAlphaComponent(mark.visited ? 0.3 : 0.75).cgColor)
            context.fill(band)
        }
    }

    /// Re-runs path-existence styling after the resolver has warmed its cache.
    public func refreshPathExistence(completion: (() -> Void)? = nil) {
        invalidatePathExistenceCache()
        let refreshGeneration = pathRefreshGeneration
        let documentGeneration = updateGeneration
        guard !parsedDocument.pathTokens.isEmpty else {
            completion?()
            return
        }
        refreshPathExistence(
            parsedDocument.pathTokens,
            from: 0,
            documentGeneration: documentGeneration,
            refreshGeneration: refreshGeneration,
            completion: completion
        )
    }

    /// Split panes share attributed storage but keep independent lookup caches.
    /// Clear every pane before one owner repairs the shared attributes.
    public func invalidatePathExistenceCache() {
        pathRefreshGeneration &+= 1
        pathExistence.removeAll(keepingCapacity: true)
    }

    private func refreshPathExistence(
        _ tokens: [ResolvableToken],
        from start: Int,
        documentGeneration: Int,
        refreshGeneration: UInt,
        completion: (() -> Void)?
    ) {
        guard updateGeneration == documentGeneration,
              pathRefreshGeneration == refreshGeneration,
              let storage = textStorage,
              start < tokens.count else { return }

        let end = min(start + 128, tokens.count)
        storage.beginEditing()
        for resolvable in tokens[start..<end] {
            guard let range = clampToStorage(resolvable.range) else { continue }
            let exists = markdownDelegate?.markdownTextView(
                self,
                pathExistsFor: resolvable.token
            ) ?? true
            pathExistence[resolvable.token] = exists
            storage.addAttribute(.drPathExists, value: exists, range: range)
            if exists {
                storage.addAttribute(.foregroundColor, value: styleSheet.textSecondary, range: range)
                storage.removeAttribute(.underlineStyle, range: range)
                storage.removeAttribute(.underlineColor, range: range)
            } else {
                storage.addAttributes([
                    .foregroundColor: styleSheet.textSecondary,
                    .underlineStyle: NSUnderlineStyle.patternDot.rawValue | NSUnderlineStyle.single.rawValue,
                    .underlineColor: styleSheet.textFaint,
                ], range: range)
            }
        }
        storage.endEditing()
        needsDisplay = true

        guard end < tokens.count else {
            completion?()
            return
        }
        DispatchQueue.main.async { [weak self] in
            self?.refreshPathExistence(
                tokens,
                from: end,
                documentGeneration: documentGeneration,
                refreshGeneration: refreshGeneration,
                completion: completion
            )
        }
    }

    private func applyPathExistence(scopes: [NSRange]? = nil) {
        guard let storage = textStorage, !parsedDocument.pathTokens.isEmpty else { return }
        storage.beginEditing()
        for resolvable in parsedDocument.pathTokens {
            guard let range = clampToStorage(resolvable.range) else { continue }
            if let scopes,
               !scopes.contains(where: { NSIntersectionRange($0, range).length > 0 }) {
                continue
            }
            let exists: Bool
            if let cached = pathExistence[resolvable.token] {
                exists = cached
            } else {
                exists = markdownDelegate?.markdownTextView(self, pathExistsFor: resolvable.token) ?? true
                pathExistence[resolvable.token] = exists
            }
            storage.addAttribute(.drPathExists, value: exists, range: range)
            if exists {
                storage.addAttribute(.foregroundColor, value: styleSheet.textSecondary, range: range)
                storage.removeAttribute(.underlineStyle, range: range)
                storage.removeAttribute(.underlineColor, range: range)
            } else {
                storage.addAttributes([
                    .foregroundColor: styleSheet.textSecondary,
                    .underlineStyle: NSUnderlineStyle.patternDot.rawValue | NSUnderlineStyle.single.rawValue,
                    .underlineColor: styleSheet.textFaint,
                ], range: range)
            }
        }
        storage.endEditing()
    }

    private func clampToStorage(_ range: NSRange) -> NSRange? {
        guard let storage = textStorage else { return nil }
        let lo = max(0, range.location)
        let hi = min(range.upperBound, storage.length)
        return hi > lo ? NSRange(location: lo, length: hi - lo) : nil
    }


    /// Selection converted out of TextKit's hybrid space (see `DisplayMap`).
    public var sourceSelectedRanges: [NSRange] {
        if let explicit = explicitSourceSelection, explicit.textKit == selectedRanges {
            return explicit.source
        }
        guard let storage = textStorage else { return [] }
        let fullSource = NSRange(location: 0, length: storage.length)
        let fullTextKit = displayMap.textKitRange(forSource: fullSource)
        return selectedRanges.map { value in
            let textKitRange = value.rangeValue
            if textKitRange.location <= fullTextKit.location,
               textKitRange.upperBound >= fullTextKit.upperBound {
                return fullSource
            }
            return displayMap.sourceRange(forTextKit: textKitRange)
        }
    }

    public var sourceSelectedRange: NSRange {
        sourceSelectedRanges.first ?? NSRange(location: 0, length: 0)
    }

    /// Primary caret, or `nil` when there is no caret at all (Read mode) or
    /// the selection is not empty.
    public var primarySourceCaret: Int? {
        guard effectivePolicy.showsInsertionPoint,
              let first = sourceSelectedRanges.first, first.length == 0 else { return nil }
        return first.location
    }

    public func setSourceSelectedRanges(_ ranges: [NSRange], preservingEditCaret: Bool = false) {
        guard !ranges.isEmpty, let storage = textStorage else { return }
        let bounded = ranges.map { range -> NSRange in
            let location = min(max(0, range.location), storage.length)
            return NSRange(location: location, length: min(max(0, range.length), storage.length - location))
        }
        let converted = bounded.map { NSValue(range: displayMap.textKitRange(forSource: $0)) }
        let needsExactRange = zip(bounded, converted).contains { source, textKit in
            source.length > 0 && displayMap.sourceRange(forTextKit: textKit.rangeValue) != source
        }
        explicitSourceSelection = preservingEditCaret || needsExactRange ? (source: bounded, textKit: converted) : nil
        guard converted != selectedRanges else { return }
        isApplyingSelection = true
        super.setSelectedRanges(converted, affinity: .downstream, stillSelecting: false)
        isApplyingSelection = false
    }

    public override func setSelectedRanges(
        _ ranges: [NSValue],
        affinity: NSSelectionAffinity,
        stillSelecting: Bool
    ) {
        if !isApplyingSelection { explicitSourceSelection = nil }
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        guard !isApplyingSelection, !isPerformingSourceEdit,
              !isTrackingMouseSelection, !stillSelecting else { return }
        handleSelectionChanged()
    }

    /// The binding layer gets first crack at a key before the caret does, so a
    /// bound chord (⌥↓/⌥↑ change jumps, ⌘⌥ restructure, and — when the surface
    /// is read-only — the bare 1–5 zoom / `n`/`p` / vim letters) can run.  A
    /// key the host does not claim falls through to normal text editing.
    public override func keyDown(with event: NSEvent) {
        mouseSelectionPresentation = nil
        interruptAnimatedScroll()
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if isEditable, modifiers == [.command],
           event.charactersIgnoringModifiers?.lowercased() == "a" {
            selectAll(nil)
            return
        }
        if keyEventHandler?(event) == true { return }
        if handleQuickLookSpace(event) { return }
        super.keyDown(with: event)
    }

    /// Keep AppKit's own mouse tracking on the same TextKit 2 hit test as the
    /// editor's hover, link, and source-offset paths.
    ///
    /// `NSTextView.characterIndexForInsertion(at:)` is a TextKit 1-era bridge.
    /// On a TextKit 2 view backed by a custom content manager it can fall back
    /// to the current selection or the document end while fragments are being
    /// materialized. The selection navigator uses the same layout fragments
    /// that draw the view, so the pointer, caret, and source-coordinate map
    /// share one geometry path.
    public override func characterIndexForInsertion(at point: NSPoint) -> Int {
        guard let textContainer else {
            return super.characterIndexForInsertion(at: point)
        }
        let origin = textContainerOrigin
        let width = max(1, textContainer.size.width)
        let localPoint = CGPoint(
            x: min(max(point.x - origin.x, 0), width),
            y: max(0, point.y - origin.y)
        )

        let lineHeight = max(1, styleSheet.lineHeight)
        markdownLayoutManager.ensureLayout(for: NSRect(
            x: 0,
            y: max(0, localPoint.y - lineHeight * 2),
            width: width,
            height: lineHeight * 4
        ))

        let documentLocation = contentStorage.documentRange.location
        let bounds = CGRect(
            x: 0,
            y: 0,
            width: width,
            height: max(frame.height, localPoint.y + lineHeight)
        )
        guard let selection = markdownLayoutManager.textSelectionNavigation.textSelections(
            interactingAt: localPoint,
            inContainerAt: documentLocation,
            anchors: [],
            modifiers: [],
            selecting: false,
            bounds: bounds
        ).first,
        let range = selection.textRanges.first else {
            return super.characterIndexForInsertion(at: point)
        }
        return markdownLayoutManager.offset(
            from: documentLocation,
            to: range.location
        )
    }

    func renderedMathSelection(at point: NSPoint, clickCount: Int) -> NSRange? {
        guard mode == .live else { return nil }
        let origin = textContainerOrigin
        let localPoint = NSPoint(x: point.x - origin.x, y: point.y - origin.y)
        let linePoint = NSPoint(x: 0, y: localPoint.y)
        guard let fragment = markdownLayoutManager.textLayoutFragment(for: linePoint) as? MathFragment else {
            return nil
        }
        var frame = fragment.layoutFragmentFrame
        frame.size.width = fragment.contentWidth
        guard frame.contains(localPoint) else { return nil }
        let range = fragment.payload.sourceRange
        guard let block = parsedDocument.root.block(at: range.location), block.range == range,
              case .mathBlock(let latex) = block.content,
              let storage = textStorage, latex.upperBound <= storage.length else { return nil }
        if clickCount == 2 { return latex }
        let firstSymbol = (storage.string as NSString).rangeOfCharacter(
            from: CharacterSet.whitespacesAndNewlines.inverted, range: latex)
        let start = firstSymbol.location == NSNotFound ? latex.location : firstSymbol.location
        if clickCount >= 3 {
            return latex.intersection(paragraphRange(containing: start))
        }
        return NSRange(location: start, length: 0)
    }

    func handleSelectionChanged(
        allowTypewriterScrolling: Bool = true,
        preservingViewport requestedViewportAnchor: ViewportAnchor? = nil
    ) {
        guard markdownDelegate?.markdownTextViewShouldHandleSelectionChange(self) != false else { return }
        if requestedViewportAnchor == nil {
            viewportRepairGeneration &+= 1
            localEditViewportAnchor = nil
        }
        pendingResizeAnchor = nil
        let viewportAnchor = requestedViewportAnchor ?? sourceSelectedRanges.first.flatMap { selection -> ViewportAnchor? in
            guard selection.length == 0 else { return nil }
            return captureViewportAnchor(at: selection.location)
        } ?? captureViewportAnchor()
        refreshCaretPresentation(currentCaretPresentation, preservingViewport: viewportAnchor)
        if pendingResizeRequest != nil {
            pendingResizeAnchor = viewportAnchor
            pendingResizeViewportY = nil
        }
        markdownDelegate?.markdownTextViewDidChangeSelection(self)
        if allowTypewriterScrolling, !isTrackingMouseSelection,
           configuration.typewriterScrolling, let caret = primarySourceCaret,
           sourceSelectedRange.length == 0 {
            scroll(toOffset: caret, position: .center, animated: true)
        }
    }

    private var currentCaretPresentation: CaretPresentation {
        CaretPresentation(caret: suppressesCaretReveal ? nil : primarySourceCaret,
                          selections: sourceSelectedRanges)
    }

    func rememberMouseSelectionPresentation(for event: NSEvent, at point: NSPoint) {
        guard event.clickCount == 1, mode == .live, effectivePolicy.revealsAtCaret else { return }
        mouseSelectionPresentation = MouseSelectionPresentation(
            caretPresentation: currentCaretPresentation,
            viewportAnchor: captureViewportAnchor(at: sourceOffset(at: point)),
            updateGeneration: updateGeneration,
            sourceFocus: sourceFocus,
            clickCount: event.clickCount,
            timestamp: event.timestamp
        )
    }

    func restoreMouseSelectionPresentation(for event: NSEvent) -> Bool {
        guard var initial = mouseSelectionPresentation,
              event.clickCount == initial.clickCount + 1,
              event.timestamp >= initial.timestamp,
              event.timestamp - initial.timestamp <= NSEvent.doubleClickInterval,
              window?.firstResponder === self,
              initial.updateGeneration == updateGeneration,
              initial.sourceFocus == sourceFocus,
              mode == .live, effectivePolicy.revealsAtCaret else {
            mouseSelectionPresentation = nil
            return false
        }
        isTrackingMouseSelection = true
        refreshCaretPresentation(initial.caretPresentation, preservingViewport: initial.viewportAnchor)
        isTrackingMouseSelection = false
        initial.clickCount = event.clickCount
        initial.timestamp = event.timestamp
        mouseSelectionPresentation = initial
        return true
    }

    private func refreshCaretPresentation(_ presentation: CaretPresentation, preservingViewport anchor: ViewportAnchor) {
        let preservesEditCaret = explicitSourceSelection != nil
        let sourceSelection = sourceSelectedRanges
        fragmentContext.caret = presentation.caret
        let previousAnchor = anchoredParagraph
        rebuildDisplayMap(caretPresentation: presentation)
        restoreAnchorShift(previous: previousAnchor)
        applyCaretAnchorShift(at: presentation.caret)
        setSourceSelectedRanges(sourceSelection, preservingEditCaret: preservesEditCaret)
        restoreViewport(to: anchor)
        gutterRail?.needsDisplay = true
    }


    private func applyCaretAnchorShift(at caret: Int?) {
        guard effectivePolicy.revealsAtCaret, let caret,
              let storage = textStorage, storage.length > 0 else { return }
        let paragraph = paragraphIndex.paragraphRange(containing: caret)
        let revealed = MarkerPolicy.revealedMarkerRanges(
            document: parsedDocument, policy: effectivePolicy, caret: caret, selections: [])
            .filter { $0.upperBound <= caret && $0.location >= paragraph.location }
        guard !revealed.isEmpty else { return }

        var shift: CGFloat = 0
        for range in revealed {
            guard let clamped = clampToStorage(range) else { continue }
            shift += storage.attributedSubstring(from: clamped).size().width
        }
        guard shift > 0.5 else { return }
        shift = min(shift, RenderMetrics.revealSlack)

        guard let base = storage.attribute(.paragraphStyle, at: paragraph.location, effectiveRange: nil)
                as? NSParagraphStyle,
              let adjusted = base.mutableCopy() as? NSMutableParagraphStyle else { return }
        adjusted.firstLineHeadIndent = base.firstLineHeadIndent - shift
        adjusted.headIndent = base.headIndent - shift

        storage.beginEditing()
        storage.addAttribute(.paragraphStyle, value: adjusted, range: paragraph)
        storage.endEditing()
        anchoredParagraph = paragraph
    }

    private func restoreAnchorShift(previous: NSRange?) {
        anchoredParagraph = nil
        guard let previous, let storage = textStorage, let range = clampToStorage(previous) else { return }
        engine.decorate(storage, document: parsedDocument,
                        dirty: DirtySet(ranges: [range], isWholesale: false))
        applyHiddenAttribute(displayMap.hiddenRanges(inParagraphContaining: range.location),
                             scope: range)
        applyOverlays()
    }


    /// Native origin calculation asks for the used bounds through EOF. This
    /// surface is top-aligned; above the eager-layout budget its origin is
    /// exactly its inset, independent of offscreen glyphs. Keep native origin
    /// calculation for small documents and native drawing in both cases.
    public override var textContainerOrigin: NSPoint {
        if exceedsEagerLayoutBudget {
            return NSPoint(x: textContainerInset.width, y: textContainerInset.height)
        }
        return super.textContainerOrigin
    }

    var nativeTextContainerOriginForTesting: NSPoint { super.textContainerOrigin }

    public func rect(forOffset offset: Int) -> NSRect? {
        let textKit = displayMap.textKitOffset(forSource: offset)
        guard let location = contentStorage.location(contentStorage.documentRange.location, offsetBy: textKit)
        else { return nil }
        let range = NSTextRange(location: location)
        markdownLayoutManager.ensureLayout(for: range)
        return laidOutRect(in: range)
    }

    private func laidOutRect(in range: NSTextRange) -> NSRect? {
        var found: NSRect?
        markdownLayoutManager.enumerateTextSegments(in: range, type: .standard, options: []) { _, frame, _, _ in
            found = frame
            return false
        }
        guard var rect = found else { return nil }
        let origin = textContainerOrigin
        rect.origin.x += origin.x
        rect.origin.y += origin.y
        return rect
    }

    func renderedTextContains(_ point: NSPoint, sourceRange: NSRange) -> Bool {
        guard sourceRange.length > 0,
              let clamped = clampToStorage(sourceRange) else { return false }
        let textKitRange = displayMap.textKitRange(forSource: clamped)
        guard textKitRange.length > 0 else { return false }
        let origin = contentStorage.documentRange.location
        guard let start = contentStorage.location(origin, offsetBy: textKitRange.location),
              let end = contentStorage.location(origin, offsetBy: textKitRange.upperBound),
              let range = NSTextRange(location: start, end: end) else { return false }

        markdownLayoutManager.ensureLayout(for: range)
        let pointInTextContainer = NSPoint(
            x: point.x - textContainerOrigin.x,
            y: point.y - textContainerOrigin.y
        )
        guard let fragment = markdownLayoutManager.textLayoutFragment(for: pointInTextContainer) else {
            return false
        }
        let fragmentFrame = fragment.layoutFragmentFrame
        let fragmentStart = contentStorage.offset(
            from: contentStorage.documentRange.location, to: fragment.rangeInElement.location)
        let localStart = max(0, textKitRange.location - fragmentStart)
        let localEnd = max(localStart, textKitRange.upperBound - fragmentStart)
        let localRange = NSRange(location: localStart, length: localEnd - localStart)
        for line in fragment.textLineFragments {
            let intersection = NSIntersectionRange(line.characterRange, localRange)
            guard intersection.length > 0 else { continue }
            let lineBounds = line.typographicBounds
            let lineOrigin = CGPoint(
                x: fragmentFrame.minX + lineBounds.minX,
                y: fragmentFrame.minY + lineBounds.minY
            )
            let text = line.attributedString.string as NSString
            func visibleBoundary(_ offset: Int) -> Int {
                var index = offset
                let end = min(line.characterRange.upperBound, text.length)
                while index < end, text.character(at: index) == 0x2060 {
                    let textKitOffset = fragmentStart + index
                    let source = displayMap.sourceOffset(forTextKit: textKitOffset)
                    let next = displayMap.textKitOffset(forSource: source) - fragmentStart
                    index = max(index + 1, min(end, next))
                }
                return index - line.characterRange.location
            }
            let startIndex = visibleBoundary(intersection.location)
            let endIndex = visibleBoundary(intersection.upperBound)
            let startPoint = line.locationForCharacter(at: startIndex)
            let endPoint = line.locationForCharacter(at: endIndex)
            let minX = lineOrigin.x + min(startPoint.x, endPoint.x)
            let maxX = lineOrigin.x + max(startPoint.x, endPoint.x)
            let minY = lineOrigin.y
            let maxY = lineOrigin.y + lineBounds.height
            if pointInTextContainer.x >= minX,
               pointInTextContainer.x <= maxX,
               pointInTextContainer.y >= minY,
               pointInTextContainer.y <= maxY {
                return true
            }
        }
        return false
    }

    public var topVisibleOffset: Int {
        let visible = enclosingScrollView?.documentVisibleRect ?? visibleRect
        let origin = textContainerOrigin
        let sampleY = max(0, visible.minY - origin.y) + 1
        let viewport = NSRect(
            x: 0,
            y: max(0, sampleY - 1),
            width: max(1, visible.width),
            height: max(1, visible.height)
        )
        markdownLayoutManager.ensureLayout(for: viewport)
        if let fragment = markdownLayoutManager.textLayoutFragment(
            for: NSPoint(x: 1, y: sampleY)
        ) {
            let textKitOffset = markdownLayoutManager.offset(
                from: markdownLayoutManager.documentRange.location,
                to: fragment.rangeInElement.location
            )
            return displayMap.sourceOffset(forTextKit: textKitOffset)
        }

        let sampleViewY = max(visible.minY, origin.y) + 1
        return sourceOffset(at: NSPoint(x: origin.x + 1, y: sampleViewY))
    }

    /// One-based source position for status UI. The paragraph index is rebuilt
    /// with each edit, so this stays O(log lines) and allocation-free instead
    /// of copying and splitting the whole prefix on every keystroke.
    public func sourcePosition(at offset: Int) -> (line: Int, column: Int) {
        let clamped = min(max(0, offset), paragraphIndex.length)
        let index = paragraphIndex.index(containing: clamped)
        return (
            line: index + 1,
            column: clamped - paragraphIndex.starts[index] + 1
        )
    }

    private var scrollSpring = Motion.SpringScalar(perceptualDuration: Motion.springDeliberate)
    private var scrollSpringIsActive = false
    private weak var scrollSpringClip: NSClipView?
    private var pendingScrollY: CGFloat?
    private var pendingMotionInvalidation: NSRect?

    func interruptAnimatedScroll() {
        guard scrollSpringIsActive else { return }
        scrollSpringIsActive = false
        scrollSpringClip = nil
        pendingScrollY = nil
        if let clip = enclosingScrollView?.contentView {
            scrollSpring.snap(to: clip.bounds.origin.y)
        }
    }

    func startAnimatedScroll(to y: CGFloat, in clip: NSClipView) {
        let distance = abs(y - clip.bounds.origin.y)
        if !scrollSpringIsActive { scrollSpring.snap(to: clip.bounds.origin.y) }
        scrollSpring.retune(perceptualDuration: Motion.scrollDuration(for: distance))
        scrollSpring.target(y)
        scrollSpringClip = clip
        scrollSpringIsActive = true
        armMotionDriver()
    }

    var canDriveMotion: Bool {
        guard let window else { return false }
        return window.isVisible && window.screen != nil
    }

    func armMotionDriver() {
        if let motionDriver {
            motionDriver.arm()
            return
        }
        let driver = Motion.SpringDriver(
            view: self,
            advance: { [weak self] dt in self?.documentMotionTick(dt: dt) ?? false },
            apply: { [weak self] in self?.documentMotionApply() }
        )
        motionDriver = driver
        driver.arm()
    }

    func parkMotionDriver() {
        motionDriver?.park()
        scrollSpringIsActive = false
        scrollSpringClip = nil
        pendingScrollY = nil
    }

    func documentMotionTick(dt: CGFloat) -> Bool {
        var moving = false

        let now = CFAbsoluteTimeGetCurrent()
        let live = fragmentContext.checkboxPulses.filter {
            now - $0.started < CheckboxPulse.duration
        }
        if !live.isEmpty {
            pendingMotionInvalidation = pulseInvalidationRect(for: live.map(\.sourceRange))
            moving = true
        }

        if scrollSpringIsActive {
            guard let clip = scrollSpringClip ?? enclosingScrollView?.contentView else {
                scrollSpringIsActive = false
                return moving
            }
            var alive = scrollSpring.advance(dt: dt)
            let maxY = max(0, (clip.documentView?.frame.maxY ?? 0) - clip.bounds.height)
            var y = scrollSpring.value
            if y < 0 || y > maxY {
                y = min(maxY, max(0, y))
                scrollSpring.snap(to: y)
                alive = false
            }
            pendingScrollY = y
            scrollSpringIsActive = alive
            moving = moving || alive
        }
        return moving
    }

    func documentMotionApply() {
        if let y = pendingScrollY {
            pendingScrollY = nil
            if let clip = scrollSpringClip ?? enclosingScrollView?.contentView {
                clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: y))
                enclosingScrollView?.reflectScrolledClipView(clip)
                synchronizeVisibleLayout()
            }
        }
        if let rect = pendingMotionInvalidation {
            pendingMotionInvalidation = nil
            setNeedsDisplay(rect)
        }
    }

    public override func scrollWheel(with event: NSEvent) {
        mouseSelectionPresentation = nil
        interruptAnimatedScroll()
        if markdownDelegate?.markdownTextView(self, shouldClaimScrollGesture: event) == true {
            return
        }
        super.scrollWheel(with: event)
    }

    /// A live resize reflows the document under the viewport, so the y a trip
    /// was aiming at stops meaning what it meant when it was chosen.  Ground
    /// the trip rather than fly it to a stale destination.
    public override func viewWillStartLiveResize() {
        super.viewWillStartLiveResize()
        interruptAnimatedScroll()
    }

    public override func magnify(with event: NSEvent) {
        interruptAnimatedScroll()
        if event.phase == .began { textMagnificationAccumulator = 0 }
        textMagnificationAccumulator += event.magnification
        let stepThreshold: CGFloat = 0.075
        let steps = Int(textMagnificationAccumulator / stepThreshold)
        if steps != 0 {
            markdownDelegate?.markdownTextView(self, didRequestTextSizeSteps: steps)
            textMagnificationAccumulator -= CGFloat(steps) * stepThreshold
        }
        if event.phase == .ended || event.phase == .cancelled {
            textMagnificationAccumulator = 0
        }
    }

    public override func smartMagnify(with event: NSEvent) {
        interruptAnimatedScroll()
        markdownDelegate?.markdownTextViewDidRequestSmartTextZoom(self)
    }

    public override func swipe(with event: NSEvent) {
        interruptAnimatedScroll()
        super.swipe(with: event)
    }

    public func scroll(toOffset offset: Int, position: ScrollPosition, animated: Bool) {
        if elision.isElided(offset) {
            unfoldHeadingsContaining([NSRange(location: offset, length: 1)])
        }
        guard let rect = rect(forOffset: offset) else { return }
        guard let scrollView = enclosingScrollView else { scrollToVisible(rect); return }
        let clip = scrollView.contentView
        let height = clip.bounds.height
        let targetRect = clip.convert(rect, from: self)

        var y: CGFloat
        switch position {
        case .top: y = targetRect.minY - RenderMetrics.verticalInset
        case .center: y = targetRect.midY - height / 2
        case .visible:
            if clip.bounds.intersects(targetRect) {
                return
            }
            y = targetRect.minY - height / 3
        }
        pendingResizeAnchor = nil
        pendingResizeViewportY = nil
        viewportRepairGeneration &+= 1
        y = max(0, min(y, max(0, frame.maxY - height)))
        if pendingResizeRequest != nil {
            let documentTarget = convert(NSPoint(x: 0, y: y), from: clip)
            pendingResizeAnchor = ViewportAnchor(offset: offset, gap: documentTarget.y - rect.minY)
        }
        let target = CGPoint(x: clip.bounds.origin.x, y: y)
        let distance = abs(y - clip.bounds.origin.y)

        if animated, !styleSheet.reduceMotion, distance > 0.5, canDriveMotion {
            startAnimatedScroll(to: y, in: clip)
        } else {
            interruptAnimatedScroll()
            clip.scroll(to: target)
            scrollView.reflectScrolledClipView(clip)
            synchronizeVisibleLayout()
        }
    }


    private func drawHoveredLinkUnderline(in dirtyRect: NSRect) {
        guard textStorage != nil,
              let range = hoveredLinkRange,
              let clamped = clampToStorage(range), clamped.length > 0 else { return }
        let textKitRange = displayMap.textKitRange(forSource: clamped)
        guard textKitRange.length > 0 else { return }
        let origin = contentStorage.documentRange.location
        guard let start = contentStorage.location(origin, offsetBy: textKitRange.location),
              let end = contentStorage.location(origin, offsetBy: textKitRange.upperBound),
              let textRange = NSTextRange(location: start, end: end) else { return }
        markdownLayoutManager.ensureLayout(for: textRange)

        let path = NSBezierPath()
        path.lineWidth = 1
        markdownLayoutManager.enumerateTextSegments(in: textRange, type: .standard, options: []) {
            _, segmentRect, _, _ in
            let origin = self.textContainerOrigin
            let y = segmentRect.minY + origin.y - 1.5
            path.move(to: NSPoint(x: segmentRect.minX + origin.x, y: y))
            path.line(to: NSPoint(x: segmentRect.maxX + origin.x, y: y))
            return true
        }
        guard path.elementCount > 0 else { return }
        styleSheet.link.setStroke()
        path.stroke()
    }

    func drawPageBackground(in rect: NSRect) {
        drawScopedSourceBackground(in: rect)
        drawDeletedChangeMarks(in: rect)
        drawObjectChangeMarks(in: rect)
    }

    func drawForeground(in rect: NSRect) {
        drawHoveredLinkUnderline(in: rect)
        drawDropInsertionCaret(in: rect)
        drawHoveredCodeControls(in: rect)
    }

    private func applyInvisibles(scopes: [NSRange]? = nil) {
        guard let storage = textStorage else { return }
        if !configuration.showInvisibles {
            guard invisiblesApplied, storage.length > 0 else { return }
            storage.removeAttribute(.drInvisible, range: NSRange(location: 0, length: storage.length))
            invisiblesApplied = false
            return
        }
        guard storage.length > 0 else { return }
        let ranges: [NSRange]
        if let scopes, !scopes.isEmpty {
            ranges = scopes
        } else {
            ranges = [NSRange(location: 0, length: storage.length)]
        }
        storage.beginEditing()
        for range in ranges {
            storage.removeAttribute(.drInvisible, range: range)
            let text = storage.string as NSString
            let end = min(range.upperBound, text.length)
            var offset = max(0, range.location)
            while offset < end {
                let value = text.character(at: offset)
                if value == 0x20 || value == 0x09 {
                    storage.addAttribute(.drInvisible, value: true, range: NSRange(location: offset, length: 1))
                }
                offset += 1
            }
        }
        storage.endEditing()
        invisiblesApplied = true
    }

    private func drawScopedSourceBackground(in dirtyRect: NSRect) {
        guard case .scoped = sourceFocus, let band = sourceFocusBandRect,
              band.intersects(dirtyRect) else { return }

        styleSheet.surface.setFill()
        NSBezierPath(roundedRect: band, xRadius: 6, yRadius: 6).fill()
        styleSheet.rule.setStroke()
        let rule = NSBezierPath()
        rule.move(to: NSPoint(x: band.minX, y: band.minY + 24))
        rule.line(to: NSPoint(x: band.maxX, y: band.minY + 24))
        rule.lineWidth = 1
        rule.stroke()

        let labelAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium),
            .foregroundColor: styleSheet.textSecondary,
        ]
        NSAttributedString(string: "Markdown", attributes: labelAttributes)
            .draw(at: NSPoint(x: band.minX + 8, y: band.minY + 5))
        let done = NSAttributedString(string: "Done", attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium),
            .foregroundColor: styleSheet.accent,
        ])
        let size = done.size()
        done.draw(at: NSPoint(x: band.maxX - size.width - 8, y: band.minY + 5))
    }

    var sourceFocusBandRect: NSRect? {
        guard let range = sourceFocus.range,
              let start = rect(forOffset: range.location),
              let end = rect(forOffset: max(range.location, range.upperBound - 1)) else { return nil }
        let horizontalInset: CGFloat = 8
        let x = max(0, textContainerOrigin.x - horizontalInset)
        return NSRect(
            x: x,
            y: max(0, start.minY - 28),
            width: min(
                max(0, bounds.width - x),
                columnWidth + horizontalInset * 2
            ),
            height: max(styleSheet.lineHeight + 36, end.maxY - start.minY + 40)
        )
    }

    var sourceFocusDoneRect: NSRect? {
        guard let band = sourceFocusBandRect else { return nil }
        return NSRect(x: band.maxX - 56, y: band.minY, width: 56, height: 24)
    }

    var columnWidth: CGFloat { styleSheet.measureWidth + RenderMetrics.codeBleed }

    private func applyMeasure() {
        textContainer?.size = CGSize(width: columnWidth, height: CGFloat.greatestFiniteMagnitude)
        fragmentContext.contentWidth = columnWidth
        minSize = NSSize(width: columnWidth, height: 0)
        maxSize = NSSize(width: columnWidth + RenderMetrics.revealSlack * 2,
                         height: CGFloat.greatestFiniteMagnitude)
        backgroundColor = styleSheet.background
        insertionPointColor = mode.policy.showsInsertionPoint ? styleSheet.accent : styleSheet.text
        selectedTextAttributes = [
            .backgroundColor: styleSheet.selection,
            .foregroundColor: styleSheet.selectionText,
        ]
    }

    func applyResponsiveMeasure(_ width: CGFloat) {
        guard width > 100 else { return }
        let previousWidth = textContainer?.size.width ?? 0
        let anchor = captureViewportAnchor()
        textContainer?.size = CGSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        fragmentContext.contentWidth = width
        minSize = NSSize(width: width, height: 0)
        maxSize = NSSize(width: width + RenderMetrics.revealSlack * 2,
                         height: CGFloat.greatestFiniteMagnitude)
        if abs(previousWidth - width) > 0.5 {
            refreshInlineImages()
            invalidateAllFragments()
            requestContentResize(.viewport, anchor: anchor)
        }
    }

    private func applyModeChrome() {
        isEditable = mode.policy.showsInsertionPoint
        updateDragTypeRegistration()
        isSelectable = true
        insertionPointColor = mode.policy.showsInsertionPoint ? styleSheet.accent : styleSheet.text
        typingAttributes = [
            .font: mode == .source ? styleSheet.monoFont() : styleSheet.bodyFont(),
            .foregroundColor: styleSheet.text,
        ]
        refreshSourceAccessibility()
    }

    private func applyTypographicSubstitution() {
        let enabled = configuration.typographicSubstitution
        isAutomaticQuoteSubstitutionEnabled = enabled
        isAutomaticDashSubstitutionEnabled = enabled
    }

    private func refreshSourceAccessibility() {
        if sourceFocus == .none {
            setAccessibilityLabel("Document editor")
            setAccessibilityHelp("Rendered Markdown document. Move the caret to edit in place.")
        } else {
            setAccessibilityLabel("Markdown source editor")
            setAccessibilityHelp("Raw Markdown is visible. Press Escape or choose Done to return to the document.")
        }
    }

    func invalidateAllFragments() {
        invalidateFragments(in: nil)
    }

    func invalidateFragments(in sourceRange: NSRange?, includingRendering: Bool = false) {
        lastFragmentInvalidationRangeForTesting = sourceRange
        guard let sourceRange else {
            if includingRendering {
                markdownLayoutManager.invalidateRenderingAttributes(for: markdownLayoutManager.documentRange)
            }
            markdownLayoutManager.invalidateLayout(for: markdownLayoutManager.documentRange)
            needsDisplay = true
            gutterRail?.needsDisplay = true
            return
        }
        guard sourceRange.length > 0 else { return }
        let textKit = displayMap.textKitRange(forSource: sourceRange)
        let origin = contentStorage.documentRange.location
        guard let start = contentStorage.location(origin, offsetBy: textKit.location),
              let end = contentStorage.location(origin, offsetBy: textKit.upperBound),
              let range = NSTextRange(location: start, end: end) else {
            if includingRendering {
                markdownLayoutManager.invalidateRenderingAttributes(for: markdownLayoutManager.documentRange)
            }
            markdownLayoutManager.invalidateLayout(for: markdownLayoutManager.documentRange)
            needsDisplay = true
            return
        }
        if includingRendering { markdownLayoutManager.invalidateRenderingAttributes(for: range) }
        markdownLayoutManager.invalidateLayout(for: range)
        needsDisplay = true
        gutterRail?.needsDisplay = true
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        motionDriver?.viewDidMoveToWindow(window: window)
        installHoverTracking()
        if window == nil {
            mouseSelectionPresentation = nil
            interruptAnimatedScroll()
        }
        if let scrollObserver {
            NotificationCenter.default.removeObserver(scrollObserver)
            self.scrollObserver = nil
        }
        if let resignKeyObserver {
            NotificationCenter.default.removeObserver(resignKeyObserver)
            self.resignKeyObserver = nil
        }
        if let window {
            resignKeyObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification,
                object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.clearHoverState() }
            }
        }
        if let scrollView = enclosingScrollView {
            scrollView.contentView.postsBoundsChangedNotifications = true
            scrollObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: scrollView.contentView, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if let event = NSApp.currentEvent,
                       [.scrollWheel, .keyDown, .leftMouseDown, .leftMouseDragged]
                        .contains(event.type) {
                        self.viewportRepairGeneration &+= 1
                    }
                    self.scrollCoalesceGeneration &+= 1
                    let generation = self.scrollCoalesceGeneration
                    let existing = self.scrollCoalesceWorkItem
                    self.scrollCoalesceWorkItem = DispatchWorkItem { [weak self] in
                        guard let self, self.scrollCoalesceGeneration == generation else { return }
                        self.scrollCoalesceWorkItem = nil
                        let anchor = self.laidOutViewportAnchor()
                        self.markdownDelegate?.markdownTextViewDidScroll(self)
                        self.handleScroll()
                        self.synchronizeVisibleLayout()
                        if let anchor { self.restoreViewport(to: anchor) }
                    }
                    existing?.cancel()
                    if let item = self.scrollCoalesceWorkItem {
                        DispatchQueue.main.async(execute: item)
                    }
                    self.gutterRail?.needsDisplay = true
                }
            }
        }
    }

    private func handleScroll() {
        guard let scrollView = enclosingScrollView else { return }
        let viewportHeight = scrollView.contentView.bounds.height
        let visibleMaxY = scrollView.documentVisibleRect.maxY
        let repairSlack = max(24, viewportHeight * 0.15)
        let pinnedToBottom = visibleMaxY >= frame.height - repairSlack
        if pendingShrinkRepair, !pinnedToBottom {
            pendingShrinkRepair = false
            pendingShrinkRepairWorkItem?.cancel()
            pendingShrinkRepairWorkItem = nil
            requestContentResize(.scrollRepair)
            return
        }
        guard resizeNeedsRepair, pinnedToBottom else { return }
        requestContentResize(.scrollRepair)
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        installHoverTracking()
    }

    private func installHoverTracking() {
        refreshTrackingArea(
            &hoverTracking,
            options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate,
                      .activeInKeyWindow, .inVisibleRect]
        )
    }
}
