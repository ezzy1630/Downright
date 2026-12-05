import AppKit
import MarkdownCore

@MainActor
public protocol DensityGutterDelegate: AnyObject {
    func densityGutter(_ gutter: DensityGutterView, didRequestScrollToFraction fraction: CGFloat)
    /// Return a semantic section preview and useful jump context.
    func densityGutter(
        _ gutter: DensityGutterView, previewAtFraction fraction: CGFloat
    ) -> (title: String, snippet: String, context: String)?
}

public struct DensityBand {
    public enum Kind {
        case heading(level: Int), codeBlock, table, math, taskList
        case change(ChangeKind), searchHit, image, callout
    }

    public var kind: Kind
    /// 0…1 through the document.
    public var startFraction: CGFloat
    public var endFraction: CGFloat

    public init(kind: Kind, startFraction: CGFloat, endFraction: CGFloat) {
        self.kind = kind
        self.startFraction = startFraction
        self.endFraction = endFraction
    }
}

/// Density gutter (§8.6) — the scrollbar's replacement.
///
/// A scrollbar tells you how much is left; this tells you *where the sections
/// are*, and which of them hold something worth going to.
///
/// Not "the whole shape of the document at a glance", which is what this said
/// while every resting mark was drawing at one length (see `headingMarkWidth`)
/// — at rest the stack is a column of identical ticks, and shape is what the
/// hover outline is for.  The honest claim is smaller and is the one the
/// control delivers: a section index you can scan. Explicit review surfaces
/// may opt into secondary state; the normal reading rail stays structural.
///
/// The stack is an index of *sections*: one mark per drawn heading, thinned by
/// depth when the track cannot hold them all, spaced by a pitch derived from
/// the track rather than a fixed gap. Optional diagnostic overlays attach to
/// their section without displacing its heading, but remain hidden until a
/// host explicitly enables them.
///
/// The band palette is deliberately narrow.  A theme only guarantees *semantic*
/// colours (§11.2), so inventing six hues here would break the moment someone
/// loads a monochrome theme — kinds are separated by width and weight instead,
/// with the tooltip carrying the specifics on hover.
public final class DensityGutterView: Motion.SpringSurfaceView {
    public weak var delegate: DensityGutterDelegate?

    public var styleSheet: StyleSheet {
        didSet {
            preview.styleSheet = styleSheet
            outline.styleSheet = styleSheet
            updateMarkLayers(animated: false)
        }
    }

    public var bands: [DensityBand] = [] {
        didSet {
            hoveredBandIndex = nil
            bandsRevision &+= 1
            previousCurrentFraction = nil
            updateMarkLayers(animated: false)
        }
    }

    /// Review/search pips are secondary diagnostics, not part of the calm
    /// document outline. Hosts may opt in for an explicit review surface;
    /// normal reading and Find keep the rail free of leading-edge dots.
    public var showsOverlayPips = false {
        didSet {
            guard showsOverlayPips != oldValue else { return }
            bandsRevision &+= 1
            cachedSelection = nil
            cachedSelectionKey = nil
            updateMarkLayers(animated: false)
        }
    }

    public var outlineEntries: [DensityOutlineEntry] = [] {
        didSet { outline.entries = outlineEntries }
    }

    /// Visible viewport, used to style the active prompt mark. The mark group
    /// stays centred in the viewport so scrolling never moves the rail itself.
    ///
    /// Scroll updates call this with `animated: false` — position changes
    /// during momentum scrolling do not need CA animation setup on every mark.
    /// Pointer-interaction code calls it with `animated: true` so the current
    /// heading glow and hovered mark transitions stay smooth.
    public var visibleRange: ClosedRange<CGFloat> = 0...1 {
        didSet {
            guard visibleRange != oldValue else { return }
            let currentNow = currentHeadingFraction()
            let currentChanged = currentNow != previousCurrentFraction
            updateMarkLayers(animated: currentChanged)
        }
    }

    /// How far the reader has got. Read state changes only the compact marks;
    /// it never draws a vertical track behind them.
    public var readProgress: CGFloat = 0 {
        didSet {
            guard readProgress != oldValue else { return }
            setAccessibilityValueDescription("\(Int((readProgress * 100).rounded())) percent read")
            updateMarkLayers(animated: false)
        }
    }

    /// Document word count, character count and read time (§9.6).  Shown as a
    /// footer line in the hover tooltip, "rather than as permanent chrome" —
    /// the gutter is where that information lives in this app.
    public var metricsSummary: String = ""

    public var preferredWidth: CGFloat { DensityGutterView.width }
    /// Allows the host to opt into a compact hover card when its window has no
    /// side margin. Off by default: the document editor keeps its prose clear.
    public var allowsPreviewContentOverlap = false

    /// Narrower than this and the rail is noise rather than signal, so hosts
    /// whose width varies — the Quick Look panel especially (§10, "density
    /// gutter shown if the panel is wide enough") — leave it out.
    /// Rail width. Lives here rather than in the app's panel metrics so the
    /// Quick Look extension gets the same rail without importing the app.
    public static let width: CGFloat = 72

    /// Scrub preview appears almost immediately; outline bloom waits longer.
    public static let hoverDwell: TimeInterval = 0.02
    static let hoverActivationSlop: CGFloat = 22
    static let hoverDismissalSlop: CGFloat = 4
    static let previewExitDelay: TimeInterval = 0.06
    static let detentInterval: TimeInterval = 0.05
    static let proximityRadius: CGFloat = 36
    static let magneticPull: CGFloat = 1.5
    static let scrubVelocityPull: CGFloat = 2.0
    static let scrubVelocityScale: CGFloat = 900
    static let stackCompression: CGFloat = 0.08
    static let breatheScale: CGFloat = 1.08
    static let neighborhoodDim: CGFloat = 0.82
    static let neighborhoodLiftRadius: Int = 2

    static let minPitch: CGFloat = 7
    static let maxPitch: CGFloat = 11
    static let maxSpanFraction: CGFloat = 0.5
    static let stackCapacityCeiling: Int = 18
    static let minimumStackMarks: Int = 3

    static let pipDiameter: CGFloat = 3.5
    static let pipLeadingGap: CGFloat = 5

    static let jumpPunchBoost: CGFloat = 4
    static let currentGlowRadius: CGFloat = 10
    static let currentGlowOpacity: Float = 0.12

    private let preview: DensityGutterPreviewWindow
    private let outline: DensityOutlineWindow
    public private(set) var isScrubbing = false
    private var trackingArea: NSTrackingArea?
    private var previewWorkItem: DispatchWorkItem?
    private var previewHideWorkItem: DispatchWorkItem?
    private var outlineWorkItem: DispatchWorkItem?
    private var outlineHideWorkItem: DispatchWorkItem?
    private var pointerLocation: NSPoint?
    private var pointerIsInPreview = false
    private var pointerIsInOutline = false
    private var lastPointerSample: (y: CGFloat, time: CFTimeInterval)?
    private var pointerVelocityY: CGFloat = 0
    private var lastHapticTime: CFTimeInterval = -.greatestFiniteMagnitude

    var performHapticFeedback: () -> Void = {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }
    private var previousCurrentFraction: CGFloat?
    private var progressWashLayer: CALayer?
    private var spineLayer: CALayer?


    private var breatheSpring = Motion.SpringScalar(
        value: 1,
        perceptualDuration: Motion.springQuick
    )

    private struct MarkSimulation {
        var frame: Motion.SpringRect
        var color: Motion.SpringColor
        var glow: Motion.SpringScalar
        var wantsSettle: Bool

        init(frame: CGRect, color: CGColor, glow: CGFloat) {
            self.frame = Motion.SpringRect(rect: frame, perceptualDuration: Motion.springQuick)
            self.color = Motion.SpringColor(
                value: Self.foreground(of: color),
                perceptualDuration: Motion.springQuick
            )
            self.glow = Motion.SpringScalar(value: glow, perceptualDuration: Motion.springQuick)
            wantsSettle = false
        }

        static func foreground(of color: CGColor) -> NSColor {
            let normalized = NSColor(cgColor: color)?.usingColorSpace(.sRGB)
            guard let components = normalized?.cgColor.components, components.count >= 3 else {
                return .init(srgbRed: 0, green: 0, blue: 0, alpha: 1)
            }
            return NSColor(
                srgbRed: components[0],
                green: components[1],
                blue: components[2],
                alpha: components.count >= 4 ? components[3] : 1
            )
        }

        mutating func retarget(frame: CGRect, color: CGColor, glow: CGFloat, settle: Bool) {
            if settle != wantsSettle {
                wantsSettle = settle
                let pace = settle ? Motion.springStandard : Motion.springQuick
                self.frame.retune(perceptualDuration: pace)
                self.color.retune(perceptualDuration: pace)
                self.glow.retune(perceptualDuration: pace)
            }
            self.frame.target(frame)
            self.color.target(Self.foreground(of: color))
            self.glow.target(glow)
        }

        mutating func snap(frame: CGRect, color: CGColor, glow: CGFloat) {
            self.frame.snap(to: frame)
            self.color.snap(to: Self.foreground(of: color))
            self.glow.snap(to: glow)
            guard wantsSettle else { return }
            wantsSettle = false
            self.frame.retune(perceptualDuration: Motion.springQuick)
            self.color.retune(perceptualDuration: Motion.springQuick)
            self.glow.retune(perceptualDuration: Motion.springQuick)
        }

        mutating func advance(dt: CGFloat) -> Bool {
            var moving = false
            moving = frame.advance(dt: dt) || moving
            moving = color.advance(dt: dt) || moving
            moving = glow.advance(dt: dt) || moving
            return moving
        }

        var viewFrame: CGRect {
            let size = frame.size.value
            let centre = frame.centre.value
            return CGRect(x: centre.x - size.width / 2, y: centre.y - size.height / 2, width: size.width, height: size.height)
        }
    }

    struct PipSimulation {
        var centre: Motion.SpringPoint
        var diameter: Motion.SpringScalar
        var color: Motion.SpringColor
        var delayRemaining: CGFloat = 0
        var engaged = false

        init(centre: CGPoint, diameter: CGFloat, color: CGColor) {
            let quick = Motion.springQuick
            self.centre = .init(value: centre, perceptualDuration: quick)
            self.diameter = .init(value: diameter, perceptualDuration: quick)
            self.color = Motion.SpringColor(
                value: MarkSimulation.foreground(of: color).withAlphaComponent(0),
                perceptualDuration: quick
            )
        }

        mutating func retarget(centre: CGPoint, diameter: CGFloat, color: CGColor, delay: CGFloat, releaseNow: Bool) {
            self.centre.target(centre)
            self.diameter.target(diameter)
            self.color.target(MarkSimulation.foreground(of: color))
            if engaged { return }
            if releaseNow || delay <= 0 {
                engage()
            } else {
                delayRemaining = delay
            }
        }

        mutating func snap(centre: CGPoint, diameter: CGFloat, color: CGColor) {
            self.centre.snap(to: centre)
            self.diameter.snap(to: diameter)
            self.color.snap(to: MarkSimulation.foreground(of: color))
            delayRemaining = 0
            engaged = true
        }

        private mutating func engage() {
            engaged = true
            delayRemaining = 0
            color.kickAlpha(18)
        }

        mutating func advance(dt: CGFloat) -> Bool {
            if !engaged {
                delayRemaining -= dt
                guard delayRemaining <= 0 else { return true }
                engage()
            }
            var moving = false
            moving = centre.advance(dt: dt) || moving
            moving = diameter.advance(dt: dt) || moving
            moving = color.advance(dt: dt) || moving
            return moving
        }

        var position: CGPoint { centre.value }
        var currentColor: NSColor { color.value }
    }

    private var markSimulations: [MarkSimulation] = []
    private var pipSimulations: [PipSimulation] = []

    private var bandsRevision: Int = 0
    private var cachedSelection: Selection?
    private var cachedSelectionKey: SelectionKey?

    private let horizontalMargin: CGFloat = 16
    private let trackInset: CGFloat = 28
    private var markLayers: [CALayer] = []
    private var pipLayers: [CALayer] = []
    private var hoveredBandIndex: Int?
    private var didDrag = false
    private var mouseDownLocation: NSPoint?
    private static let scrubActivationDistance: CGFloat = 4

    static func shouldBeginScrub(from start: NSPoint, to current: NSPoint) -> Bool {
        hypot(current.x - start.x, current.y - start.y) >= scrubActivationDistance
    }


    /// Hosts build panels before they have a theme in hand and assign
    /// `styleSheet` immediately afterwards.
    public convenience init() { self.init(styleSheet: .current) }

    public init(styleSheet: StyleSheet) {
        self.styleSheet = styleSheet
        self.preview = DensityGutterPreviewWindow(styleSheet: styleSheet)
        self.outline = DensityOutlineWindow(styleSheet: styleSheet)
        super.init(frame: NSRect(x: 0, y: 0, width: DensityGutterView.width, height: 100))

        wantsLayer = true

        preview.onPointerPresence = { [weak self] isInside in
            guard let self else { return }
            self.pointerIsInPreview = isInside
            if isInside {
                self.cancelPreviewHide()
                self.preview.cancelHideAnimation()
            } else if !self.isScrubbing {
                self.schedulePreviewHide()
            }
        }

        outline.onSelect = { [weak self] fraction in
            guard let self else { return }
            self.delegate?.densityGutter(self, didRequestScrollToFraction: fraction)
        }
        outline.onPointerPresence = { [weak self] isInside in
            guard let self else { return }
            self.pointerIsInOutline = isInside
            if isInside {
                self.cancelOutlineHide()
                self.outline.cancelDismissAnimation()
            } else if !self.isScrubbing {
                self.scheduleOutlineHide()
            }
        }

        setAccessibilityElement(true)
        setAccessibilityRole(.scrollBar)
        setAccessibilityLabel("Document map")
        setAccessibilityValueDescription("0 percent read")
        setAccessibilityCustomActions([
            NSAccessibilityCustomAction(name: "Show document outline") { [weak self] in
                guard let self, self.window != nil, !self.outlineEntries.isEmpty else { return false }
                self.presentOutlineForKeyboard()
                return true
            },
        ])
        updateMarkLayers(animated: false)
    }

    public required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Fractions run top-to-bottom through the document, so the view does too.
    public override var isFlipped: Bool { true }

    public override var intrinsicContentSize: NSSize {
        NSSize(width: DensityGutterView.width, height: NSView.noIntrinsicMetric)
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateMarkLayers(animated: false)
    }


    struct ResolvedMark {
        var band: DensityBand
        var y: CGFloat
        var pip: Pip
    }

    struct Pip: Equatable {
        var change: ChangeKind?
        var searchHit: Bool = false

        var isEmpty: Bool { change == nil && !searchHit }
    }

    struct Selection {
        var marks: [DensityBand]
        var pips: [Pip]
    }

    private struct SelectionKey: Equatable {
        var revision: Int
        var capacity: Int
    }

    private func currentHeadingFraction() -> CGFloat? {
        Self.currentHeadingFraction(
            in: selection(height: bounds.height).marks, at: visibleRange
        )
    }

    static func currentHeadingFraction(
        in bands: [DensityBand], at visibleRange: ClosedRange<CGFloat>
    ) -> CGFloat? {
        let headings = bands.filter {
            if case .heading = $0.kind { return true }
            return false
        }
        return headings.last(where: { $0.startFraction <= visibleRange.lowerBound })?.startFraction
            ?? headings.first?.startFraction
    }

    static func trackRange(
        height: CGFloat, trackInset: CGFloat = 28
    ) -> (top: CGFloat, bottom: CGFloat) {
        let top = min(trackInset, max(0, height / 2))
        return (top, max(top, height - trackInset))
    }

    static func stackCapacity(track: CGFloat) -> Int {
        guard track > 0 else { return 0 }
        let fit = Int((track * maxSpanFraction / minPitch).rounded(.down)) + 1
        return max(0, min(stackCapacityCeiling, fit))
    }

    static func markPitch(track: CGFloat, count: Int) -> CGFloat {
        guard count > 1 else { return maxPitch }
        let ideal = track * maxSpanFraction / CGFloat(count - 1)
        return min(maxPitch, max(minPitch, ideal))
    }

    static func centeredBandYPositions(
        height: CGFloat,
        count: Int,
        trackInset: CGFloat = 28,
        markGap: CGFloat = DensityGutterView.maxPitch,
        pointerY: CGFloat? = nil,
        compression: CGFloat = DensityGutterView.stackCompression,
        proximityRadius: CGFloat = DensityGutterView.proximityRadius
    ) -> [CGFloat] {
        guard count > 0 else { return [] }

        let track = trackRange(height: height, trackInset: trackInset)
        let trackHeight = max(1, track.bottom - track.top)
        let gap = min(markGap, trackHeight / CGFloat(max(1, count - 1)))
        let groupHeight = CGFloat(max(0, count - 1)) * gap
        let start = track.top + max(0, (trackHeight - groupHeight) / 2)
        let base = (0..<count).map { start + CGFloat($0) * gap }

        guard let pointerY, count > 1, compression > 0 else { return base }

        var compressed: [CGFloat] = [base[0]]
        for index in 1..<count {
            let mid = (base[index - 1] + base[index]) / 2
            let influence = proximityInfluence(
                distance: abs(mid - pointerY),
                radius: proximityRadius
            )
            let localGap = gap * (1 - compression * influence)
            compressed.append(compressed[index - 1] + localGap)
        }
        let compressedSpan = (compressed.last ?? 0) - compressed[0]
        let recenter = start + max(0, (groupHeight - compressedSpan) / 2) - compressed[0]
        return compressed.map { $0 + recenter }
    }

    static func proximityInfluence(distance: CGFloat, radius: CGFloat = proximityRadius) -> CGFloat {
        guard radius > 0 else { return distance <= 0 ? 1 : 0 }
        let t = min(1, max(0, 1 - distance / radius))
        return t * t * (3 - 2 * t)
    }

    static func headingMarkWidth(level: Int, emphasized: Bool = false) -> CGFloat {
        _ = level
        return emphasized ? 32 : 26
    }

    private func selection(height: CGFloat) -> Selection {
        let track = Self.trackRange(height: height, trackInset: trackInset)
        let capacity = Self.stackCapacity(track: track.bottom - track.top)
        let key = SelectionKey(revision: bandsRevision, capacity: capacity)
        if key == cachedSelectionKey, let cachedSelection { return cachedSelection }
        let resolved = Self.selection(
            for: bands,
            capacity: capacity,
            includeOverlays: showsOverlayPips
        )
        cachedSelection = resolved
        cachedSelectionKey = key
        return resolved
    }

    static func selection(
        for bands: [DensityBand],
        capacity: Int,
        includeOverlays: Bool = true
    ) -> Selection {
        let headings = bands
            .filter { if case .heading = $0.kind { return true } else { return false } }
            .sorted { $0.startFraction < $1.startFraction }
        let overlays = includeOverlays
            ? bands.filter { isOverlay($0.kind) }.sorted { $0.startFraction < $1.startFraction }
            : []

        guard !headings.isEmpty else {
            let marks = strideSampled(overlays, limit: capacity)
            guard capacity >= minimumStackMarks else { return Selection(marks: [], pips: []) }
            return Selection(marks: marks, pips: Array(repeating: Pip(), count: marks.count))
        }

        let marks = selectHeadings(headings, capacity: capacity)
        guard capacity >= minimumStackMarks else { return Selection(marks: [], pips: []) }
        return Selection(marks: marks, pips: pips(for: overlays, on: marks))
    }

    static func selectHeadings(_ headings: [DensityBand], capacity: Int) -> [DensityBand] {
        guard capacity > 0 else { return [] }
        guard headings.count > capacity else { return headings }

        let present = Set(headings.map(headingLevel)).sorted()
        var chosen: [DensityBand] = []
        var fillIndex = present.count
        for (index, depth) in present.enumerated() {
            let candidates = headings.filter { headingLevel($0) <= depth }
            if candidates.count > capacity {
                fillIndex = index
                break
            }
            chosen = candidates
        }

        let remaining = capacity - chosen.count
        guard remaining > 0, fillIndex < present.count else { return chosen }
        let fillLevel = present[fillIndex]
        let picked = strideSampled(
            headings.filter { headingLevel($0) == fillLevel }, limit: remaining
        )
        return (chosen + picked).sorted { $0.startFraction < $1.startFraction }
    }

    private static func headingLevel(_ band: DensityBand) -> Int {
        if case .heading(let level) = band.kind { return level }
        return .max
    }

    static func strideSampled(_ bands: [DensityBand], limit: Int) -> [DensityBand] {
        guard limit > 0 else { return [] }
        guard bands.count > limit else { return bands }
        guard limit > 1 else { return [bands[0]] }
        let last = bands.count - 1
        let step = Double(last) / Double(limit - 1)
        var picked: [DensityBand] = []
        picked.reserveCapacity(limit)
        var previousIndex = -1
        for slot in 0..<limit {
            let index = min(last, Int((Double(slot) * step).rounded()))
            guard index != previousIndex else { continue }
            picked.append(bands[index])
            previousIndex = index
        }
        return picked
    }

    static func pips(for overlays: [DensityBand], on marks: [DensityBand]) -> [Pip] {
        var result = [Pip](repeating: Pip(), count: marks.count)
        guard !marks.isEmpty else { return result }
        let fractions = marks.map(\.startFraction)
        for overlay in overlays {
            let index = sectionIndex(for: overlay.startFraction, in: fractions)
            switch overlay.kind {
            case .searchHit:
                result[index].searchHit = true
            case .change(let kind):
                result[index].change = result[index].change.map { $0 == kind ? kind : .modified }
                    ?? kind
            default:
                break
            }
        }
        return result
    }

    static func sectionIndex(for fraction: CGFloat, in fractions: [CGFloat]) -> Int {
        var low = 0
        var high = fractions.count - 1
        var result = 0
        while low <= high {
            let mid = (low + high) / 2
            if fractions[mid] <= fraction {
                result = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return result
    }

    static func isOverlay(_ kind: DensityBand.Kind) -> Bool {
        switch kind {
        case .change, .searchHit: return true
        case .heading, .codeBlock, .table, .math, .taskList, .image, .callout: return false
        }
    }

    private func resolvedStack(height: CGFloat) -> [ResolvedMark] {
        let selected = selection(height: height)
        guard !selected.marks.isEmpty else { return [] }
        let track = Self.trackRange(height: height, trackInset: trackInset)
        let positions = Self.centeredBandYPositions(
            height: height,
            count: selected.marks.count,
            trackInset: trackInset,
            markGap: Self.markPitch(
                track: track.bottom - track.top, count: selected.marks.count
            ),
            pointerY: pointerLocation?.y
        )
        return selected.marks.enumerated().map { index, band in
            ResolvedMark(band: band, y: positions[index], pip: selected.pips[index])
        }
    }

    private struct BandStyle {
        var widthPoints: CGFloat
        var minHeight: CGFloat
        var color: NSColor
    }

    private func style(for kind: DensityBand.Kind, contrast: Bool, emphasized: Bool = false) -> BandStyle {
        let maxWidth = max(2, bounds.width - horizontalMargin * 2)
        switch kind {
        case .heading(let level):
            return BandStyle(
                widthPoints: min(Self.headingMarkWidth(level: level, emphasized: emphasized), maxWidth),
                minHeight: 2.5,
                color: styleSheet.railTick
            )
        case .searchHit:
            return BandStyle(
                widthPoints: min(14, maxWidth),
                minHeight: 2.5,
                color: styleSheet.searchHit.withAlphaComponent(contrast ? 1 : 0.92)
            )
        case .change(let changeKind):
            let geometry: (width: CGFloat, height: CGFloat) = switch changeKind {
            case .inserted: (16, 3)
            case .modified: (12, 5)
            case .deleted: (6, 6)
            }
            return BandStyle(
                widthPoints: min(geometry.width, maxWidth),
                minHeight: geometry.height,
                color: styleSheet.changeColor(changeKind).withAlphaComponent(contrast ? 1 : 0.95)
            )
        case .codeBlock, .table, .math, .taskList, .image, .callout:
            return BandStyle(
                widthPoints: min(8, maxWidth),
                minHeight: 2,
                color: styleSheet.textSecondary.panelAlpha(0.4, increaseContrast: contrast)
            )
        }
    }

    private func updateMarkLayers(animated: Bool) {
        guard bounds.height > 0 else { return }
        let entries = resolvedStack(height: bounds.height)
        let current = currentHeadingFraction()
        let currentChanged = current != previousCurrentFraction
        previousCurrentFraction = current
        let available = max(1, bounds.width - horizontalMargin * 2)
        let pointerY = pointerLocation?.y
        let velocityInfluence = min(1, abs(pointerVelocityY) / Self.scrubVelocityScale)
        let velocityPull = isScrubbing
            ? Self.scrubVelocityPull * velocityInfluence
            : 0
        let magneticCap = Self.magneticPull + velocityPull
        let reduceMotion = styleSheet.reduceMotion

        while markLayers.count < entries.count {
            let mark = CALayer()
            mark.cornerCurve = .continuous
            mark.masksToBounds = false
            layer?.addSublayer(mark)
            markLayers.append(mark)
        }
        if markSimulations.count > entries.count {
            markSimulations.removeLast(markSimulations.count - entries.count)
        }
        while markSimulations.count < entries.count {
            markSimulations.append(
                MarkSimulation(frame: .zero, color: .clear, glow: 0)
            )
        }

        for (index, entry) in entries.enumerated() {
            let isCurrent: Bool = {
                guard let current else { return false }
                if case .heading = entry.band.kind {
                    return entry.band.startFraction == current
                }
                return false
            }()
            let isPrimary = index == hoveredBandIndex
            let emphasized = isCurrent || isPrimary
            var bandStyle = style(
                for: entry.band.kind,
                contrast: styleSheet.increaseContrast,
                emphasized: emphasized
            )
            let distance = pointerY.map { abs(entry.y - $0) }
            let influence = distance.map {
                Self.proximityInfluence(distance: $0, radius: Self.proximityRadius)
            } ?? 0
            let focus = isPrimary ? max(influence, 0.78) : influence * 0.72
            let neighborhood = Self.neighborhoodFactor(
                index: index,
                hoveredIndex: hoveredBandIndex
            )

            if isCurrent {
                bandStyle.color = styleSheet.railTickCurrent.withAlphaComponent(0.92)
                bandStyle.minHeight = max(bandStyle.minHeight, 3)
            } else if case .heading = entry.band.kind {
                bandStyle.color = styleSheet.railTick.withAlphaComponent(
                    entry.band.startFraction <= readProgress ? 0.56 : 0.44
                )
            }

            if focus > 0.02 {
                switch entry.band.kind {
                case .heading:
                    let alpha = (isCurrent ? 0.92 : 0.52) + focus * (isCurrent ? 0.06 : 0.42)
                    bandStyle.color = styleSheet.railTickCurrent.withAlphaComponent(min(0.98, alpha))
                case .searchHit, .change:
                    bandStyle.color = bandStyle.color.withAlphaComponent(min(1, 0.88 + focus * 0.12))
                default:
                    break
                }
            }

            if neighborhood < 1, !isPrimary {
                bandStyle.color = bandStyle.color.withAlphaComponent(
                    bandStyle.color.alphaComponent * neighborhood
                )
            }

            let markWidth = min(available, bandStyle.widthPoints + focus * 12)
            let markHeight = bandStyle.minHeight + focus * 2.2
            let magnetic = (pointerY.map { ($0 - entry.y) } ?? 0)
                * focus * (magneticCap / max(1, Self.proximityRadius))
            let markY = entry.y + max(-magneticCap, min(magneticCap, magnetic))
            let markX = bounds.midX - markWidth / 2
            let frame = CGRect(
                x: markX,
                y: markY - markHeight / 2,
                width: markWidth,
                height: markHeight
            )
            let glow: CGFloat = (!isCurrent || reduceMotion) ? 0 : CGFloat(Self.currentGlowOpacity)
            let mark = markLayers[index]
            if isCurrent { mark.shadowColor = styleSheet.railTickCurrent.cgColor }

            if animated && !reduceMotion {
                markSimulations[index].retarget(
                    frame: frame,
                    color: bandStyle.color.cgColor,
                    glow: glow,
                    settle: isCurrent && currentChanged
                )
            } else {
                markSimulations[index].snap(
                    frame: frame,
                    color: bandStyle.color.cgColor,
                    glow: glow
                )
            }
        }

        for mark in markLayers.dropFirst(entries.count) {
            mark.removeAllAnimations()
            mark.shadowOpacity = 0
            mark.isHidden = true
        }

        updatePipLayers(entries: entries, animated: animated)
        if animated && !reduceMotion {
            armRailDriver()
        } else {
            applySimulations()
        }
    }

    private func updatePipLayers(entries: [ResolvedMark], animated: Bool) {
        let contrast = styleSheet.increaseContrast
        var wanted: [(x: CGFloat, y: CGFloat, color: NSColor)] = []
        let diameter = Self.pipDiameter
        let restingHalf = Self.headingMarkWidth(level: 1) / 2

        for entry in entries where !entry.pip.isEmpty {
            var trailingEdge = bounds.midX - restingHalf - Self.pipLeadingGap
            var colors: [NSColor] = []
            if let change = entry.pip.change {
                colors.append(styleSheet.changeColor(change).withAlphaComponent(contrast ? 1 : 0.95))
            }
            if entry.pip.searchHit {
                colors.append(styleSheet.searchHit.withAlphaComponent(contrast ? 1 : 0.92))
            }
            for color in colors {
                wanted.append((
                    x: trailingEdge - diameter,
                    y: entry.y - diameter / 2,
                    color: color
                ))
                trailingEdge -= diameter + 2.5
            }
        }

        while pipLayers.count < wanted.count {
            let pip = CALayer()
            pip.cornerCurve = .continuous
            layer?.addSublayer(pip)
            pipLayers.append(pip)
        }
        if pipSimulations.count > wanted.count {
            pipSimulations.removeLast(pipSimulations.count - wanted.count)
        }
        for pip in pipLayers.dropFirst(wanted.count) {
            pip.isHidden = true
        }

        let releaseNow = !animated || styleSheet.reduceMotion
        for (index, target) in wanted.enumerated() {
            if index >= pipSimulations.count {
                pipSimulations.append(
                    PipSimulation(
                        centre: CGPoint(x: target.x, y: target.y),
                        diameter: diameter,
                        color: target.color.cgColor
                    )
                )
            }
            if releaseNow {
                pipSimulations[index].snap(
                    centre: CGPoint(x: target.x, y: target.y),
                    diameter: diameter,
                    color: target.color.cgColor
                )
            } else {
                pipSimulations[index].retarget(
                    centre: CGPoint(x: target.x, y: target.y),
                    diameter: diameter,
                    color: target.color.cgColor,
                    delay: Motion.previewStagger * CGFloat(index),
                    releaseNow: false
                )
            }
        }
    }


    private func armRailDriver() {
        guard window != nil, !styleSheet.reduceMotion else { return }
        armSprings()
    }

    /// One tick of the rail's whole physics channel.  `SpringSurfaceView` owns
    /// the driver lifecycle (window teardown, `deinit`); this file owns only
    /// what the springs do.
    public override func springTick(dt: CGFloat) -> Bool {
        var moving = breatheSpring.advance(dt: dt)
        for index in markSimulations.indices {
            moving = markSimulations[index].advance(dt: dt) || moving
        }
        for index in pipSimulations.indices {
            moving = pipSimulations[index].advance(dt: dt) || moving
        }
        return moving
    }

    public override func springApply() {
        applySimulations()
    }

    /// Live resize: the rail's marks are laid out against `bounds.height`, so
    /// a drag retargets every one of them on every AppKit frame.  Rebuilding
    /// unanimated puts each mark on its new seat immediately, which is what
    /// the reader dragging the window edge is asking for.
    public override func springsSettleImmediately() {
        updateMarkLayers(animated: false)
    }

    private func applySimulations() {
        let breathe = breatheSpring.value
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, mark) in markLayers.enumerated() {
            guard index < markSimulations.count else { continue }
            let sim = markSimulations[index]
            let stateless = sim.viewFrame
            let width = stateless.width * breathe
            mark.frame = CGRect(
                x: stateless.midX - width / 2,
                y: stateless.minY,
                width: width,
                height: stateless.height
            )
            mark.cornerRadius = stateless.height / 2
            mark.backgroundColor = sim.color.value.cgColor
            mark.isHidden = false
            let glow = sim.glow.value
            if glow > 0.01 {
                mark.shadowColor = styleSheet.railTickCurrent.cgColor
                mark.shadowOpacity = Float(glow)
                mark.shadowRadius = Self.currentGlowRadius
                mark.shadowOffset = .zero
            } else {
                mark.shadowOpacity = 0
                mark.shadowRadius = 0
            }
        }
        for (index, pip) in pipSimulations.enumerated() {
            guard index < pipLayers.count else { continue }
            let layer = pipLayers[index]
            let d = pip.diameter.value * breathe
            let position = pip.position
            layer.frame = CGRect(
                x: position.x - d / 2,
                y: position.y - d / 2,
                width: d,
                height: d
            )
            layer.cornerRadius = d / 2
            layer.backgroundColor = pip.currentColor.cgColor
            layer.isHidden = pip.currentColor.alphaComponent < 0.01
        }
        CATransaction.commit()
    }

    static func neighborhoodFactor(index: Int, hoveredIndex: Int?) -> CGFloat {
        guard let hoveredIndex else { return 1 }
        let distance = abs(index - hoveredIndex)
        if distance == 0 { return 1 }
        if distance <= neighborhoodLiftRadius { return 0.92 }
        return neighborhoodDim
    }

    public override func layout() {
        super.layout()
        updateMarkLayers(animated: false)
    }


    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    public override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        refreshTrackingArea(
            &trackingArea,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect]
        )
    }

    private func fraction(at point: NSPoint) -> CGFloat {
        guard bounds.height > 0 else { return 0 }
        let entries = resolvedStack(height: bounds.height)
        guard let first = entries.first, let last = entries.last else {
            let track = Self.trackRange(height: bounds.height, trackInset: trackInset)
            return min(1, max(0, (point.y - track.top) / max(1, track.bottom - track.top)))
        }
        if point.y <= first.y { return first.band.startFraction }
        if point.y >= last.y { return last.band.startFraction }
        if let nearest = entries.min(by: {
            abs($0.y - point.y) < abs($1.y - point.y)
        }), abs(nearest.y - point.y) <= Self.hoverActivationSlop {
            return nearest.band.startFraction
        }
        guard let upper = entries.firstIndex(where: { $0.y > point.y }), upper > 0 else {
            return last.band.startFraction
        }
        let low = entries[upper - 1]
        let high = entries[upper]
        let t = (point.y - low.y) / max(1, high.y - low.y)
        return low.band.startFraction
            + (high.band.startFraction - low.band.startFraction) * t
    }

    private func snapFraction(at point: NSPoint) -> CGFloat {
        let entries = resolvedStack(height: bounds.height)
        if let nearest = entries.min(by: { abs($0.y - point.y) < abs($1.y - point.y) }) {
            return nearest.band.startFraction
        }
        return fraction(at: point)
    }

    private func samplePointerVelocity(at y: CGFloat) {
        let now = CACurrentMediaTime()
        if let last = lastPointerSample {
            let dt = now - last.time
            if dt > 0.001 && dt < 0.25 {
                let raw = (y - last.y) / CGFloat(dt)
                pointerVelocityY = pointerVelocityY * 0.35 + raw * 0.65
            }
        }
        lastPointerSample = (y, now)
    }

    private func setRailBreathe(_ target: CGFloat, animated: Bool) {
        guard abs(breatheSpring.value - target) > 0.001 else { return }
        if animated && !styleSheet.reduceMotion {
            breatheSpring.target(target)
            armRailDriver()
        } else {
            breatheSpring.snap(to: target)
            applySimulations()
        }
    }

    private func performJumpPunch(at index: Int?) {
        guard let index, index < markSimulations.count else { return }
        markSimulations[index].frame.size.width.kick(Motion.jumpPunchKick)
        markSimulations[index].frame.size.height.kick(Motion.jumpPunchKick * 0.5)
        performRailHaptic()
        armRailDriver()
    }

    private func performRailHaptic() {
        guard !styleSheet.reduceMotion else { return }
        let now = CACurrentMediaTime()
        guard now - lastHapticTime >= Self.detentInterval else { return }
        lastHapticTime = now
        performHapticFeedback()
    }

    static func isDetentCrossing(from previous: Int?, to next: Int?) -> Bool {
        guard let next else { return false }
        return next != previous
    }

    private func updateHoveredBand(at point: NSPoint?, animated: Bool) {
        let nextIndex: Int?
        if let point, bounds.height > 0 {
            let positions = resolvedStack(height: bounds.height).map(\.y)
            nextIndex = Self.nextHoveredBandIndex(
                at: point.y,
                positions: positions,
                currentIndex: hoveredBandIndex,
                activationSlop: Self.hoverActivationSlop,
                dismissalSlop: Self.dismissalSlop(for: positions)
            )
        } else {
            nextIndex = nil
        }

        let indexChanged = nextIndex != hoveredBandIndex
        if Self.isDetentCrossing(from: hoveredBandIndex, to: nextIndex) {
            performRailHaptic()
        }
        hoveredBandIndex = nextIndex
        if indexChanged || point != nil || pointerLocation != nil {
            updateMarkLayers(animated: animated)
        }
    }

    func driveHoverForTesting(toY y: CGFloat) {
        updateHoveredBand(at: NSPoint(x: bounds.midX, y: y), animated: false)
    }

    var markPositionsForTesting: [CGFloat] {
        resolvedStack(height: bounds.height).map(\.y)
    }

    static func dismissalSlop(for positions: [CGFloat]) -> CGFloat {
        guard positions.count > 1 else { return hoverDismissalSlop }
        let smallestGap = zip(positions, positions.dropFirst())
            .map { $1 - $0 }
            .min() ?? hoverDismissalSlop
        return max(hoverDismissalSlop, smallestGap / 2)
    }

    static func nextHoveredBandIndex(
        at y: CGFloat,
        positions: [CGFloat],
        currentIndex: Int?,
        activationSlop: CGFloat,
        dismissalSlop: CGFloat
    ) -> Int? {
        guard let nearest = positions.indices.min(by: {
            abs(positions[$0] - y) < abs(positions[$1] - y)
        }) else { return nil }

        if let currentIndex,
           positions.indices.contains(currentIndex) {
            let currentDistance = abs(positions[currentIndex] - y)
            if currentDistance <= dismissalSlop { return currentIndex }
            if nearest == currentIndex { return nil }
        }
        return abs(positions[nearest] - y) <= activationSlop ? nearest : nil
    }

    public override func mouseDown(with event: NSEvent) {
        cancelPreviewHide()
        cancelOutlineShow()
        cancelOutlineHide()
        pointerIsInPreview = false
        pointerIsInOutline = false
        outline.dismiss()
        didDrag = false
        isScrubbing = false
        pointerVelocityY = 0
        lastPointerSample = nil
        let point = convert(event.locationInWindow, from: nil)
        mouseDownLocation = point
        pointerLocation = point
        samplePointerVelocity(at: point.y)
        updateHoveredBand(at: point, animated: true)
        showPreview(at: point, showsSnippet: true, interactive: false)
    }

    public override func mouseDragged(with event: NSEvent) {
        cancelPreviewHide()
        cancelOutlineShow()
        pointerIsInPreview = false
        pointerIsInOutline = false
        if outline.isVisible { outline.dismiss() }
        let point = convert(event.locationInWindow, from: nil)
        guard didDrag || mouseDownLocation.map({ Self.shouldBeginScrub(from: $0, to: point) }) == true else {
            pointerLocation = point
            updateHoveredBand(at: point, animated: true)
            showPreview(at: point, showsSnippet: true, interactive: false)
            return
        }
        didDrag = true
        isScrubbing = true
        pointerLocation = point
        samplePointerVelocity(at: point.y)
        scrub(to: event, showsSnippet: true, interactive: false)
    }

    public override func mouseUp(with event: NSEvent) {
        let wasDragging = didDrag
        mouseDownLocation = nil
        isScrubbing = false
        didDrag = false
        let point = convert(event.locationInWindow, from: nil)
        pointerLocation = point
        updateHoveredBand(at: point, animated: true)
        let target = wasDragging ? snapFraction(at: point) : fraction(at: point)
        delegate?.densityGutter(self, didRequestScrollToFraction: target)
        let punchIndex = resolvedStack(height: bounds.height).firstIndex {
            abs($0.band.startFraction - target) < 0.000_1
        } ?? hoveredBandIndex
        performJumpPunch(at: punchIndex)
        pointerVelocityY = 0
        lastPointerSample = nil
        if bounds.contains(point), hoveredBandIndex != nil {
            showPreview(at: point, showsSnippet: true)
        } else {
            cancelPreviewHide()
            preview.hide()
            updateHoveredBand(at: nil, animated: true)
            pointerLocation = nil
        }
        if wasDragging { needsDisplay = true }
    }

    public override func mouseMoved(with event: NSEvent) {
        guard !isScrubbing else { return }
        let point = convert(event.locationInWindow, from: nil)
        cancelPreviewHide()
        pointerIsInPreview = false
        pointerLocation = point
        samplePointerVelocity(at: point.y)
        updateHoveredBand(at: point, animated: true)
        guard hoveredBandIndex != nil else {
            previewWorkItem?.cancel()
            previewWorkItem = nil
            preview.hide()
            return
        }
        if preview.isVisible {
            showPreview(at: point, showsSnippet: true)
        } else {
            schedulePreview(at: point)
        }
    }

    public override func mouseEntered(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        cancelPreviewHide()
        pointerIsInPreview = false
        pointerLocation = point
        setRailBreathe(Self.breatheScale, animated: true)
        updateHoveredBand(at: point, animated: true)
        if hoveredBandIndex != nil {
            schedulePreview(at: point)
        }
    }

    public override func mouseExited(with event: NSEvent) {
        guard !isScrubbing else { return }
        previewWorkItem?.cancel()
        previewWorkItem = nil
        pointerLocation = nil
        pointerVelocityY = 0
        lastPointerSample = nil
        setRailBreathe(1, animated: true)
        updateMarkLayers(animated: true)
        guard preview.isVisible else {
            updateHoveredBand(at: nil, animated: true)
            return
        }
        schedulePreviewHide()
    }

    public func presentOutlineForKeyboard() {
        guard let window else { return }
        cancelPreviewHide()
        cancelOutlineShow()
        pointerIsInPreview = false
        preview.hide()
        outline.entries = outlineEntries
        outline.show(rightOf: self, over: window, keyboard: true)
    }

    private func schedulePreview(at point: NSPoint) {
        previewWorkItem?.cancel()
        cancelPreviewHide()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.window != nil else { return }
            guard self.pointerLocation == point else { return }
            guard self.bounds.contains(point), !self.bands.isEmpty,
                  self.hoveredBandIndex != nil else {
                self.preview.hide()
                return
            }
            self.showPreview(at: point, showsSnippet: true)
        }
        previewWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.hoverDwell, execute: work)
    }

    private func cancelOutlineShow() {
        outlineWorkItem?.cancel()
        outlineWorkItem = nil
    }

    private func schedulePreviewHide() {
        previewHideWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.pointerIsInPreview else { return }
            self.preview.hide()
            self.updateHoveredBand(at: nil, animated: true)
            self.pointerLocation = nil
        }
        previewHideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.previewExitDelay, execute: work)
    }

    private func cancelPreviewHide() {
        previewHideWorkItem?.cancel()
        previewHideWorkItem = nil
    }

    private func scheduleOutlineHide() {
        outlineHideWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.pointerIsInOutline else { return }
            self.outline.dismiss()
        }
        outlineHideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + DensityOutlineWindow.hideDelay, execute: work)
    }

    private func cancelOutlineHide() {
        outlineHideWorkItem?.cancel()
        outlineHideWorkItem = nil
    }

    private func scrub(to event: NSEvent, showsSnippet: Bool, interactive: Bool) {
        let point = convert(event.locationInWindow, from: nil)
        updateHoveredBand(at: point, animated: true)
        delegate?.densityGutter(self, didRequestScrollToFraction: fraction(at: point))
        showPreview(at: point, showsSnippet: showsSnippet, interactive: interactive)
    }

    private func showPreview(
        at point: NSPoint,
        showsSnippet: Bool,
        interactive: Bool = true
    ) {
        guard isScrubbing || hoveredBandIndex != nil else {
            preview.hide()
            return
        }
        guard let window, let content = delegate?.densityGutter(self, previewAtFraction: fraction(at: point)) else {
            preview.hide()
            return
        }
        let rail = window.convertToScreen(convert(bounds, to: nil))
        let pointer = window.convertPoint(toScreen: convert(point, to: nil))
        let maximumTrailingX: CGFloat? = {
            guard let container = superview as? MarkdownContainerView,
                  container.leadingAccessory === self else { return nil }
            let textOrigin = container.scrollView.frame.minX
                + container.scrollView.contentInsets.left
                + RenderMetrics.revealSlack
            let boundary = container.convert(
                NSPoint(x: textOrigin - 12, y: container.bounds.minY),
                to: nil
            )
            return window.convertPoint(toScreen: boundary).x
        }()
        preview.show(
            title: content.title,
            snippet: showsSnippet ? content.snippet : "",
            footer: content.context.isEmpty ? metricsSummary : content.context,
            beside: rail,
            pointerY: pointer.y,
            over: window,
            maximumTrailingX: maximumTrailingX,
            reduceMotion: styleSheet.reduceMotion,
            interactive: interactive,
            allowContentOverlap: allowsPreviewContentOverlap
        )
    }

    func containerGeometryDidChange() {
        guard preview.isVisible else { return }
        guard let point = pointerLocation, bounds.contains(point), hoveredBandIndex != nil else {
            preview.hide(immediately: true)
            return
        }
        showPreview(at: point, showsSnippet: true, interactive: mouseDownLocation == nil)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            previewWorkItem?.cancel()
            previewWorkItem = nil
            cancelPreviewHide()
            cancelOutlineShow()
            cancelOutlineHide()
            parkSprings()
            breatheSpring.snap(to: 1)
            pointerLocation = nil
            pointerVelocityY = 0
            lastPointerSample = nil
            pointerIsInPreview = false
            pointerIsInOutline = false
            preview.hide()
            outline.dismiss()
            updateHoveredBand(at: nil, animated: false)
        }
    }


    /// Builds bands from a parsed document plus overlays.  Static so the Quick
    /// Look extension can reuse it (§10) without instantiating a view.
    public static func bands(
        for document: ParsedDocument,
        changes: [(ChangeKind, NSRange)],
        searchHits: [NSRange]
    ) -> [DensityBand] {
        let length = CGFloat(max(1, document.length))
        func band(_ kind: DensityBand.Kind, _ range: NSRange) -> DensityBand {
            let start = min(1, max(0, CGFloat(range.location) / length))
            let end = min(1, max(start, CGFloat(range.upperBound) / length))
            return DensityBand(kind: kind, startFraction: start, endFraction: end)
        }

        var result: [DensityBand] = []
        document.root.walkPruning { block in
            switch block.content {
            case .heading(let level):
                result.append(band(.heading(level: level), block.range))
                return false
            case .codeBlock:
                result.append(band(.codeBlock, block.range))
                return false
            case .mermaid:
                result.append(band(.image, block.range))
                return false
            case .mathBlock:
                result.append(band(.math, block.range))
                return false
            case .table:
                result.append(band(.table, block.range))
                return false
            case .callout:
                result.append(band(.callout, block.range))
                return false
            case .list:
                guard containsCheckbox(block) else { return true }
                result.append(band(.taskList, block.range))
                return false
            case .paragraph:
                if containsImage(block) { result.append(band(.image, block.range)) }
                return false
            default:
                return true
            }
        }

        for (kind, range) in changes { result.append(band(.change(kind), range)) }
        for hit in searchHits { result.append(band(.searchHit, hit)) }
        return result
    }

    private static func containsCheckbox(_ block: MDBlock) -> Bool {
        block.children.contains { child in
            if case .listItem(_, let checkbox) = child.content { return checkbox != nil }
            return false
        }
    }

    private static func containsImage(_ block: MDBlock) -> Bool {
        var found = false
        for inline in block.inlines {
            inline.walk { span in
                if case .image = span.kind { found = true }
            }
            if found { break }
        }
        return found
    }
}
