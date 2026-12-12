import AppKit
import MarkdownRender

/// One finding in Document Health or Compatibility: what it is, why, and where.
final class DiagnosticRowView: NSView {
    private let titleLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private let lineLabel = NSTextField(labelWithString: "")

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        for label in [titleLabel, detailLabel, lineLabel] {
            label.translatesAutoresizingMaskIntoConstraints = false
            label.lineBreakMode = .byTruncatingTail
            addSubview(label)
        }
        titleLabel.font = PanelFont.rowEmphasised
        detailLabel.font = PanelFont.secondary
        lineLabel.font = PanelFont.secondary
        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: PanelMetrics.inset),
            titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -PanelMetrics.inset),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            detailLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            detailLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            detailLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 2),
            lineLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            lineLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            lineLabel.topAnchor.constraint(equalTo: detailLabel.bottomAnchor, constant: 2),
        ])
        setAccessibilityRole(.button)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func configure(
        title: String, detail: String, color: NSColor, toolTip: String,
        range: NSRange, lineCaption: String, styleSheet: StyleSheet
    ) {
        titleLabel.stringValue = title
        detailLabel.stringValue = detail
        // A reader locates a finding by line.  VoiceOver keeps the exact source
        // range, which is the one place the byte offsets are still useful.
        lineLabel.stringValue = lineCaption
        titleLabel.textColor = color
        detailLabel.textColor = styleSheet.textSecondary
        lineLabel.textColor = styleSheet.textFaint
        self.toolTip = toolTip
        let position = L10n.tr("Source range %lld–%lld", range.location, range.upperBound)
        setAccessibilityLabel([title, detail, lineCaption, position].joined(separator: ". "))
    }
}
