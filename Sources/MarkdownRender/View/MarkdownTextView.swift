import AppKit
import MarkdownCore

/// Accessibility geometry is demand-driven. Resolving every rendered object's
/// frame during each parse commit forces TextKit to lay out the entire document
/// on the typing path, even though VoiceOver may never query those objects.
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
    case image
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
            .semantic: 0, .image: 1, .scrollRepair: 2, .lineCount: 3, .viewport: 4, .immediate: 5,
        ]
        return rank[next, default: 0] >= rank[current, default: 0] ? next : current
    }

    static func idleDelay(for request: ContentResizeRequest) -> TimeInterval {
        switch request {
        case .semantic, .image: return semanticIdleDelay
        case .lineCount, .scrollRepair: return lineCountIdleDelay
        case .viewport, .immediate: return 0
        }
    }
}

struct CaretRevealedObject: Equatable {
    let kind: FragmentKind
    let range: NSRange

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.kind == rhs.kind && lhs.range.location == rhs.range.location
    }

    func keepsReveal(for selection: NSRange) -> Bool {
        selection.length == 0
            ? selection.location > range.location && selection.location < range.upperBound
            : selection.location >= range.location && selection.upperBound <= range.upperBound
    }
}

public final class MarkdownTextView: NSTextView {

    public weak var markdownDelegate: MarkdownTextViewDelegate?

    public var canEditFrontMatter: Bool {
        markdownDelegate?.markdownTextViewCanEditFrontMatter(self) ?? false
    }
    private var textMagnificationAccumulator: CGFloat = 0

    public var keyEventHandler: ((NSEvent) -> Bool)?

    public private(set) var parsedDocument: ParsedDocument = .empty
    private(set) var firstUnparsedSourceEdit: Int? = 0
    private var pendingPresentationRefresh = false

    public var mode: RenderMode = .live {
        didSet {
            guard mode != oldValue else { return }
            if mode == .source { parkHiddenAnimations() }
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
            // TextKit can make a late caret-visible correction after the mode
            // setter returns. Repair once after that correction and once after
            // the deferred viewport resize settles; otherwise a font/measure
            // change can leave the reader a line-width below the captured
            // source anchor even though the immediate restore was correct.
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
            if configuration.keepTablesRendered, !oldValue.keepTablesRendered {
                fragmentContext.caretRevealedObject = nil
            }
            applyTypographicSubstitution()
            let invisiblesOnly = configuration.showInvisibles != oldValue.showInvisibles
                && configuration.revealPolicy == oldValue.revealPolicy
                && configuration.typographicSubstitution == oldValue.typographicSubstitution
                && configuration.typewriterScrolling == oldValue.typewriterScrolling
                && configuration.reflowHardWrappedParagraphs == oldValue.reflowHardWrappedParagraphs
                && configuration.preserveSoftLineBreaks == oldValue.preserveSoftLineBreaks
                && configuration.keepTablesRendered == oldValue.keepTablesRendered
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
            restoreViewport(to: anchor)
        }
    }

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
            requestContentResize(.viewport, anchor: captureViewportAnchor())
        }
    }

    public var searchHits: [NSRange] {
        get { searchHighlightRanges }
        set { setSearchHits(newValue, revealingMatches: true) }
    }
    private var searchHighlightRanges: [NSRange] = []
    private var searchHitsRevealContent = false

    public func setSearchHits(_ hits: [NSRange], revealingMatches: Bool) {
        let reveal = revealingMatches && !hits.isEmpty
        if hits == searchHighlightRanges, !reveal || searchHitsRevealContent {
            if reveal { unfoldHeadingsContaining(hits) }
            return
        }
        let previous = overlayRanges
        searchHighlightRanges = hits
        searchHitsRevealContent = reveal
        overlayRanges = hits
        if revealingMatches {
            unfoldHeadingsContaining(hits)
            if zoomLevel != .everything || !foldedHeadingSlugs.isEmpty {
                refreshElision()
            }
        }
        reapplyOverlays(invalidating: previous + hits, invalidateFragments: false)
    }

    public var currentSearchHit: NSRange? {
        didSet {
            guard currentSearchHit != oldValue else { return }
            reapplyOverlays(invalidating: [oldValue, currentSearchHit].compactMap { $0 }, invalidateFragments: false)
        }
    }

    public var speechHighlight: NSRange? {
        didSet {
            guard speechHighlight != oldValue else { return }
            reapplyOverlays(invalidating: [oldValue, speechHighlight].compactMap { $0 })
        }
    }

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

    public var changeMarks: [ChangeMark] = [] {
        didSet {
            let invalidated = oldValue.map(\.range) + changeMarks.map(\.range)
            reapplyOverlays(invalidating: invalidated)
            gutterRail?.needsDisplay = true
        }
    }

    public var documentURL: URL? {
        didSet {
            if documentURL != oldValue {
                discardImagePlayback()
                remoteImageLoader = nil
            }
            fragmentContext.documentURL = documentURL
            inlineImages.documentURL = documentURL
            invalidateAllFragments()
        }
    }

    public var localAssetAuthorizer: ((URL) -> Bool)? {
        didSet {
            fragmentContext.localAssetAuthorizer = localAssetAuthorizer
            inlineImages.localAssetAuthorizer = localAssetAuthorizer
            discardBlockedImagePlayback()
            invalidateAllFragments()
        }
    }

    public var allowsAnimatedImages = true {
        didSet {
            guard allowsAnimatedImages != oldValue else { return }
            if !allowsAnimatedImages { discardImagePlayback() }
            refreshInlineImages()
        }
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
        let anchor = inFlightScrollDestinationAnchor() ?? captureViewportAnchor()
        contentStorage.performEditingTransaction {
            contentStorage.invalidateElements(in: payload.sourceRange)
            textStorage?.edited(.editedAttributes, range: payload.sourceRange, changeInLength: 0)
        }
        invalidateFragments(in: payload.sourceRange, includingRendering: true)
        requestContentResize(.image, anchor: anchor, preservingReadingPosition: true)
    }

    private var installedRemoteImageLoader: RemoteImageLoading?
    public var remoteImageLoader: RemoteImageLoading? {
        get { installedRemoteImageLoader }
        set {
            guard newValue !== installedRemoteImageLoader else { return }
            discardImagePlayback(where: \.isRemote)
            installedRemoteImageLoader = newValue
            fragmentContext.remoteImageLoader = newValue
            inlineImages.remoteImageLoader = newValue
            engine.loadsRemoteImages = newValue != nil
            refreshInlineImages()
        }
    }
    private let inlineImages = InlineImageContext()
    private var animationOverlays: [ImagePlaybackAnchor: AnimatedImagePlaybackView] = [:]
    private var imagePlaybackIntent: Set<ImagePlaybackAnchor> = []
    private var imagePresentationGeneration = 0
    private var inlineRefreshWorkItem: DispatchWorkItem?
    private var pendingResponsiveAnchor: ViewportAnchor?
    /// Set when keyboard or pointer input moves the camera while a responsive
    /// rebuild is pending. The flush then keeps the reader's new position
    /// instead of the held anchor. Scrolling, navigation and edits re-target
    /// or retire the anchor themselves; comparing clip positions instead read
    /// a point of layout settling as the reader scrolling.
    private var pendingResponsiveReaderMoved = false
    private var responsiveMeasureWorkItem: DispatchWorkItem?
    var responsiveMeasurePendingForTesting: Bool { responsiveMeasureWorkItem != nil }

    nonisolated func showAnimation(_ image: NSImage, animation: AnimatedImageSource, anchor: ImagePlaybackAnchor, containerRect: CGRect, background: NSColor? = nil, cornerRadius: CGFloat = 0) {
        let generation = MainActor.assumeIsolated { self.imagePresentationGeneration }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.imagePresentationGeneration == generation,
                  self.firstUnparsedSourceEdit == nil, self.allowsAnimatedImages,
                  self.rendersAnimation(at: anchor),
                  self.animationOverlays[anchor] != nil || anchor.exists(in: self.parsedDocument) else { return }
            let rect = containerRect.offsetBy(dx: self.textContainerOrigin.x, dy: self.textContainerOrigin.y)
            guard rect.intersects(self.visibleRect) else { return }
            self.placeAnimation(image, animation: animation, anchor: anchor, rect: rect, background: background ?? self.styleSheet.background, cornerRadius: cornerRadius)
        }
    }

    private func placeAnimation(_ image: NSImage, animation: AnimatedImageSource, anchor: ImagePlaybackAnchor, rect: CGRect, background: NSColor, cornerRadius: CGFloat) {
        if let view = animationOverlays[anchor], view.animation === animation {
            if view.frame != rect { view.frame = rect }
            view.layer?.backgroundColor = background.cgColor
            view.layer?.cornerRadius = cornerRadius
            view.updateRunning()
            return
        }
        let previousView = animationOverlays[anchor]
        let previousIntent = imagePlaybackIntent.remove(anchor) != nil
        let shouldPlay = previousView?.wantsPlayback ?? previousIntent
        previousView?.removeFromSuperview()
        let view = AnimatedImagePlaybackView(image: image, animation: animation, background: background)
        view.frame = rect
        view.layer?.cornerRadius = cornerRadius
        view.layer?.masksToBounds = true
        addSubview(view)
        animationOverlays[anchor] = view
        view.playButton.setAccessibilityParent(self)
        if shouldPlay { view.togglePlayback() }
        publishFragmentAccessibility()
    }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        for case let image as AnimatedImagePlaybackView in subviews.reversed() {
            if let button = image.hitTest(local) { return button }
        }
        return super.hitTest(point)
    }

    private func rendersAnimation(at anchor: ImagePlaybackAnchor) -> Bool {
        guard mode != .source, !fragmentContext.isSourceFocused(anchor.range),
              !fragmentContext.elision.isElided(anchor.range.location) else { return false }
        guard mode == .live, let revealed = fragmentContext.caretRevealedObject,
              revealed.kind == .image else { return true }
        return NSIntersectionRange(revealed.range, anchor.range).length == 0
    }

    private func parkHiddenAnimations() {
        parkAnimations { anchor, _ in !rendersAnimation(at: anchor) }
    }

    private func parkAnimations(where shouldPark: (ImagePlaybackAnchor, AnimatedImagePlaybackView) -> Bool) {
        let parked = animationOverlays.filter { shouldPark($0.key, $0.value) }
        for (anchor, view) in parked {
            if view.wantsPlayback { imagePlaybackIntent.insert(anchor) }
            view.removeFromSuperview()
            animationOverlays.removeValue(forKey: anchor)
        }
        if !parked.isEmpty { publishFragmentAccessibility() }
    }

    private func discardImagePlayback(where shouldDiscard: (ImagePlaybackAnchor) -> Bool = { _ in true }) {
        imagePresentationGeneration &+= 1
        imagePlaybackIntent = imagePlaybackIntent.filter { !shouldDiscard($0) }
        let discarded = animationOverlays.keys.filter(shouldDiscard)
        for anchor in discarded {
            animationOverlays.removeValue(forKey: anchor)?.removeFromSuperview()
        }
        if !discarded.isEmpty { publishFragmentAccessibility() }
    }

    private func discardBlockedImagePlayback() {
        discardImagePlayback { anchor in
            guard !anchor.isRemote else { return false }
            let source = anchor.source.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let request = LocalAssetPolicy.request(raw: source, documentURL: documentURL) else { return true }
            return !LocalAssetPolicy.allows(request, authorizer: localAssetAuthorizer)
        }
    }

    private func projectImagePlayback(across edit: NSRange, delta: Int) {
        guard !animationOverlays.isEmpty || !imagePlaybackIntent.isEmpty else { return }
        imagePlaybackIntent = Set(imagePlaybackIntent.compactMap { $0.surviving(edit, delta: delta) })
        var survivors: [ImagePlaybackAnchor: AnimatedImagePlaybackView] = [:]
        for (anchor, view) in animationOverlays {
            if let moved = anchor.surviving(edit, delta: delta) {
                survivors[moved] = view
            } else {
                view.removeFromSuperview()
            }
        }
        let removed = survivors.count != animationOverlays.count
        animationOverlays = survivors
        if removed { publishFragmentAccessibility() }
    }

    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        parkAnimations { _, view in !view.frame.intersects(visibleRect) }
        guard mode != .source, let viewport = markdownLayoutManager.textViewportLayoutController.viewportRange else { return }
        let textKitVisible = NSRange(
            location: contentStorage.offset(from: contentStorage.documentRange.location, to: viewport.location),
            length: contentStorage.offset(from: viewport.location, to: viewport.endLocation))
        let visible = displayMap.sourceRange(forTextKit: textKitVisible)
        for item in inlineImages.animatedItems where visible.contains(offset: item.anchor.range.location) {
            guard let animation = item.image.animatedSource,
                  let location = contentStorage.location(contentStorage.documentRange.location, offsetBy: displayMap.textKitOffset(forSource: item.anchor.range.location)),
                  let fragment = markdownLayoutManager.textLayoutFragment(for: location) else { continue }
            let attachment = fragment.frameForTextAttachment(at: location)
            guard attachment.width > 0, attachment.height > 0 else { continue }
            showAnimation(item.image, animation: animation, anchor: item.anchor,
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
        inlineRefreshWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.inlineRefreshWorkItem = nil
            self.refreshInlineImages()
        }
        inlineRefreshWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: workItem)
    }

    public func refreshLocalAssets() {
        discardBlockedImagePlayback()
        refreshInlineImages()
        invalidateAllFragments()
        needsDisplay = true
    }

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
    private var uncommittedEditLocation: Int?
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
    private var resizeGeneration: UInt = 0
    private var viewportRepairGeneration: UInt = 0
    private var navigationGeneration: UInt = 0
    private var pendingResizeAnchor: ViewportAnchor?
    private var modeSwitchAnchor: (anchor: ViewportAnchor, clipY: CGFloat)?
    private var pendingResizeViewportY: CGFloat?
    private var nextDocumentUpdateViewportY: CGFloat?
    private var undoRedoViewport: (anchor: ViewportAnchor, needsProjection: Bool)?
    private var resizeNeedsRepair = false
    private var appliedSourceFocus: SourceFocus = .none
    private var pendingShrinkRepair = false
    private var pendingShrinkRepairWorkItem: DispatchWorkItem?
    private var applyingPendingShrinkRepair = false
    private var scrollCoalesceWorkItem: DispatchWorkItem?
    private var scrollCoalesceGeneration: UInt = 0
    public private(set) var userScrollGeneration: UInt = 0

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
    var previousDropSample: TimeInterval?
    var composingParagraph: NSRange?
    /// What the current input-method command, and the composition it belongs
    /// to, have changed. One command can make several storage edits.
    var isPerformingInputMethodEdit = false
    var inputMethodEdit: EditExtent?
    var compositionEdit: EditExtent?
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

    public required init?(coder: NSCoder) { nil }

    deinit {
        if let scrollObserver { NotificationCenter.default.removeObserver(scrollObserver) }
        if let resignKeyObserver { NotificationCenter.default.removeObserver(resignKeyObserver) }
        resizeWorkItem?.cancel()
        pendingShrinkRepairWorkItem?.cancel()
        responsiveMeasureWorkItem?.cancel()
        inlineRefreshWorkItem?.cancel()
        scrollCoalesceWorkItem?.cancel()
        copiedCodeFeedbackWorkItem?.cancel()
        motionDriver?.park()
    }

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
        let edited = storage.editedRange
        let delta = storage.changeInLength
        let start = edited.location
        let before = NSRange(location: start, length: edited.length - delta)
        firstUnparsedSourceEdit = min(firstUnparsedSourceEdit ?? start, start)
        if isPerformingSourceEdit || isPerformingInputMethodEdit { uncommittedEditLocation = start }
        if isPerformingInputMethodEdit {
            let extent = EditExtent(edited: edited, delta: delta, length: storage.length)
            inputMethodEdit = inputMethodEdit?.followed(by: extent) ?? extent
        } else {
            // Someone else's edit reports itself.
            compositionEdit = nil
        }
        // NSTextStorage reports the post-edit range. Only source outside its
        // original extent can still belong to an existing occurrence.
        projectImagePlayback(across: before, delta: delta)
        if let undoRedoViewport, delta != 0 {
            if start == 0, edited.length == storage.length {
                self.undoRedoViewport = nil
            } else {
                let anchor = projectViewportAnchor(undoRedoViewport.anchor, across: before, insertedLength: edited.length)
                self.undoRedoViewport = (anchor, undoRedoViewport.needsProjection || anchor.offset != undoRedoViewport.anchor.offset)
            }
        }
        modeSwitchAnchor = nil
        if let pending = pendingResponsiveAnchor {
            pendingResponsiveAnchor = projectViewportAnchor(
                pending,
                across: NSRange(location: start, length: max(0, before.length)),
                insertedLength: edited.length)
        }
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
        discardImagePlayback()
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
        fragmentContext.caretRevealedObject = source.fragmentContext.caretRevealedObject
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
        retireNavigationRepairs()
        interruptAnimatedScroll()
        resizeGeneration &+= 1
        resizeWorkItem?.cancel()
        resizeWorkItem = nil
        pendingResizeRequest = nil
        resizeNeedsRepair = false
        pendingShrinkRepairWorkItem?.cancel()
        pendingShrinkRepairWorkItem = nil
        pendingShrinkRepair = false
        responsiveMeasureWorkItem?.cancel()
        responsiveMeasureWorkItem = nil
        scrollCoalesceGeneration &+= 1
        scrollCoalesceWorkItem?.cancel()
        scrollCoalesceWorkItem = nil
        inlineRefreshWorkItem?.cancel()
        inlineRefreshWorkItem = nil
        localEditViewportAnchor = nil
        nextDocumentUpdateViewportY = nil
        undoRedoViewport = nil
        shouldFollowCaretAfterLocalEdit = false
    }

    public func prepareForSharedDocumentUpdate() {
        guard localEditViewportAnchor == nil, nextDocumentUpdateViewportY == nil else { return }
        localEditViewportAnchor = captureViewportAnchor()
    }

    public func update(
        document: ParsedDocument,
        dirty: DirtySet,
        preservingSelection: Bool = true
    ) {
        if !preservingSelection {
            discardPreviousDocumentCameraRepairs()
            discardImagePlayback()
        } else {
            discardImagePlayback { !$0.exists(in: document) }
        }
        let isInitialUpdate = updateGeneration == 0
        let preservesEditCaret = preservingSelection && !isInitialUpdate && explicitSourceSelection != nil
        // Replacing the shared NSTextStorage while opening a new document can
        // make AppKit expand the old zero-length caret to the replacement
        // range. That is a storage-loading side effect, not a user selection;
        // the controller restores the document's persisted selection after the
        // first frame has been laid out.
        let selection = !preservingSelection || isInitialUpdate
            ? [NSRange(location: 0, length: 0)]
            : sourceSelectedRanges
        let projectedUndoAnchor = undoRedoViewport.flatMap { $0.needsProjection ? $0.anchor : nil }
        let explicitViewportAnchor = localEditViewportAnchor ?? projectedUndoAnchor
        let anchor = explicitViewportAnchor ?? (preservingSelection
            ? captureViewportAnchor() : ViewportAnchor(offset: 0, gap: 0))
        localEditViewportAnchor = nil
        undoRedoViewport = nil
        let lockedViewportY = nextDocumentUpdateViewportY
        nextDocumentUpdateViewportY = nil
        if responsiveMeasureWorkItem != nil {
            pendingResponsiveAnchor = anchor
            pendingResponsiveReaderMoved = false
        }
        let followsLocalEdit = shouldFollowCaretAfterLocalEdit
        let followsCaret = followsLocalEdit && configuration.typewriterScrolling && !hasActiveComposition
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
        // Commit attributes and source/display ranges as one TextKit update.
        // Synchronizing between those steps exposes the previous presentation.
        contentStorage.performEditingTransaction {
            rebuildParagraphIndex()

            engine.decorate(
                storage, document: document, dirty: decorationDirty,
                hidden: isFullRefresh
                    ? engine.hiddenRanges(document: document, caret: nil, selections: []) : [])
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
            uncommittedEditLocation = nil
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
        // A local edit can resolve TextKit's estimated layout above the
        // viewport even when it does not add a line. Keeping the clip's raw
        // y-coordinate then shows an earlier part of the document: the camera
        // appears to jump while the frame merely grew around it. Preserve the
        // source anchor and its exact screen-space gap through both this
        // commit and its deferred height repair. Typewriter scrolling owns the
        // camera when enabled, so it remains the one local-edit exception.
        if !preservingSelection {
            restoreViewport(y: 0)
        } else if let explicitViewportAnchor {
            restoreViewport(to: explicitViewportAnchor)
        } else if let lockedViewportY {
            restoreViewport(y: lockedViewportY)
        } else if !followsCaret {
            restoreViewport(to: anchor)
        }
        if followsCaret, let caret = primarySourceCaret {
            scroll(toOffset: caret, position: .center, animated: true)
        }
        // NSTextView can issue a late make-caret-visible scroll after storage
        // observers return. Repair it, but only while this is still the newest
        // local commit; later commits and real navigation cancel the work.
        viewportRepairGeneration &+= 1
        let viewportGeneration = viewportRepairGeneration
        if explicitViewportAnchor != nil || followsLocalEdit || lockedViewportY != nil, !followsCaret {
            let repair = { [weak self] in
                guard let self,
                      self.viewportRepairGeneration == viewportGeneration else { return }
                if explicitViewportAnchor == nil, let lockedViewportY {
                    self.restoreViewport(y: lockedViewportY)
                } else {
                    self.restoreViewport(to: anchor)
                }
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

    /// TextKit exposes this view as one text area. Rendered objects also need
    /// structural children, or VoiceOver reaches only their raw Markdown
    /// source. These virtual nodes name the object while the text area keeps
    /// its normal editable range API.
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
        let buttons = animationOverlays.sorted { $0.key.range.location < $1.key.range.location }.map { $0.value.playButton }
        let children: [Any] = fragmentAccessibilityElements.map { $0 as Any } + buttons.map { $0 as Any }
        setAccessibilityChildren(children)
    }

    public func preserveViewportOnNextDocumentUpdate() {
        nextDocumentUpdateViewportY = enclosingScrollView?.contentView.bounds.origin.y
    }

    public func preserveReadingPositionOnNextUpdate(_ anchor: ViewportAnchor) {
        localEditViewportAnchor = anchor
    }

    public func restoreReadingPosition(_ anchor: ViewportAnchor) {
        retireNavigationRepairs()
        interruptAnimatedScroll()
        carryNavigationDestination(anchor)
        restoreViewport(to: anchor)
    }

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

    public func preserveViewportAcrossUndoRedo() {
        guard let viewportY = enclosingScrollView?.contentView.bounds.origin.y else { return }
        retireNavigationRepairs()
        interruptAnimatedScroll()
        localEditViewportAnchor = nil
        shouldFollowCaretAfterLocalEdit = false
        undoRedoViewport = (captureViewportAnchor(), false)
        nextDocumentUpdateViewportY = viewportY
        // A grouped undo may invoke several inverse closures. Keep the
        // renderer suspended for the whole transaction, then publish exactly
        // one parsed/display-map repair after AppKit has finished mutating the
        // shared storage.
        contentStorage.suspendCustomLayout()
    }

    /// Returns a one-shot repair for transient chrome changes. TextKit may
    /// resolve estimated geometry when first responder or window layout
    /// changes; a source anchor plus its screen-space gap survives that work,
    /// while preserving only the clip view's raw y-coordinate does not.
    public func makeViewportRepair() -> () -> Void {
        let generation = navigationGeneration
        let visible = enclosingScrollView?.documentVisibleRect ?? visibleRect
        let selectionOffset = sourceSelectedRange.location
        let anchor: ViewportAnchor
        if let selectionRect = rect(forOffset: selectionOffset),
           selectionRect.intersects(visible) {
            anchor = captureViewportAnchor(at: selectionOffset)
        } else {
            anchor = captureViewportAnchor()
        }
        return { [weak self] in
            guard let self, self.navigationGeneration == generation else { return }
            self.restoreViewport(to: anchor)
            let repairGeneration = self.viewportRepairGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self, self.viewportRepairGeneration == repairGeneration else { return }
                self.restoreViewport(to: anchor)
            }
        }
    }

    public func makeViewportRepair(at sourceOffset: Int) -> () -> Void {
        let generation = navigationGeneration
        let anchor = captureViewportAnchor(at: sourceOffset)
        return { [weak self] in
            guard let self, self.navigationGeneration == generation else { return }
            self.resizeToFitContent()
            self.restoreViewport(to: anchor)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.navigationGeneration == generation else { return }
                self.resizeToFitContent()
                self.restoreViewport(to: anchor)
            }
        }
    }

    private func contentHeightForClamping(desiredClipY: CGFloat, clipHeight: CGFloat, fallback: CGFloat) -> CGFloat {
        guard exceedsEagerLayoutBudget,
              desiredClipY > max(0, fallback - clipHeight),
              parsedDocument.length > 0,
              let endRect = rect(forOffset: parsedDocument.length - 1)
        else { return fallback }
        return max(fallback, endRect.maxY + textContainerInset.height)
    }

    private func restoreViewport(y: CGFloat) {
        guard let scrollView = enclosingScrollView else { return }
        let clip = scrollView.contentView
        // AppKit can briefly report the document view's old, undersized frame
        // while TextKit resolves a new viewport.  Clamping against that stale
        // zero-height estimate drops a reader at the top of the document.
        let fallback = max(frame.maxY, clip.bounds.maxY)
        let contentHeight = contentHeightForClamping(
            desiredClipY: y, clipHeight: clip.bounds.height, fallback: fallback)
        let maxY = max(0, contentHeight - clip.bounds.height)
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: min(max(0, y), maxY)))
        scrollView.reflectScrolledClipView(clip)
    }

    public struct ViewportAnchor: Equatable {
        public var offset: Int
        var gap: CGFloat
    }

    public func captureViewportAnchor() -> ViewportAnchor {
        laidOutViewportAnchor() ?? captureViewportAnchor(at: topVisibleOffset)
    }

    /// Snapshot the visible glyph geometry before metadata queries resolve
    /// estimated positions. Layout is resolved for the visible rect only —
    /// the same bound `topVisibleOffset` uses — never the whole document:
    /// a fragment at a freshly restored deep offset may still hold only
    /// estimated layout until TextKit visits the viewport, and sampling
    /// it first made this capture silently fall back to the paragraph
    /// start (or miss the viewport's line entirely).
    func laidOutViewportAnchor() -> ViewportAnchor? {
        let visible = enclosingScrollView?.documentVisibleRect ?? visibleRect
        let origin = textContainerOrigin
        let viewport = NSRect(
            x: max(0, visible.minX - origin.x),
            y: max(0, visible.minY - origin.y),
            width: max(1, visible.width),
            height: max(1, visible.height)
        )
        markdownLayoutManager.ensureLayout(for: viewport)
        let sampleY = max(0, visible.minY - origin.y) + 1
        guard let fragment = markdownLayoutManager.textLayoutFragment(for: NSPoint(x: 1, y: sampleY)),
              fragment.state == .layoutAvailable else { return nil }
        let fragmentStart = markdownLayoutManager.offset(
            from: markdownLayoutManager.documentRange.location,
            to: fragment.rangeInElement.location)
        for line in fragment.textLineFragments {
            let textKitOffset = fragmentStart + line.characterRange.location
            let offset = displayMap.sourceOffset(forTextKit: textKitOffset)
            let lineTextKitOffset = displayMap.textKitOffset(forSource: offset)
            guard let location = contentStorage.location(
                contentStorage.documentRange.location, offsetBy: lineTextKitOffset),
                  let rect = laidOutRect(in: NSTextRange(location: location)) else { continue }
            if rect.maxY > visible.minY {
                return ViewportAnchor(
                    offset: offset,
                    gap: visible.minY - rect.minY)
            }
        }
        return nil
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
        let fallbackHeight = max(frame.maxY, clip.bounds.maxY)
        // Anchors use document coordinates; scrolling uses clip coordinates.
        // AppKit can place the document at a fractional frame origin. Treating
        // the spaces as identical feeds that offset into every camera repair.
        let target = clip.convert(NSPoint(x: 0, y: rect.minY + anchor.gap), from: self)
        let contentHeight = contentHeightForClamping(
            desiredClipY: target.y, clipHeight: clip.bounds.height, fallback: fallbackHeight)
        let maxY = max(0, contentHeight - clip.bounds.height)
        let y = min(max(0, target.y), maxY)
        guard abs(y - clip.bounds.origin.y) > 0.5 else { return }
        interruptAnimatedScroll()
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

    /// TextKit 2 reports an **estimated** container height until layout has run,
    /// and `NSTextView` sizes its frame from that estimate.  For a document
    /// carrying fragments the estimate runs roughly three times high, which
    /// leaves most of the scroll range pointing at space no text will ever
    /// occupy: scroll into it — or restore a reading position that lands in it
    /// (§8.2) — and the window goes blank while the breadcrumb still names a
    /// perfectly sensible heading, because the *offset* is fine and only the
    /// geometry is wrong.  That failure is indistinguishable from "the renderer
    /// is broken", so it is worth resolving layout to be sure of the number.
    public func resizeToFitContent() {
        resizeToFitContent(layoutScope: .document)
    }

    public func prepareForDisplay() {
        prepareVisibleLayout()
        let visible = enclosingScrollView?.documentVisibleRect ?? visibleRect
        // `displayIfNeeded()` may leave a freshly scrolled TextKit 2 surface
        // pending when the view has not painted once at that offset yet.
        // Force this small visible rect so programmatic restores behave like
        // the first native scroll gesture.
        autoreleasepool { display(visible) }
    }

    private func prepareVisibleLayout() {
        // AppKit can mount/shrink the native document view before the host
        // establishes its column. Container width is authoritative: a narrower
        // backing view clips valid glyphs even though TextKit laid them out.
        let width = frameWidthContainingText
        if width > frame.width + 0.5 {
            setFrameSize(NSSize(width: width, height: frame.height))
        }
        autoreleasepool { synchronizeVisibleLayout() }
    }

    /// Makes TextKit's active fragment set agree with the clip view.
    ///
    /// Changing source elements and moving an `NSClipView` are both legal
    /// without a native scroll gesture. TextKit 2 may then keep the previous
    /// viewport's fragments until the next gesture, drawing old and new
    /// generations together. The source remains correct, but rows stack and a
    /// far navigation can show fragments from the camera it left. Resolve only
    /// the visible rectangle, then advance the viewport controller explicitly.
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

    /// `ensureLayout(for: documentRange)` builds — and holds — one
    /// `NSTextLayoutFragment` per paragraph, each carrying its own line
    /// fragments and attribute runs.  Measured on this project's own render
    /// path that costs roughly 25 KB a paragraph, so the ceiling is a memory
    /// budget of about 100 MB rather than a taste judgement.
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

    /// Layout only the visible viewport for semantic updates.  The usage
    /// bounds are incomplete until TextKit has visited the whole document, so
    /// this path may grow the frame but never shrinks it.  A later scroll near
    /// the estimated end upgrades to the document-wide repair path.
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
            // A replacement's camera belongs to the previous buffer. Capturing
            // it while shrinking the new one can send TextKit into an endless
            // bounds estimate below the new document on macOS 26.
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
            let usesViewportLayout = pending == .semantic || (pending == .image && self.exceedsEagerLayoutBudget)
            self.resizeNeedsRepair = usesViewportLayout
            if pending == .image {
                self.synchronizeVisibleLayout()
            }
            self.resizeToFitContent(
                layoutScope: usesViewportLayout ? .viewport : .document,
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
        imagePresentationGeneration &+= 1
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
            preserveSoftLineBreaks: configuration.preserveSoftLineBreaks,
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

    func refreshDisplayMapForComposition(selection: [NSRange]? = nil) {
        // A pending native replacement will refresh the presentation when its
        // parse arrives. Never reinstall the preceding generation's layout.
        guard textStorage?.length == paragraphIndex.length else { return }
        let selection = selection ?? sourceSelectedRanges
        rebuildDisplayMap()
        setSourceSelectedRanges(selection, preservingEditCaret: true)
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
        let previousObject = fragmentContext.caretRevealedObject
        fragmentContext.caretRevealedObject = mode == .live
            ? revealedObject(caret: fragmentContext.caret, selection: selection, previous: previousObject) : nil
        let currentObject = fragmentContext.caretRevealedObject
        parkHiddenAnimations()
        defer {
            var objectRanges: [NSRange] = []
            if !fullRefresh, previousMathSource !== currentMathSource {
                objectRanges += [previousMathSource, currentMathSource].compactMap { $0?.sourceRange }
            }
            if !fullRefresh, previousObject != currentObject {
                objectRanges += [previousObject, currentObject].compactMap { $0?.range }
            }
            for objectRange in objectRanges { invalidateObjectFragments(objectRange) }
        }
        var hidden = baseHiddenRanges
        var revealedForAttributes: [NSRange] = []
        var requiresFullHiddenRefresh = false
        var logicalDisplayMap = baseDisplayMap
        let inlineMathSelection = effectivePolicy.revealsAtCaret && (selection?.length ?? 0) > 0
            ? mathPayload(for: selection, kind: .inlineMath)?.sourceRange : nil
        let current = (composingParagraph?.location ?? caret ?? inlineMathSelection?.location).map {
            paragraphIndex.paragraphRange(containing: $0)
        }
        var layoutMap = baseLayoutMap

        if let composing = composingParagraph {
            // A selected candidate often has no insertion caret. Keep the
            // reveal local instead of filtering every marker in the file and
            // throwing away the entire viewport on each candidate update.
            if let current { revealedForAttributes = [current] }
            func stillHiding(in map: DisplayMap) -> [DisplaySubstitution] {
                map.substitutions(inParagraphContaining: composing.location).filter { !$0.isHidden }
            }
            logicalDisplayMap = baseDisplayMap.replacingParagraph(
                containing: composing.location, with: stillHiding(in: baseDisplayMap))
            layoutMap = baseLayoutMap.replacingParagraph(
                containing: composing.location, with: stillHiding(in: baseLayoutMap))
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
        let paragraphs = isFullRefresh ? [] : [revealParagraph, current].compactMap { $0 }
        let canReuseLayout = !contentStorage.suspendedCustomLayout && !isFullRefresh
            && additionalScopes.isEmpty && shiftedLayoutStart == nil
        if canReuseLayout,
           let current,
           baseDisplayMap.substitutions(inParagraphContaining: current.location).isEmpty,
           revealParagraph.map({
               baseDisplayMap.substitutions(inParagraphContaining: $0.location).isEmpty
           }) ?? true {
            revealParagraph = current
            return
        }
        if canReuseLayout,
           displayMap.hasSameSubstitutions(as: previousMap) {
            // Moving through plain prose changes the caret paragraph but not
            // its presentation. Reconfiguring and invalidating those elements
            // anyway makes TextKit replace settled geometry with estimates;
            // the next rectangle query then corrects a line at a time and the
            // page appears to twitch even though no marker changed visibility.
            revealParagraph = current
            return
        }
        let touched = paragraphs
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

    private func invalidateObjectFragments(_ objectRange: NSRange) {
        guard let range = clampToStorage(objectRange) else { return }
        contentStorage.performEditingTransaction {
            contentStorage.invalidateElements(in: range)
            textStorage?.edited(.editedAttributes, range: range, changeInLength: 0)
        }
        invalidateFragments(in: range, includingRendering: true)
    }

    private func retireObjectReveal(leftBy selection: NSRange) {
        guard !isPerformingSourceEdit, let object = fragmentContext.caretRevealedObject,
              !object.keepsReveal(for: selection) else { return }
        fragmentContext.caret = nil
        fragmentContext.caretRevealedObject = nil
        invalidateObjectFragments(object.range)
    }

    private func revealedObject(
        caret: Int?, selection: NSRange?, previous: CaretRevealedObject?
    ) -> CaretRevealedObject? {
        guard let caret else {
            guard let previous, let selection, selection.length > 0,
                  previous.keepsReveal(for: selection) else { return nil }
            return previous
        }
        guard let storage = textStorage, caret < storage.length else { return nil }
        let paragraph = NSIntersectionRange(paragraphIndex.paragraphRange(containing: caret),
                                            NSRange(location: 0, length: storage.length))
        guard paragraph.length > 0,
              let payload = FragmentProvider.payload(in: storage, paragraph: paragraph) else { return nil }
        switch payload.kind {
        case .table, .mermaid, .plantUML, .image, .frontMatter:
            break
        default:
            return nil
        }
        let object = CaretRevealedObject(kind: payload.kind, range: payload.sourceRange)
        if payload.kind == .table, configuration.keepTablesRendered, previous != object {
            guard let edit = uncommittedEditLocation, object.range.touches(offset: edit) else { return nil }
        }
        guard object.keepsReveal(for: NSRange(location: caret, length: 0)) else { return nil }
        return object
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
        let anchor = rebuildingMap ? captureViewportAnchor() : nil
        defer {
            if let anchor { restoreViewport(to: anchor) }
        }
        elision = ElisionPlan.make(
            document: parsedDocument, zoom: zoomLevel,
            foldedHeadingSlugs: foldedHeadingSlugs, searchHits: searchHitsRevealContent ? searchHits : [],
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
        let elidedRanges = RangeSet.normalized(elision.elidedRanges + definitionElisions)
        fragmentContext.elision = ElisionPlan(
            elidedRanges: elidedRanges,
            forcedVisibleRanges: elision.forcedVisibleRanges
        )
        applyElidedAttribute(elidedRanges, isIdentity: elision.isIdentity && definitionElisions.isEmpty)
        if rebuildingMap {
            rebuildDisplayMap(fullRefresh: true)
            gutterRail?.reload()
        }
    }

    private func applyElidedAttribute(_ ranges: [NSRange], isIdentity identity: Bool) {
        guard let storage = textStorage, storage.length > 0 else { return }
        defer { elisionWasIdentity = identity }
        if identity && elisionWasIdentity { return }
        let whole = NSRange(location: 0, length: storage.length)
        storage.beginEditing()
        storage.removeAttribute(.drElided, range: whole)
        for range in ranges {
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
            let alpha: CGFloat = mark.visited ? 0.045 : 0.18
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
            stylePath(exists: exists, range: range, in: storage)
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
            stylePath(exists: exists, range: range, in: storage)
        }
        storage.endEditing()
    }

    private func stylePath(exists: Bool, range: NSRange, in storage: NSTextStorage) {
        storage.addAttribute(.drPathExists, value: exists, range: range)
        storage.addAttribute(.foregroundColor, value: styleSheet.textSecondary, range: range)
        if exists {
            storage.removeAttribute(.underlineStyle, range: range)
            storage.removeAttribute(.underlineColor, range: range)
        } else {
            storage.addAttributes([
                .underlineStyle: NSUnderlineStyle.patternDot.rawValue | NSUnderlineStyle.single.rawValue,
                .underlineColor: styleSheet.textFaint,
            ], range: range)
        }
    }

    private func clampToStorage(_ range: NSRange) -> NSRange? {
        guard let storage = textStorage else { return nil }
        let lo = max(0, range.location)
        let hi = min(range.upperBound, storage.length)
        return hi > lo ? NSRange(location: lo, length: hi - lo) : nil
    }

    var currentSelectionMap: DisplayMap {
        guard firstUnparsedSourceEdit != nil, let storage = textStorage else { return displayMap }
        return displayMap.forNativeSelection(sourceLength: storage.length)
    }

    public var sourceSelectedRanges: [NSRange] {
        if let explicit = explicitSourceSelection, explicit.textKit == selectedRanges {
            return explicit.source
        }
        guard let storage = textStorage else { return [] }
        let map = currentSelectionMap
        let fullSource = NSRange(location: 0, length: storage.length)
        let fullTextKit = map.textKitRange(forSource: fullSource)
        return selectedRanges.map { value in
            let textKitRange = value.rangeValue
            if textKitRange.location <= fullTextKit.location,
               textKitRange.upperBound >= fullTextKit.upperBound {
                return fullSource
            }
            return map.sourceRange(forTextKit: textKitRange)
        }
    }

    public var sourceSelectedRange: NSRange {
        sourceSelectedRanges.first ?? NSRange(location: 0, length: 0)
    }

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
        retireObjectReveal(leftBy: bounded[0])
        let map = currentSelectionMap
        let converted = bounded.map { NSValue(range: map.textKitRange(forSource: $0)) }
        let needsExactRange = zip(bounded, converted).contains { source, textKit in
            source.length > 0 && map.sourceRange(forTextKit: textKit.rangeValue) != source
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

    public override func keyDown(with event: NSEvent) {
        mouseSelectionPresentation = nil
        interruptAnimatedScroll()
        if hasActiveComposition {
            super.keyDown(with: event)
            return
        }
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
        // TextKit locates the fragment by the suppressed glyphs at the left.
        // The formula draws across the measure, beyond that narrow frame.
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
        // AppKit repairs selection during source replacement, before the new
        // display map exists. Measuring that synthetic EOF caret lays out the
        // entire file and defeats the large-document viewport memory budget.
        // The input method, not the typewriter spring or marker reveal,
        // owns the caret until the candidate is committed or cancelled.
        guard !hasActiveComposition,
              markdownDelegate?.markdownTextViewShouldHandleSelectionChange(self) != false else { return }
        if requestedViewportAnchor == nil {
            viewportRepairGeneration &+= 1
            localEditViewportAnchor = nil
        }
        let undoLockPending = requestedViewportAnchor == nil
            && (nextDocumentUpdateViewportY != nil || pendingResizeViewportY != nil)
        pendingResizeAnchor = nil
        let viewportAnchor = requestedViewportAnchor
            ?? (undoLockPending ? nil : sourceSelectedRanges.first.flatMap { selection -> ViewportAnchor? in
                guard selection.length == 0 else { return nil }
                return captureViewportAnchor(at: selection.location)
            })
            ?? captureViewportAnchor()
        refreshCaretPresentation(currentCaretPresentation, preservingViewport: viewportAnchor)
        if pendingResizeRequest != nil, !undoLockPending {
            pendingResizeAnchor = viewportAnchor
            pendingResizeViewportY = nil
        }
        markdownDelegate?.markdownTextViewDidChangeSelection(self)
        if allowTypewriterScrolling, !undoLockPending, !isTrackingMouseSelection,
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
        // AppKit resolves later mouse-downs from the window point again.
        // Replay the first click's caret layout so the same point still
        // addresses the same glyphs. AppKit also tracks any ensuing drag.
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
            // A word-joiner placeholder has no glyph: AppKit can report its
            // caret at x=0 instead of the adjacent visible glyph edge. Move
            // each endpoint through only these zero-width placeholders.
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
        // Resolve the first laid-out fragment in TextKit's own coordinate
        // space. `characterIndexForInsertion(at:)` is a viewport hit test and
        // can return the current selection or the document end while the
        // viewport is being rebuilt, which made a visible title report a
        // later heading to the breadcrumb.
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
    private var explicitScrollDestinationAnchor: ViewportAnchor?
    private weak var scrollSpringClip: NSClipView?
    private var pendingScrollY: CGFloat?
    private var pendingMotionInvalidation: NSRect?

    func interruptAnimatedScroll() {
        guard scrollSpringIsActive else { return }
        scrollSpringIsActive = false
        explicitScrollDestinationAnchor = nil
        scrollSpringClip = nil
        pendingScrollY = nil
        if let clip = enclosingScrollView?.contentView {
            scrollSpring.snap(to: clip.bounds.origin.y)
        }
    }

    public func inFlightScrollDestinationAnchor() -> ViewportAnchor? {
        scrollSpringIsActive ? explicitScrollDestinationAnchor : nil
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

    /// Whether this view is somewhere a display link will actually fire.
    /// Having a window is not enough — an unordered or offscreen window has no
    /// screen driving it, so a spring armed there ticks exactly never.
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
            // The document can grow or shrink under a trip — lazy TextKit
            // layout resolves above the viewport all the time — so the travel
            // is re-clamped every frame rather than only when it is planned.
            let measuredHeight = contentHeightForClamping(
                desiredClipY: scrollSpring.value,
                clipHeight: clip.bounds.height,
                fallback: max(frame.maxY, clip.bounds.maxY))
            let maxY = max(0, measuredHeight - clip.bounds.height)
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
            // `clip.scroll(to:)` uses the TextKit 2 viewport controller, the
            // same entry point a non-animated jump uses; writing the bounds
            // origin directly would bypass it and leave lazily-rendered
            // fragments unresolved under the travelling viewport.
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
        if event.scrollingDeltaY != 0 { discardEditScrollTarget() }
        super.scrollWheel(with: event)
    }

    @objc private func userDidScroll(_ notification: Notification) {
        discardEditScrollTarget()
    }

    public override func scrollLineUp(_ sender: Any?) {
        discardEditScrollTarget()
        super.scrollLineUp(sender)
    }

    public override func scrollLineDown(_ sender: Any?) {
        discardEditScrollTarget()
        super.scrollLineDown(sender)
    }

    public override func scrollPageUp(_ sender: Any?) {
        discardEditScrollTarget()
        super.scrollPageUp(sender)
    }

    public override func scrollPageDown(_ sender: Any?) {
        discardEditScrollTarget()
        super.scrollPageDown(sender)
    }

    /// Periodic drag updates arrive at a different cadence from pointer
    /// events. Scale by elapsed time, not a line per event, and never catch
    /// up for a pause during which the cursor position was unknown.
    func scrollForDocumentDrop(near point: NSPoint, now: TimeInterval) {
        defer { previousDropSample = now }
        guard let previousDropSample, let scroll = enclosingScrollView else { return }
        let clip = scroll.contentView
        let visible = scroll.documentVisibleRect
        guard !visible.isEmpty, visible.contains(point) else { return }
        let edge = min(styleSheet.lineHeight, visible.height / 4)
        guard edge > 0 else { return }
        let down = max(0, edge - (visible.maxY - point.y))
        let up = max(0, edge - (point.y - visible.minY))
        let delta = (down - up) * 10 * CGFloat(min(0.08, max(0, now - previousDropSample)))
        guard delta != 0 else { return }
        let next = clip.constrainBoundsRect(clip.bounds.offsetBy(dx: 0, dy: delta))
        guard next.origin.y != clip.bounds.origin.y else { return }
        discardEditScrollTarget()
        clip.scroll(to: next.origin)
        scroll.reflectScrolledClipView(clip)
    }

    private func discardEditScrollTarget() {
        userScrollGeneration &+= 1
        mouseSelectionPresentation = nil
        interruptAnimatedScroll()
        retireNavigationRepairs()
        localEditViewportAnchor = nil
        nextDocumentUpdateViewportY = nil
        undoRedoViewport = nil
        shouldFollowCaretAfterLocalEdit = false
    }

    private func retireNavigationRepairs() {
        navigationGeneration &+= 1
        viewportRepairGeneration &+= 1
        pendingResizeAnchor = nil
        pendingResizeViewportY = nil
        pendingResponsiveAnchor = nil
        pendingResponsiveReaderMoved = false
    }

    private func carryNavigationDestination(_ anchor: ViewportAnchor) {
        if pendingResizeRequest != nil { pendingResizeAnchor = anchor }
        if responsiveMeasureWorkItem != nil {
            pendingResponsiveAnchor = anchor
            pendingResponsiveReaderMoved = false
        }
    }

    public override func viewWillStartLiveResize() {
        super.viewWillStartLiveResize()
        interruptAnimatedScroll()
    }

    public override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        flushResponsiveMeasure()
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
        if markdownDelegate?.markdownTextView(self, shouldClaimScrollGesture: event) == true {
            return
        }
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
            // A caret segment can be zero-width. Rect.intersects then reports
            // false even for a caret in the middle of the visible page.
            if targetRect.maxY > clip.bounds.minY, targetRect.minY < clip.bounds.maxY {
                return
            }
            y = targetRect.minY - height / 3
        }
        retireNavigationRepairs()
        scrollCoalesceGeneration &+= 1
        scrollCoalesceWorkItem?.cancel()
        scrollCoalesceWorkItem = nil
        let measuredHeight = contentHeightForClamping(
            desiredClipY: y, clipHeight: height, fallback: frame.maxY)
        y = max(0, min(y, max(0, measuredHeight - height)))
        let documentTarget = convert(NSPoint(x: 0, y: y), from: clip)
        let destinationAnchor = ViewportAnchor(offset: offset, gap: documentTarget.y - rect.minY)
        carryNavigationDestination(destinationAnchor)
        let target = CGPoint(x: clip.bounds.origin.x, y: y)
        let distance = abs(y - clip.bounds.origin.y)

        if animated, !styleSheet.reduceMotion, distance > 0.5, canDriveMotion {
            startAnimatedScroll(to: y, in: clip)
        } else {
            interruptAnimatedScroll()
            // Use the clip view's scrolling entry point instead of mutating
            // bounds directly. AppKit forwards this through the TextKit 2
            // viewport controller, which keeps lazily-rendered fragments in
            // sync with a programmatic jump.
            clip.scroll(to: target)
            scrollView.reflectScrolledClipView(clip)
            synchronizeVisibleLayout()
            if let settled = self.rect(forOffset: offset), abs(settled.minY - rect.minY) > 0.5 {
                restoreViewport(to: destinationAnchor)
            }
        }
        explicitScrollDestinationAnchor = destinationAnchor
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
        let widthChanged = abs(previousWidth - width) > 0.5
        if widthChanged, responsiveMeasureWorkItem == nil {
            pendingResponsiveReaderMoved = false
            if let destination = inFlightScrollDestinationAnchor() {
                pendingResponsiveAnchor = destination
            } else {
                pendingResponsiveAnchor = captureViewportAnchor()
            }
        }
        textContainer?.size = CGSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        fragmentContext.contentWidth = width
        minSize = NSSize(width: width, height: 0)
        maxSize = NSSize(width: width + RenderMetrics.revealSlack * 2,
                         height: CGFloat.greatestFiniteMagnitude)
        guard widthChanged else { return }
        // The container size above takes effect immediately, so TextKit
        // rewraps the visible fragments as the window moves.  The wholesale
        // rebuild it used to trigger on every width tick — redecorate,
        // rebuild both display maps, invalidate everything, full resize —
        // is deferred to the end of the live resize (`viewDidEndLiveResize`)
        // or a short idle debounce for drags AppKit does not report as a
        // window live resize (the split divider).  Object frames keep their
        // stale widths only for the duration of the drag.
        responsiveMeasureWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.flushResponsiveMeasure()
        }
        responsiveMeasureWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: workItem)
    }

    public func flushResponsiveMeasure() {
        guard responsiveMeasureWorkItem != nil else { return }
        responsiveMeasureWorkItem?.cancel()
        responsiveMeasureWorkItem = nil
        let pendingAnchor = pendingResponsiveAnchor
        pendingResponsiveAnchor = nil
        let cameraMoved = pendingResponsiveReaderMoved
        pendingResponsiveReaderMoved = false
        let anchor: ViewportAnchor
        if let pendingAnchor, !cameraMoved {
            anchor = pendingAnchor
        } else {
            // Re-capturing reads the fragment at the clip's current Y. That
            // lookup is only as true as the layout behind it: a peer pane's
            // flush redecorates the shared storage first, which invalidates
            // this pane's fragments back to TextKit estimates, and the
            // estimated frame at the true clip Y is a different paragraph
            // (the accumulated spacing error over everything above the fold).
            // Resolve the document layout before sampling so the recaptured
            // offset names the line actually under the reader's eye.
            if preparePresentationRefresh() {
                resizeToFitContent()
            }
            anchor = captureViewportAnchor()
        }
        // A responsive measure changes every fragment's wrapping and object
        // frame. Invalidate the old TextKit 2 layout before a saved deep
        // position asks it to paint lazily.
        //
        // The wholesale rebuild only refits inline-image attachments at the
        // new width; with no inline-image items there is nothing for it to
        // refit, and running it anyway redecorates the SHARED storage,
        // which invalidates the split peer's fragments back to estimates
        // after that peer already landed correctly. In split view the
        // second pane's flush then sampled its viewport in estimated space
        // (and the first pane's settled position was knocked back to
        // estimates in turn), naming a paragraph ~25 short paragraphs past
        // the reading line. Skipping the rebuild leaves the peer's resolved
        // layout untouched; the invalidation below is this pane's own
        // layout manager only.
        if !inlineImages.items.isEmpty {
            refreshInlineImages()
        }
        invalidateAllFragments()
        // Resolve true fragment geometry at the new width BEFORE restoring:
        // rect(forOffset:) after invalidation alone falls back to TextKit
        // estimates for everything above the anchor, leaving this pane's
        // synchronous landing an estimated-space distance from the line it
        // just named. The queued viewport pass re-resolves and restores
        // again; this pass only has to land the settled position now.
        if preparePresentationRefresh() {
            resizeToFitContent()
        }
        restoreViewport(to: anchor)
        requestContentResize(.viewport, anchor: anchor)
    }

    private func applyModeChrome() {
        isEditable = mode.policy.showsInsertionPoint
        // `NSTextView` refreshes its drag registration when editability
        // *changes*, and the mode this view is constructed in is very often
        // the one it stays in — so the document's own drop types would never
        // be registered at all without asking for the refresh explicitly.  It
        // is idempotent; see `updateDragTypeRegistration` in
        // `MarkdownTextView+Interaction`.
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
        NotificationCenter.default.removeObserver(self, name: NSScrollView.didLiveScrollNotification, object: nil)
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
            if window != nil {
                // Unlike bounds changes, AppKit reports this only for user
                // scrolling, including a wheel over the margin or a scroller drag.
                NotificationCenter.default.addObserver(
                    self, selector: #selector(userDidScroll(_:)),
                    name: NSScrollView.didLiveScrollNotification, object: scrollView
                )
            }
            scrollView.contentView.postsBoundsChangedNotifications = true
            scrollObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: scrollView.contentView, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if let event = NSApp.currentEvent,
                       [.keyDown, .leftMouseDown, .leftMouseDragged]
                        .contains(event.type) {
                        self.viewportRepairGeneration &+= 1
                        self.pendingResponsiveReaderMoved = true
                    }
                    self.scrollCoalesceGeneration &+= 1
                    let generation = self.scrollCoalesceGeneration
                    let existing = self.scrollCoalesceWorkItem
                    self.scrollCoalesceWorkItem = DispatchWorkItem { [weak self] in
                        guard let self, self.scrollCoalesceGeneration == generation else { return }
                        self.scrollCoalesceWorkItem = nil
                        let anchor = self.laidOutViewportAnchor()
                        self.synchronizeVisibleLayout()
                        self.markdownDelegate?.markdownTextViewDidScroll(self)
                        self.handleScroll()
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
