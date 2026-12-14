import AppKit
import CoreText
import MarkdownCore

public struct StyleSheet {
    public var theme: Theme
    public var revision: Int
    /// The concrete appearance used to snapshot every dynamic colour below.
    /// Detached child windows do not inherit their document window's
    /// appearance reliably, so chrome such as the density preview needs this
    /// same value to resolve native drawing and controls consistently.
    public let appearance: NSAppearance

    private let body: NSFont
    private let headings: [NSFont]
    private let mono: NSFont
    private let emphasis: [NSFont]  // indexed by `emphasisIndex(bold:italic:)`

    public let baselineGrid: CGFloat
    public let lineHeight: CGFloat
    public let averageCharacterWidth: CGFloat
    public let measureWidth: CGFloat
    public let mathPointSize: CGFloat

    public var background: NSColor
    public var surface: NSColor
    public var text: NSColor
    public var textSecondary: NSColor
    public var textFaint: NSColor
    public var marker: NSColor
    public var accent: NSColor
    public var link: NSColor
    public var rule: NSColor
    public var codeBackground: NSColor
    public var inlineCodeBackground: NSColor
    public var codeRule: NSColor
    public var railTick: NSColor
    public var railTickCurrent: NSColor
    public var quoteRule: NSColor
    public var pathMissing: NSColor
    public var searchHit: NSColor
    public var searchHitCurrent: NSColor
    public var selection: NSColor

    public var selectionText: NSColor {
        let field = ColorResolver.blend(background, selection, selection.alphaComponent)
        return Self.contrastRatio(.black, field) >= Self.contrastRatio(.white, field) ? .black : .white
    }

    private let startActionAccent: NSColor

    public var startWindowPrimaryAction: NSColor {
        for step in 4...14 {
            let amount = CGFloat(step) * 0.05
            let candidate = startActionAccent.blended(withFraction: amount, of: .black)
                ?? startActionAccent
            if Self.contrastRatio(.white, candidate) >= 5.2 { return candidate }
        }
        return NSColor(calibratedRed: 0.08, green: 0.28, blue: 0.58, alpha: 1)
    }

    private let headingColors: [NSColor]
    private let calloutColors: [NSColor]      // note, warning, success, danger, important
    private let changeColors: [NSColor]       // added, removed, modified
    private let codeColors: [SyntaxToken: NSColor]

    public let reduceMotion: Bool
    public let increaseContrast: Bool
    public let reduceTransparency: Bool

    public init(
        theme: Theme,
        appearance: NSAppearance,
        reduceMotionOverride: Bool? = nil
    ) {
        self.theme = theme
        self.revision = ThemeStore.shared.revision
        self.appearance = appearance

        let workspace = NSWorkspace.shared
        reduceMotion = reduceMotionOverride ?? workspace.accessibilityDisplayShouldReduceMotion
        increaseContrast = workspace.accessibilityDisplayShouldIncreaseContrast
        reduceTransparency = workspace.accessibilityDisplayShouldReduceTransparency

        let typography = theme.typography

        let bodyFont = StyleSheet.proseFont(
            typography: typography, size: typography.bodySize, weight: .regular
        )
        body = bodyFont
        headings = (1...6).map { level in
            let weight: NSFont.Weight = level <= 3
                ? .bold
                : (level == 6 ? .medium : .semibold)
            let font = StyleSheet.proseFont(
                typography: typography,
                size: StyleSheet.headingSize(level: level, typography: typography),
                weight: weight
            )
            return level == 6 ? StyleSheet.applying(bold: false, italic: true, to: font) : font
        }
        mono = StyleSheet.monoFont(
            family: typography.monoFamily,
            size: StyleSheet.monoPointSize(typography: typography),
            ligatures: typography.monoLigatures
        )
        emphasis = [
            bodyFont,
            StyleSheet.applying(bold: true, italic: false, to: bodyFont),
            StyleSheet.applying(bold: false, italic: true, to: bodyFont),
            StyleSheet.applying(bold: true, italic: true, to: bodyFont),
        ]

        let idealLineHeight = typography.bodySize * typography.lineHeightMultiple
        let grid = max(2, (idealLineHeight / 2).rounded() / 2)
        baselineGrid = grid
        lineHeight = grid * 4
        let advance = StyleSheet.averageCharacterWidth(of: bodyFont)
        averageCharacterWidth = advance
        measureWidth = advance * TypographyConfig.clampedMeasureCharacters(typography.measureCharacters)
        mathPointSize = StyleSheet.mathPointSize(body: bodyFont, typography: typography)

        let palette = theme.palette
        let resolver = ColorResolver(appearance: appearance)
        let resolvedText = resolver.resolve(palette.text)
        let boost = increaseContrast
        startActionAccent = resolver.resolve(ThemeColor("system:systemBlue"))

        background = resolver.resolve(palette.background)
        surface = resolver.resolve(palette.surface)
        text = resolvedText
        textSecondary = resolver.resolve(palette.textSecondary, towards: resolvedText, if: boost)
        textFaint = resolver.resolve(palette.textFaint, towards: resolvedText, if: boost)
        marker = resolver.resolve(palette.marker, towards: resolvedText, if: boost)
        accent = resolver.resolve(palette.accent)
        link = resolver.resolve(palette.link)
        rule = resolver.resolve(palette.rule, towards: resolvedText, if: boost)
        codeBackground = resolver.resolve(palette.codeBackground)
        inlineCodeBackground = resolver.resolve(palette.inlineCodeBackground)
        codeRule = resolver.resolve(palette.codeRule, towards: resolvedText, if: boost)
        railTick = resolver.resolve(palette.railTick, towards: resolvedText, if: boost)
        railTickCurrent = resolver.resolve(palette.railTickCurrent, towards: resolvedText, if: boost)
        quoteRule = resolver.resolve(palette.quoteRule, towards: resolvedText, if: boost)
        pathMissing = resolver.resolve(palette.pathMissing)
        searchHit = resolver.resolve(palette.searchHit)
        searchHitCurrent = resolver.resolve(palette.searchHitCurrent)
        selection = resolver.resolve(palette.selection)

        let headingBase = resolver.resolve(palette.heading)
        headingColors = (1...6).map { level in
            guard level > 3 else { return headingBase }
            return ColorResolver.blend(headingBase, resolver.resolve(palette.textSecondary), CGFloat(level - 3) / 4)
        }
        calloutColors = [
            resolver.resolve(palette.calloutNote),
            resolver.resolve(palette.calloutWarning),
            resolver.resolve(palette.calloutSuccess),
            resolver.resolve(palette.calloutDanger),
            resolver.resolve(palette.calloutImportant ?? palette.calloutDanger),
        ]
        changeColors = [
            resolver.resolve(palette.changeAdded),
            resolver.resolve(palette.changeRemoved),
            resolver.resolve(palette.changeModified),
        ]
        codeColors = StyleSheet.codeColors(theme.code, text: resolvedText, resolver: resolver)
    }

    public func bodyFont() -> NSFont { body }

    public func headingFont(level: Int) -> NSFont { headings[StyleSheet.clampLevel(level) - 1] }

    public func monoFont(size: CGFloat? = nil) -> NSFont {
        guard let size, size != mono.pointSize else { return mono }
        return NSFont(descriptor: mono.fontDescriptor, size: size) ?? mono
    }

    /// Attributes rather than just a font, because a ligature *toggle* is not
    /// purely a font property: `NSAttributedString.Key.ligature` is what
    /// actually suppresses them at layout time, and the font feature settings
    /// are what suppress the programming ligatures (`calt`) that faces like
    /// Fira Code deliver outside the standard ligature feature.
    public func monoFontAttributes(size: CGFloat? = nil) -> [NSAttributedString.Key: Any] {
        [.font: monoFont(size: size), .ligature: theme.typography.monoLigatures ? 1 : 0]
    }

    public func emphasisFont(bold: Bool, italic: Bool) -> NSFont {
        emphasis[(bold ? 1 : 0) + (italic ? 2 : 0)]
    }

    private static let headingExponents: [CGFloat] = [3, 2, 1.25, 0.5, -0.5, -0.75]

    static func headingSize(level: Int, typography: TypographyConfig) -> CGFloat {
        let exponent = headingExponents[clampLevel(level) - 1]
        return typography.bodySize * pow(typography.scaleRatio, exponent)
    }

    public func headingSpacing(level: Int) -> (before: CGFloat, after: CGFloat) {
        let before: [CGFloat] = [6, 6, 6, 3, 3, 3]
        let after: [CGFloat] = [2, 2, 2, 1, 1, 1]
        let index = StyleSheet.clampLevel(level) - 1
        return (before[index] * baselineGrid, after[index] * baselineGrid)
    }

    private static func clampLevel(_ level: Int) -> Int { min(6, max(1, level)) }

    static func proseFont(typography: TypographyConfig, size: CGFloat, weight: NSFont.Weight) -> NSFont {
        let face = typography.customBodyFamily.flatMap { familyFont(family: $0, size: size, weight: weight) }
            ?? systemFont(preset: typography.preset, size: size, weight: weight)
        return fallingBackToSystemFont(face, weight: weight)
    }

    /// Characters a face lacks come from SF at the same size and weight.  New
    /// York has ¹²³ but none of ⁰ or ⁴–⁹; the system cascade found those in a
    /// face that set them small, low and full-width beside the others.
    private static func fallingBackToSystemFont(_ font: NSFont, weight: NSFont.Weight) -> NSFont {
        let system = NSFont.systemFont(ofSize: font.pointSize, weight: weight)
        guard font.fontName != system.fontName else { return font }
        let descriptor = font.fontDescriptor.addingAttributes([.cascadeList: [system.fontDescriptor]])
        return NSFont(descriptor: descriptor, size: font.pointSize) ?? font
    }

    static func familyFont(family: String, size: CGFloat, weight: NSFont.Weight) -> NSFont? {
        let descriptor = NSFontDescriptor(fontAttributes: [
            .family: family,
            .traits: [NSFontDescriptor.TraitKey.weight: weight.rawValue],
        ])
        guard let font = NSFont(descriptor: descriptor, size: size), font.familyName == family else {
            return nil
        }
        guard font.fontDescriptor.symbolicTraits.contains(.italic) else { return font }
        let traits = font.fontDescriptor.symbolicTraits.subtracting(.italic)
        if let upright = NSFont(descriptor: font.fontDescriptor.withSymbolicTraits(traits), size: size),
           upright.familyName == family,
           !upright.fontDescriptor.symbolicTraits.contains(.italic) {
            return upright
        }
        return font
    }

    private static func systemFont(preset: TypographyConfig.BodyPreset, size: CGFloat, weight: NSFont.Weight) -> NSFont {
        let base = NSFont.systemFont(ofSize: size, weight: weight)
        guard preset == .reading else { return base }  // Working = SF Pro Text
        // Reading = New York, reached through the descriptor's serif design
        // rather than by family name, so it tracks whatever Apple ships.
        guard let descriptor = base.fontDescriptor.withDesign(.serif),
              let serif = NSFont(descriptor: descriptor, size: size)
        else { return base }
        return serif
    }

    private static func monoFont(family: String, size: CGFloat, ligatures: Bool) -> NSFont {
        // SF Mono is often not installed as a named family; macOS exposes it
        // only as the system monospaced face.  The chain is: configured face,
        // SF Mono under both of its names, then the system monospaced face
        // (which is SF Mono).  Menlo is never reached by name, so the default
        // renders in SF Mono everywhere, as DESIGN.md specifies.
        let candidates = [family, "SF Mono", "SFMono-Regular"]
        var resolved: NSFont?
        for name in candidates where !name.isEmpty {
            if let font = NSFont(name: name, size: size) { resolved = font; break }
        }
        let font = resolved ?? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        return applyingLigatures(ligatures, to: font)
    }

    private static func applyingLigatures(_ enabled: Bool, to font: NSFont) -> NSFont {
        guard !enabled else { return font }
        let settings: [[NSFontDescriptor.FeatureKey: Int]] = [
            [.typeIdentifier: Int(kLigaturesType), .selectorIdentifier: Int(kCommonLigaturesOffSelector)],
            [.typeIdentifier: Int(kLigaturesType), .selectorIdentifier: Int(kRareLigaturesOffSelector)],
            [.typeIdentifier: Int(kContextualAlternatesType), .selectorIdentifier: Int(kContextualAlternatesOffSelector)],
        ]
        let descriptor = font.fontDescriptor.addingAttributes([.featureSettings: settings])
        return NSFont(descriptor: descriptor, size: font.pointSize) ?? font
    }

    static func applying(bold: Bool, italic: Bool, to font: NSFont) -> NSFont {
        guard bold || italic else { return font }
        func adding(_ trait: NSFontDescriptor.SymbolicTraits, to font: NSFont) -> NSFont? {
            let traits = font.fontDescriptor.symbolicTraits.union(trait)
            guard let result = NSFont(descriptor: font.fontDescriptor.withSymbolicTraits(traits), size: font.pointSize),
                  result.familyName == font.familyName,
                  result.fontDescriptor.symbolicTraits.contains(trait)
            else { return nil }
            return result
        }
        var wanted: NSFontDescriptor.SymbolicTraits = []
        if bold { wanted.insert(.bold) }
        if italic { wanted.insert(.italic) }
        if let exact = adding(wanted, to: font) { return exact }

        var result = font
        if bold, let bolder = adding(.bold, to: result) { result = bolder }
        if italic {
            result = adding(.italic, to: result) ?? oblique(result)
        }
        return result
    }

    static func isItalic(_ font: NSFont) -> Bool {
        font.fontDescriptor.symbolicTraits.contains(.italic) || CTFontGetMatrix(font as CTFont).c != 0
    }

    static func resized(_ font: NSFont, to size: CGFloat) -> NSFont {
        let resized = font.withSize(size)
        return CTFontGetMatrix(font as CTFont).c != 0 ? oblique(resized) : resized
    }

    private static func oblique(_ font: NSFont) -> NSFont {
        let size = font.pointSize
        let skew = NSAffineTransform()
        skew.transformStruct = NSAffineTransformStruct(
            m11: size, m12: 0, m21: 0.21 * size, m22: size, tX: 0, tY: 0
        )
        // Skewing a descriptor that carries a cascade list scaled the face by
        // its size twice (16 pt became 256 pt), so the slant starts from the
        // plain face.
        let upright = NSFont(name: font.fontName, size: size) ?? font
        let descriptor = upright.fontDescriptor.addingAttributes([.matrix: skew])
        return NSFont(descriptor: descriptor, size: size) ?? font
    }

    private static func averageCharacterWidth(of font: NSFont) -> CGFloat {
        let sample = Array("the quick brown fox jumps over the lazy dog, and then it did it again. ".utf16)
        var glyphs = [CGGlyph](repeating: 0, count: sample.count)
        guard CTFontGetGlyphsForCharacters(font as CTFont, sample, &glyphs, sample.count) else {
            return font.pointSize * 0.5
        }
        var advances = [CGSize](repeating: .zero, count: sample.count)
        CTFontGetAdvancesForGlyphs(font as CTFont, .horizontal, glyphs, &advances, sample.count)
        let total = advances.reduce(CGFloat(0)) { $0 + $1.width }
        return total > 0 ? total / CGFloat(sample.count) : font.pointSize * 0.5
    }

    /// Latin Modern Math — SwiftMath's default face — has an x-height of 0.431
    /// em.  Matching x-heights rather than point sizes is what stops formulas
    /// sitting visibly large next to the prose (§11.3).  The result is clamped
    /// to 0.90–1.10× the body size so an unusual body face cannot push math out
    /// of the band where it still reads as the same size.
    private static let mathFontXHeightRatio: CGFloat = 0.431

    private static func mathPointSize(body: NSFont, typography: TypographyConfig) -> CGFloat {
        let optical = body.xHeight / mathFontXHeightRatio
        let clamped = min(max(optical, typography.bodySize * 0.90), typography.bodySize * 1.10)
        return clamped * typography.mathScale
    }

    private static func monoPointSize(typography: TypographyConfig) -> CGFloat {
        let requested = typography.bodySize * typography.monoSizeAdjust
        let resolved = monoFont(family: typography.monoFamily, size: requested, ligatures: true)
        let reference = monoFont(family: "SF Mono", size: requested, ligatures: true)
        guard resolved.xHeight > 0, reference.xHeight > 0 else { return requested }
        let corrected = requested * (reference.xHeight / resolved.xHeight)
        return min(max(corrected, requested * 0.92), requested * 1.08)
    }

    public func headingColor(level: Int) -> NSColor { headingColors[StyleSheet.clampLevel(level) - 1] }

    public func calloutColor(_ kind: CalloutKind) -> NSColor {
        switch kind {
        case .note, .info, .abstract, .quote, .example: return calloutColors[0]
        case .warning, .question, .todo: return calloutColors[1]
        case .tip, .success: return calloutColors[2]
        case .caution, .danger, .bug: return calloutColors[3]
        case .important: return calloutColors[4]
        }
    }

    public func calloutSymbol(_ kind: CalloutKind) -> String {
        switch kind {
        case .note: return "text.alignleft"
        case .tip: return "lightbulb"
        case .important: return "exclamationmark.circle"
        case .warning: return "exclamationmark.triangle"
        case .caution: return "hand.raised"
        case .info: return "info.circle"
        case .success: return "checkmark.circle"
        case .question: return "questionmark.circle"
        case .danger: return "exclamationmark.octagon"
        case .example: return "list.bullet.rectangle"
        case .quote: return "quote.opening"
        case .abstract: return "doc.text"
        case .bug: return "ladybug"
        case .todo: return "checklist"
        }
    }

    public func changeColor(_ kind: ChangeKind) -> NSColor {
        switch kind {
        case .inserted: return changeColors[0]
        case .deleted: return changeColors[1]
        case .modified: return changeColors[2]
        }
    }

    public func codeColor(_ token: SyntaxToken) -> NSColor { codeColors[token] ?? text }

    public var floatingPanelWash: NSColor {
        let baseOpacityPercent = 90
        let baseOpacity = CGFloat(baseOpacityPercent) / 100
        func isReadable(_ fill: NSColor, opacity: CGFloat) -> Bool {
            [NSColor.black, .white].allSatisfy { backdrop in
                let composited = ColorResolver.blend(backdrop, fill.withAlphaComponent(1), opacity)
                return [text, textSecondary].allSatisfy { color in
                    let drawn = ColorResolver.blend(
                        composited, color.withAlphaComponent(1), color.alphaComponent)
                    return Self.contrastRatio(drawn, composited) >= 4.5
                }
            }
        }

        if isReadable(surface, opacity: baseOpacity) {
            return surface.withAlphaComponent(baseOpacity)
        }
        for percent in baseOpacityPercent..<100 {
            let opacity = CGFloat(percent) / 100
            if isReadable(background, opacity: opacity) {
                return background.withAlphaComponent(opacity)
            }
        }
        return background.withAlphaComponent(1)
    }

    public var taskFieldColor: NSColor {
        accent.panelAlpha(taskFieldAlpha, increaseContrast: increaseContrast)
    }

    private var taskFieldAlpha: CGFloat { 0.14 }

    public func taskRingColor(checked: Bool) -> NSColor {
        checked
            ? accent.panelAlpha(0.55, increaseContrast: increaseContrast)
            : textSecondary.panelAlpha(0.70, increaseContrast: increaseContrast)
    }

    public var taskTickColor: NSColor {
        let field = ColorResolver.blend(background, accent, taskFieldAlpha)
        let ratio = StyleSheet.contrastRatio(accent, field)
        let base = ratio < 4 ? ColorResolver.blend(accent, text, 0.5) : accent
        return base.panelAlpha(0.90, increaseContrast: increaseContrast)
    }

    static func contrastRatio(_ a: NSColor, _ b: NSColor) -> CGFloat {
        let first = relativeLuminance(a)
        let second = relativeLuminance(b)
        return (max(first, second) + 0.05) / (min(first, second) + 0.05)
    }

    static func relativeLuminance(_ color: NSColor) -> CGFloat {
        guard let srgb = color.usingColorSpace(.sRGB) else { return 0.5 }
        let channel = { (value: CGFloat) -> CGFloat in
            value <= 0.03928 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(srgb.redComponent)
            + 0.7152 * channel(srgb.greenComponent)
            + 0.0722 * channel(srgb.blueComponent)
    }

    private static func codeColors(
        _ code: CodeTheme, text: NSColor, resolver: ColorResolver
    ) -> [SyntaxToken: NSColor] {
        [
            .plain: text,
            .keyword: resolver.resolve(code.keyword),
            .string: resolver.resolve(code.string),
            .number: resolver.resolve(code.number),
            .comment: resolver.resolve(code.comment),
            .type: resolver.resolve(code.type),
            .function: resolver.resolve(code.function),
            .variable: resolver.resolve(code.variable),
            .constant: resolver.resolve(code.constant),
            .operator: resolver.resolve(code.operator),
            .punctuation: resolver.resolve(code.punctuation),
            .attribute: resolver.resolve(code.attribute),
            .diffAdded: resolver.resolve(code.diffAdded),
            .diffRemoved: resolver.resolve(code.diffRemoved),
            .diffHeader: resolver.resolve(code.diffHeader),
        ]
    }
}

struct ColorResolver {
    let appearance: NSAppearance

    func resolve(_ themeColor: ThemeColor) -> NSColor {
        ColorResolver.snapshot(themeColor.resolved(), in: appearance)
    }

    func resolve(_ themeColor: ThemeColor, towards target: NSColor, if enabled: Bool) -> NSColor {
        let base = resolve(themeColor)
        guard enabled else { return base }
        return ColorResolver.blend(base, target, 1.0 / 3.0)
    }

    private static func snapshot(_ color: NSColor, in appearance: NSAppearance) -> NSColor {
        var resolved = color
        appearance.performAsCurrentDrawingAppearance {
            resolved = color.usingColorSpace(.sRGB) ?? color
        }
        return resolved
    }

    static func blend(_ a: NSColor, _ b: NSColor, _ t: CGFloat) -> NSColor {
        guard let lhs = a.usingColorSpace(.sRGB), let rhs = b.usingColorSpace(.sRGB) else { return a }
        let mix = min(max(t, 0), 1)
        return NSColor(
            srgbRed: lhs.redComponent + (rhs.redComponent - lhs.redComponent) * mix,
            green: lhs.greenComponent + (rhs.greenComponent - lhs.greenComponent) * mix,
            blue: lhs.blueComponent + (rhs.blueComponent - lhs.blueComponent) * mix,
            alpha: lhs.alphaComponent + (rhs.alphaComponent - lhs.alphaComponent) * mix
        )
    }
}
