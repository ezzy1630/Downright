import AppKit
import MarkdownCore

public enum RenderMode: String, Codable, Sendable, CaseIterable {
    case read, live, source

    public static let userFacingModes: [RenderMode] = [.live, .source]

    public var normalizedForEditing: RenderMode {
        self == .read ? .live : self
    }

    public var title: String {
        switch self {
        case .read: return "Read"
        case .live: return "Document"
        case .source: return "Source"
        }
    }

    public var policy: DecorationPolicy {
        switch self {
        case .read:
            return DecorationPolicy(
                showsInsertionPoint: false, hidesBlockMarkers: true, hidesInlineMarkers: true,
                revealsAtCaret: false, showsGutterMarkers: false, highlightsMarkers: false,
                rendersFragments: true, collapsesLongCodeBlocks: true
            )
        case .live:
            return DecorationPolicy(
                showsInsertionPoint: true, hidesBlockMarkers: true, hidesInlineMarkers: true,
                revealsAtCaret: true, showsGutterMarkers: true, highlightsMarkers: false,
                rendersFragments: true, collapsesLongCodeBlocks: false
            )
        case .source:
            return DecorationPolicy(
                showsInsertionPoint: true, hidesBlockMarkers: false, hidesInlineMarkers: false,
                revealsAtCaret: false, showsGutterMarkers: false, highlightsMarkers: true,
                rendersFragments: false, collapsesLongCodeBlocks: false
            )
        }
    }
}

public enum SourceFocus: Equatable, Sendable {
    case none
    case scoped(NSRange)
    case document

    public var range: NSRange? {
        guard case .scoped(let range) = self else { return nil }
        return range
    }
}

public struct DecorationPolicy: Sendable, Equatable {
    public var showsInsertionPoint: Bool
    public var hidesBlockMarkers: Bool
    public var hidesInlineMarkers: Bool
    public var revealsAtCaret: Bool
    public var revealsAtAllCursors: Bool
    public var showsGutterMarkers: Bool
    public var highlightsMarkers: Bool
    public var rendersFragments: Bool
    public var collapsesLongCodeBlocks: Bool

    public init(
        showsInsertionPoint: Bool, hidesBlockMarkers: Bool, hidesInlineMarkers: Bool,
        revealsAtCaret: Bool, showsGutterMarkers: Bool, highlightsMarkers: Bool,
        rendersFragments: Bool, collapsesLongCodeBlocks: Bool,
        revealsAtAllCursors: Bool = false
    ) {
        self.showsInsertionPoint = showsInsertionPoint
        self.hidesBlockMarkers = hidesBlockMarkers
        self.hidesInlineMarkers = hidesInlineMarkers
        self.revealsAtCaret = revealsAtCaret
        self.revealsAtAllCursors = revealsAtAllCursors
        self.showsGutterMarkers = showsGutterMarkers
        self.highlightsMarkers = highlightsMarkers
        self.rendersFragments = rendersFragments
        self.collapsesLongCodeBlocks = collapsesLongCodeBlocks
    }
}

public enum MarkdownRevealPolicy: String, Codable, Sendable, CaseIterable {
    case never
    case primaryCaret
    case allCursors
}

public struct MarkdownRenderConfiguration: Codable, Sendable, Equatable {
    public var showInvisibles: Bool
    public var revealPolicy: MarkdownRevealPolicy
    public var typographicSubstitution: Bool
    public var typewriterScrolling: Bool
    public var reflowHardWrappedParagraphs: Bool
    public var preserveSoftLineBreaks: Bool
    public var keepTablesRendered: Bool
    public var largeFileThresholdMegabytes: Int {
        didSet { largeFileThresholdMegabytes = min(1024, max(1, largeFileThresholdMegabytes)) }
    }
    public var codeCollapseThreshold: Int {
        didSet { codeCollapseThreshold = min(10_000, max(1, codeCollapseThreshold)) }
    }

    public init(
        showInvisibles: Bool = false,
        revealPolicy: MarkdownRevealPolicy = .primaryCaret,
        typographicSubstitution: Bool = false,
        typewriterScrolling: Bool = false,
        reflowHardWrappedParagraphs: Bool = true,
        preserveSoftLineBreaks: Bool = false,
        keepTablesRendered: Bool = false,
        codeCollapseThreshold: Int = RenderMetrics.codeCollapseLineCount,
        largeFileThresholdMegabytes: Int = 5
    ) {
        self.showInvisibles = showInvisibles
        self.revealPolicy = revealPolicy
        self.typographicSubstitution = typographicSubstitution
        self.typewriterScrolling = typewriterScrolling
        self.reflowHardWrappedParagraphs = reflowHardWrappedParagraphs
        self.preserveSoftLineBreaks = preserveSoftLineBreaks
        self.keepTablesRendered = keepTablesRendered
        self.codeCollapseThreshold = min(10_000, max(1, codeCollapseThreshold))
        self.largeFileThresholdMegabytes = min(1024, max(1, largeFileThresholdMegabytes))
    }
}

// All decoration is carried as attributes on the text storage.  The §14 warning
// about TextKit 2 rendering attributes being unreliable is taken literally:
// nothing dynamic goes through `NSTextLayoutManager.addRenderingAttribute`.

extension NSAttributedString.Key {
    public static let drHidden = NSAttributedString.Key("drHidden")
    public static let drMarker = NSAttributedString.Key("drMarker")
    public static let drFragment = NSAttributedString.Key("drFragment")
    public static let drHeading = NSAttributedString.Key("drHeading")
    public static let drLink = NSAttributedString.Key("drLink")
    public static let drPathToken = NSAttributedString.Key("drPathToken")
    public static let drPathExists = NSAttributedString.Key("drPathExists")
    public static let drCheckbox = NSAttributedString.Key("drCheckbox")
    public static let drChange = NSAttributedString.Key("drChange")
    public static let drChangeGhost = NSAttributedString.Key("drChangeGhost")
    public static let drReference = NSAttributedString.Key("drReference")
    public static let drInlineImageHeight = NSAttributedString.Key("drInlineImageHeight")
    public static let drElided = NSAttributedString.Key("drElided")
    public static let drGutterMarker = NSAttributedString.Key("drGutterMarker")
    public static let drSearchHit = NSAttributedString.Key("drSearchHit")
    public static let drCurrentSearchHit = NSAttributedString.Key("drCurrentSearchHit")
    public static let drSpeechHighlight = NSAttributedString.Key("drSpeechHighlight")
    public static let drInlineCode = NSAttributedString.Key("drInlineCode")
    public static let drSourceFocus = NSAttributedString.Key("drSourceFocus")
    public static let drInvisible = NSAttributedString.Key("drInvisible")
}

public enum FragmentKind: String, Sendable {
    case codeBlock, collapsedCodeBlock, table, inlineMath, blockMath, mermaid, plantUML, image, thematicBreak, frontMatter, callout, listOrnament

    public var replacesGlyphs: Bool {
        switch self {
        case .table, .collapsedCodeBlock, .blockMath, .mermaid, .plantUML, .image, .thematicBreak, .frontMatter:
            return true
        case .codeBlock, .callout, .listOrnament, .inlineMath:
            return false
        }
    }
}

public final class FragmentPayload: NSObject {
    public let kind: FragmentKind
    public var sourceRange: NSRange
    public let blockIdentity: BlockIdentity
    public let detail: String
    public var tableData: TableData?
    var codeContentRange: NSRange?
    var imageSyntaxRange: NSRange?
    public var isCollapsed: Bool = false
    var parsedBlockHash: UInt64?

    public init(kind: FragmentKind, sourceRange: NSRange, blockIdentity: BlockIdentity, detail: String) {
        self.kind = kind
        self.sourceRange = sourceRange
        self.blockIdentity = blockIdentity
        self.detail = detail
    }

    /// `NSTextStorage` moves the attribute run itself when characters are
    /// inserted or removed. The object stored in that run is a reference type,
    /// though, so its ranges do not move with it. A length-changing edit above
    /// a table therefore used to leave the table drawing from the old offsets:
    /// leading cell text disappeared and trailing Markdown markers leaked.
    public func projectSourceRanges(across edit: NSRange, insertedLength: Int) {
        sourceRange = Self.project(sourceRange, across: edit, insertedLength: insertedLength)
        if let codeContentRange {
            self.codeContentRange = Self.project(codeContentRange, across: edit, insertedLength: insertedLength)
        }
        if let imageSyntaxRange {
            self.imageSyntaxRange = Self.project(imageSyntaxRange, across: edit, insertedLength: insertedLength)
        }
        guard var tableData else { return }
        tableData.delimiterRange = Self.project(
            tableData.delimiterRange, across: edit, insertedLength: insertedLength
        )
        tableData.rows = tableData.rows.map { row in
            TableRow(
                range: Self.project(row.range, across: edit, insertedLength: insertedLength),
                cells: row.cells.map { cell in
                    TableCell(
                        range: Self.project(cell.range, across: edit, insertedLength: insertedLength),
                        contentRange: Self.project(
                            cell.contentRange, across: edit, insertedLength: insertedLength
                        ),
                        inlines: cell.inlines.map {
                            Self.project($0, across: edit, insertedLength: insertedLength)
                        }
                    )
                },
                isHeader: row.isHeader
            )
        }
        self.tableData = tableData
    }

    private static func project(
        _ span: InlineSpan,
        across edit: NSRange,
        insertedLength: Int
    ) -> InlineSpan {
        InlineSpan(
            kind: span.kind,
            range: project(span.range, across: edit, insertedLength: insertedLength),
            contentRange: project(span.contentRange, across: edit, insertedLength: insertedLength),
            leadingMarkerRange: span.leadingMarkerRange.map {
                project($0, across: edit, insertedLength: insertedLength)
            },
            trailingMarkerRange: span.trailingMarkerRange.map {
                project($0, across: edit, insertedLength: insertedLength)
            },
            children: span.children.map {
                project($0, across: edit, insertedLength: insertedLength)
            }
        )
    }

    private static func project(
        _ range: NSRange,
        across edit: NSRange,
        insertedLength: Int
    ) -> NSRange {
        let delta = insertedLength - edit.length
        if range.upperBound <= edit.location { return range }
        if range.location >= edit.upperBound {
            return NSRange(location: max(0, range.location + delta), length: range.length)
        }

        let prefix = max(0, edit.location - range.location)
        let suffix = max(0, range.upperBound - edit.upperBound)
        let location = min(range.location, edit.location)
        return NSRange(location: location, length: prefix + insertedLength + suffix)
    }
}

public struct ThemeColor: Codable, Sendable, Equatable {
    public var raw: String

    public init(_ raw: String) { self.raw = raw }
    public init(from decoder: Decoder) throws {
        raw = try decoder.singleValueContainer().decode(String.self)
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(raw)
    }

    public func resolved() -> NSColor {
        if raw.hasPrefix("system:") {
            let name = String(raw.dropFirst("system:".count))
            if let c = NSColor.systemColorNamed(name) { return c }
            return .labelColor
        }
        return NSColor(hexString: raw) ?? .labelColor
    }
}

public enum ThemeAppearance: String, Codable, Sendable {
    case light, dark, auto
}

public struct ThemePalette: Codable, Sendable, Equatable {
    public var background: ThemeColor
    public var surface: ThemeColor
    public var text: ThemeColor
    public var textSecondary: ThemeColor
    public var textFaint: ThemeColor
    public var heading: ThemeColor
    public var marker: ThemeColor
    public var accent: ThemeColor
    public var link: ThemeColor
    public var rule: ThemeColor
    public var selection: ThemeColor
    public var codeBackground: ThemeColor
    public var inlineCodeBackground: ThemeColor
    public var codeRule: ThemeColor
    public var railTick: ThemeColor
    public var railTickCurrent: ThemeColor
    public var quoteRule: ThemeColor
    public var changeAdded: ThemeColor
    public var changeRemoved: ThemeColor
    public var changeModified: ThemeColor
    public var pathMissing: ThemeColor
    public var searchHit: ThemeColor
    public var searchHitCurrent: ThemeColor
    public var calloutNote: ThemeColor
    public var calloutWarning: ThemeColor
    public var calloutSuccess: ThemeColor
    public var calloutDanger: ThemeColor
    public var calloutImportant: ThemeColor?
}

public struct CodeTheme: Codable, Sendable, Equatable {
    public var keyword: ThemeColor
    public var string: ThemeColor
    public var number: ThemeColor
    public var comment: ThemeColor
    public var type: ThemeColor
    public var function: ThemeColor
    public var variable: ThemeColor
    public var constant: ThemeColor
    public var `operator`: ThemeColor
    public var punctuation: ThemeColor
    public var attribute: ThemeColor
    public var diffAdded: ThemeColor
    public var diffRemoved: ThemeColor
    public var diffHeader: ThemeColor
}

public struct TypographyConfig: Codable, Sendable, Equatable {
    public static let measureRange: ClosedRange<CGFloat> = 60...120
    public static let fullWidthMeasure: CGFloat = 1000
    public static let measureChoices = Array(60...120).map(CGFloat.init) + [fullWidthMeasure]

    public static func measureTitle(_ value: CGFloat) -> String {
        value == fullWidthMeasure ? "Full width" : "\(Int(clampedMeasureCharacters(value))) characters"
    }

    public static func clampedMeasureCharacters(_ value: CGFloat) -> CGFloat {
        guard value.isFinite else { return 70 }
        if value == fullWidthMeasure { return fullWidthMeasure }
        return min(measureRange.upperBound, max(measureRange.lowerBound, value))
    }

    public enum BodyPreset: String, Codable, Sendable, CaseIterable {
        case reading
        case working

        public var title: String { self == .reading ? "Reading" : "Working" }
    }

    public var customBodyFamily: String? {
        guard let family = bodyFamily?.trimmingCharacters(in: .whitespacesAndNewlines),
              !family.isEmpty else { return nil }
        return family
    }

    public var preset: BodyPreset
    public var bodyFamily: String?
    public var bodySize: CGFloat
    public var scaleRatio: CGFloat
    public var lineHeightMultiple: CGFloat
    public var measureCharacters: CGFloat
    public var monoFamily: String
    public var monoSizeAdjust: CGFloat
    public var monoLigatures: Bool
    public var opticalMargins: Bool
    public var mathScale: CGFloat

    public static let `default` = TypographyConfig(
        preset: .reading, bodySize: 16, scaleRatio: 1.25, lineHeightMultiple: 1.6,
        measureCharacters: 70, monoFamily: "SF Mono", monoSizeAdjust: 0.88,
        monoLigatures: false, opticalMargins: true, mathScale: 1.0
    )
}

public struct Theme: Codable, Sendable, Equatable {
    public var name: String
    public var appearance: ThemeAppearance
    public var palette: ThemePalette
    public var code: CodeTheme
    public var typography: TypographyConfig

    public init(name: String, appearance: ThemeAppearance, palette: ThemePalette, code: CodeTheme, typography: TypographyConfig) {
        self.name = name
        self.appearance = appearance
        self.palette = palette
        self.code = code
        self.typography = typography
    }
}

extension NSColor {
    public convenience init?(hexString: String) {
        var s = hexString.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6 || s.count == 8, let v = UInt64(s, radix: 16) else { return nil }
        let hasAlpha = s.count == 8
        let r = CGFloat((v >> (hasAlpha ? 24 : 16)) & 0xFF) / 255
        let g = CGFloat((v >> (hasAlpha ? 16 : 8)) & 0xFF) / 255
        let b = CGFloat((v >> (hasAlpha ? 8 : 0)) & 0xFF) / 255
        let a = hasAlpha ? CGFloat(v & 0xFF) / 255 : 1
        self.init(srgbRed: r, green: g, blue: b, alpha: a)
    }

    static func systemColorNamed(_ name: String) -> NSColor? {
        switch name {
        case "label", "labelColor": return .labelColor
        case "secondaryLabel", "secondaryLabelColor": return .secondaryLabelColor
        case "tertiaryLabel", "tertiaryLabelColor": return .tertiaryLabelColor
        case "quaternaryLabel", "quaternaryLabelColor": return .quaternaryLabelColor
        case "textBackground", "textBackgroundColor": return .textBackgroundColor
        case "controlBackground", "controlBackgroundColor": return .controlBackgroundColor
        case "underPageBackground", "underPageBackgroundColor": return .underPageBackgroundColor
        case "accent", "controlAccentColor": return .controlAccentColor
        case "selectedTextBackground", "selectedTextBackgroundColor": return .selectedTextBackgroundColor
        case "separator", "separatorColor": return .separatorColor
        case "link", "linkColor": return .linkColor
        case "systemRed": return .systemRed
        case "systemGreen": return .systemGreen
        case "systemBlue": return .systemBlue
        case "systemOrange": return .systemOrange
        case "systemYellow": return .systemYellow
        case "systemPurple": return .systemPurple
        case "systemTeal": return .systemTeal
        case "systemPink": return .systemPink
        case "systemGray": return .systemGray
        default: return nil
        }
    }
}
