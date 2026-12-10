import AppKit
import MarkdownRender

/// The release notes as one compact list: every change, in the panel's own
/// type, for both the hover panel and the update window.
enum UpdateNotes {
    /// The notes for every version newer than `installed`, newest first.
    ///
    /// The feed carries the offered version followed by earlier ones under
    /// `## X.Y.Z` headings, so someone who skipped releases sees all of them.
    /// Without a readable installed version, only the offered one is shown.
    static func relevant(from markdown: String?, installed: String?) -> String {
        guard let markdown else { return "" }
        var kept: [String] = []
        for line in markdown.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            // The panel's header already names the version, and it has its own
            // link to the history.
            if kept.isEmpty, trimmed.hasPrefix("# ") { continue }
            if trimmed.hasPrefix("_Full history:") { continue }
            if let version = version(inHeading: trimmed) {
                guard let installed,
                      version.compare(installed, options: .numeric) == .orderedDescending
                else { break }
            }
            kept.append(line)
        }
        return kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func relevant(from markdown: String?) -> String {
        relevant(
            from: markdown,
            installed: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        )
    }

    private static func version(inHeading line: String) -> String? {
        guard line.hasPrefix("## ") else { return nil }
        let name = line.dropFirst(3).trimmingCharacters(in: .whitespaces)
        return name.range(of: #"^\d+\.\d+\.\d+$"#, options: .regularExpression) == nil ? nil : name
    }

    // MARK: - Blocks

    enum Block: Equatable {
        case version(String)
        /// A section title and how many changes it holds, so a list longer
        /// than the panel says so before anyone scrolls.
        case section(String, count: Int)
        case item(String, depth: Int)
        case paragraph(String)
    }

    static func blocks(from markdown: String) -> [Block] {
        var blocks: [Block] = []
        var openSection: Int?
        var continues = false
        for line in markdown.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                continues = false
            } else if let hashes = trimmed.range(of: "^#{1,6} +", options: .regularExpression) {
                let title = String(trimmed[hashes.upperBound...])
                if trimmed.hasPrefix("###") {
                    openSection = blocks.count
                    blocks.append(.section(title, count: 0))
                } else {
                    openSection = nil
                    blocks.append(.version(title))
                }
                continues = false
            } else if let bullet = trimmed.range(of: "^[-*+] +", options: .regularExpression) {
                let indented = line.hasPrefix("  ") || line.hasPrefix("\t")
                blocks.append(.item(String(trimmed[bullet.upperBound...]), depth: indented ? 1 : 0))
                if !indented, let openSection, case .section(let title, let count) = blocks[openSection] {
                    blocks[openSection] = .section(title, count: count + 1)
                }
                continues = true
            } else if continues, let last = blocks.popLast() {
                // A source line break inside an entry is only wrapping.
                switch last {
                case .item(let text, let depth): blocks.append(.item(text + " " + trimmed, depth: depth))
                case .paragraph(let text): blocks.append(.paragraph(text + " " + trimmed))
                case .version, .section: blocks += [last, .paragraph(trimmed)]
                }
            } else {
                blocks.append(.paragraph(trimmed))
                continues = true
            }
        }
        return blocks
    }

    // MARK: - Text

    @MainActor
    static func attributedText(for markdown: String, sheet: StyleSheet) -> NSAttributedString {
        let text = NSMutableAttributedString()
        func append(_ line: NSAttributedString, before: CGFloat, indent: CGFloat = 0) {
            let style = NSMutableParagraphStyle()
            style.paragraphSpacingBefore = text.length == 0 ? 0 : before
            style.lineSpacing = 1.5
            style.headIndent = indent
            style.tabStops = [NSTextTab(textAlignment: .left, location: indent)]
            let paragraph = NSMutableAttributedString(attributedString: line)
            if text.length > 0 { text.append(NSAttributedString(string: "\n")) }
            let start = text.length
            text.append(paragraph)
            // The newline closes the paragraph before it, so it stays out.
            text.addAttribute(
                .paragraphStyle, value: style, range: NSRange(location: start, length: paragraph.length)
            )
        }
        for block in blocks(from: markdown) {
            switch block {
            case .version(let title):
                append(inline(title, font: PanelFont.title, color: sheet.text), before: 18)
            case .section(let title, let count):
                let line = NSMutableAttributedString(
                    attributedString: inline(title, font: PanelFont.header, color: sheet.text)
                )
                if count > 1 {
                    line.append(NSAttributedString(
                        string: "  \(count)",
                        attributes: [.font: PanelFont.secondary, .foregroundColor: sheet.textSecondary]
                    ))
                }
                append(line, before: 12)
            case .item(let body, let depth):
                let bulletInset = CGFloat(depth) * 12
                let line = NSMutableAttributedString(
                    string: "•\t",
                    attributes: [.font: PanelFont.row, .foregroundColor: sheet.textSecondary]
                )
                line.append(inline(body, font: PanelFont.row, color: sheet.text))
                let indent = bulletInset + 14
                append(line, before: 5, indent: indent)
                if bulletInset > 0, let style = text.attribute(
                    .paragraphStyle, at: text.length - 1, effectiveRange: nil
                ) as? NSMutableParagraphStyle {
                    style.firstLineHeadIndent = bulletInset
                }
            case .paragraph(let body):
                append(inline(body, font: PanelFont.row, color: sheet.text), before: 8)
            }
        }
        return text
    }

    /// Bold, italic, code and links — the inline Markdown a changelog uses.
    @MainActor
    private static func inline(_ markdown: String, font: NSFont, color: NSColor) -> NSAttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        let parsed = (try? AttributedString(markdown: markdown, options: options)) ?? AttributedString(markdown)
        let line = NSMutableAttributedString()
        for run in parsed.runs {
            var runFont = font
            let intent = run.inlinePresentationIntent ?? []
            if intent.contains(.code) {
                runFont = .monospacedSystemFont(ofSize: font.pointSize - 0.5, weight: .regular)
            }
            if intent.contains(.stronglyEmphasized) {
                runFont = NSFontManager.shared.convert(runFont, toHaveTrait: .boldFontMask)
            }
            if intent.contains(.emphasized) {
                runFont = NSFontManager.shared.convert(runFont, toHaveTrait: .italicFontMask)
            }
            var attributes: [NSAttributedString.Key: Any] = [.font: runFont, .foregroundColor: color]
            if let link = run.link, link.scheme == "https" { attributes[.link] = link }
            line.append(NSAttributedString(string: String(parsed.characters[run.range]), attributes: attributes))
        }
        return line
    }

    @MainActor
    static func textView(for markdown: String, width: CGFloat, sheet: StyleSheet) -> NSTextView {
        let view = UpdateNotesTextView(frame: NSRect(x: 0, y: 0, width: width, height: 1))
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = true
        view.autoresizingMask = [.width]
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.linkTextAttributes = [.foregroundColor: sheet.link, .cursor: NSCursor.pointingHand]
        view.textStorage?.setAttributedString(attributedText(for: markdown, sheet: sheet))
        view.setAccessibilityLabel(L10n.tr("What's New"))
        view.sizeToFit()
        return view
    }
}

/// The hover panel never becomes key, so the first click has to be the one
/// that follows a link.
private final class UpdateNotesTextView: NSTextView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
