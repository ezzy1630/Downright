import AppKit
@testable import MarkdownRender

struct ThemeContrastFailure: Equatable, Sendable {
    let path: String
    let ratio: CGFloat
    let minimum: CGFloat

    init(path: String, ratio: CGFloat, minimum: CGFloat) {
        self.path = path
        self.ratio = ratio
        self.minimum = minimum
    }
}

// `ThemeColor.resolved()` deliberately falls back to `.labelColor` so a typo in
// a hand-edited theme degrades instead of crashing while the user is mid-edit
// (§11.2 hot reload).  That is the right runtime behaviour and the wrong
// *validation* behaviour — a fallback is indistinguishable from a colour that
// really is `labelColor`.  These helpers make the failure visible.

extension ThemeColor {
    /// `nil` when `raw` is neither a parseable hex literal nor a known
    /// `system:` colour name.
    func validated() -> NSColor? {
        if raw.hasPrefix("system:") {
            return NSColor.systemColorNamed(String(raw.dropFirst("system:".count)))
        }
        return NSColor(hexString: raw)
    }

    var isValid: Bool { validated() != nil }
}

extension Theme {
    /// Every `ThemeColor` in the theme with the path it was found at.
    ///
    /// Found reflectively on purpose: a colour added to `ThemePalette` or
    /// `CodeTheme` later is covered by validation the moment it exists, with no
    /// second list to keep in sync.
    func allColors() -> [(path: String, color: ThemeColor)] {
        Theme.colors(in: palette, prefix: "palette") + Theme.colors(in: code, prefix: "code")
    }

    /// Paths of every colour that would silently fall back at runtime.
    func invalidColorPaths() -> [String] {
        allColors().filter { !$0.color.isValid }.map(\.path)
    }

    /// Essential text roles are checked against the surfaces on which the
    /// renderer actually draws them. Decorative accents and intentionally
    /// faint rail ticks are excluded; failing this list means body content,
    /// links, headings, or code can become unreadable.
    func semanticContrastFailures(appearance: NSAppearance? = nil) -> [ThemeContrastFailure] {
        let appearance = appearance ?? (self.appearance == .dark
            ? NSAppearance(named: .darkAqua)
            : NSAppearance(named: .aqua))
        guard let appearance else { return [] }
        let resolver = ColorResolver(appearance: appearance)
        let roles: [(String, ThemeColor, ThemeColor, CGFloat)] = [
            ("palette.text", palette.text, palette.background, 4.5),
            ("palette.textSecondary", palette.textSecondary, palette.background, 4.5),
            ("palette.heading", palette.heading, palette.background, 4.5),
            ("palette.link", palette.link, palette.background, 3.0),
            ("palette.textOnCode", palette.text, palette.codeBackground, 4.5),
            ("palette.textOnInlineCode", palette.text, palette.inlineCodeBackground, 4.5),
            ("palette.textOnSelection", palette.text, palette.selection, 4.0),
            // Comments and markers are intentionally quiet chrome, but they
            // still need a measurable floor against their actual surfaces.
            ("code.commentOnCode", code.comment, palette.codeBackground, 2.0),
            ("palette.markerOnBackground", palette.marker, palette.background, 1.5),
            ("palette.calloutNoteOnBackground", palette.calloutNote, palette.background, 2.0),
            ("palette.calloutWarningOnBackground", palette.calloutWarning, palette.background, 2.0),
            ("palette.calloutSuccessOnBackground", palette.calloutSuccess, palette.background, 2.0),
            ("palette.calloutDangerOnBackground", palette.calloutDanger, palette.background, 2.0),
        ] + (palette.calloutImportant.map {
            [("palette.calloutImportantOnBackground", $0, palette.background, CGFloat(2.0))]
        } ?? [])
        return roles.compactMap { path, foreground, background, minimum in
            guard foreground.isValid, background.isValid else { return nil }
            let ratio = StyleSheet.contrastRatio(
                resolver.resolve(foreground), resolver.resolve(background))
            guard ratio < minimum else { return nil }
            return ThemeContrastFailure(path: path, ratio: ratio, minimum: minimum)
        }
    }

    private static func colors(in subject: Any, prefix: String) -> [(path: String, color: ThemeColor)] {
        Mirror(reflecting: subject).children.compactMap { child in
            guard let color = child.value as? ThemeColor else { return nil }
            return ("\(prefix).\(child.label ?? "?")", color)
        }
    }
}
