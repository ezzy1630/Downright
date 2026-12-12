import AppKit
import MarkdownCore
import MarkdownRender

/// Word count and reading time belong to `DensityGutterView`'s hover summary,
/// not here.
@MainActor
final class DocumentStatusBarView: NSView {
    var styleSheet: StyleSheet {
        didSet { applyStyle() }
    }

    var cursorPosition: (line: Int, column: Int)? {
        didSet {
            guard cursorPosition?.line != oldValue?.line
                    || cursorPosition?.column != oldValue?.column else { return }
            updateCursorLabel()
        }
    }

    var hasFileURL: Bool = true {
        didSet {
            guard hasFileURL != oldValue else { return }
            updateCursorLabel()
        }
    }

    var isVisible: Bool = true {
        didSet {
            guard isVisible != oldValue else { return }
            isHidden = !isVisible
            invalidateIntrinsicContentSize()
        }
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: isVisible ? Metrics.totalHeight : 0)
    }

    private enum Metrics {
        static let height: CGFloat = 22
        static let padding: CGFloat = 12
        static let insetX: CGFloat = 10
        static let totalHeight = height + padding
        static let dotSize: CGFloat = 5
        static let dotGap: CGFloat = 6
    }

    private let cursorLabel = NSTextField(labelWithString: "")
    private let unsavedDot = NSView()
    private let divider = NSView()

    init(styleSheet: StyleSheet) {
        self.styleSheet = styleSheet
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false

        cursorLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        cursorLabel.lineBreakMode = .byTruncatingTail
        cursorLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        addSubview(cursorLabel)

        unsavedDot.wantsLayer = true
        unsavedDot.layer?.cornerRadius = Metrics.dotSize / 2
        addSubview(unsavedDot)

        divider.wantsLayer = true
        addSubview(divider)

        cursorLabel.translatesAutoresizingMaskIntoConstraints = false
        unsavedDot.translatesAutoresizingMaskIntoConstraints = false
        divider.translatesAutoresizingMaskIntoConstraints = false

        NSLayoutConstraint.activate([
            divider.leadingAnchor.constraint(equalTo: leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: trailingAnchor),
            divider.topAnchor.constraint(equalTo: topAnchor),
            divider.heightAnchor.constraint(equalToConstant: PanelMetrics.hairline),

            unsavedDot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Metrics.insetX),
            unsavedDot.centerYAnchor.constraint(equalTo: centerYAnchor, constant: Metrics.padding / 2),
            unsavedDot.widthAnchor.constraint(equalToConstant: Metrics.dotSize),
            unsavedDot.heightAnchor.constraint(equalToConstant: Metrics.dotSize),

            cursorLabel.leadingAnchor.constraint(
                equalTo: hasFileURL ? unsavedDot.trailingAnchor : leadingAnchor,
                constant: hasFileURL ? Metrics.dotGap : Metrics.insetX
            ),
            cursorLabel.centerYAnchor.constraint(equalTo: centerYAnchor, constant: Metrics.padding / 2),
            cursorLabel.trailingAnchor.constraint(
                lessThanOrEqualTo: trailingAnchor, constant: -Metrics.insetX),
        ])

        setAccessibilityRole(.group)
        setAccessibilityLabel(L10n.tr("Document status"))
        applyStyle()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func updateCursorLabel() {
        guard let (line, column) = cursorPosition else {
            cursorLabel.stringValue = ""
            setAccessibilityValue("")
            return
        }
        let prefix = hasFileURL ? "" : L10n.tr("Unsaved · ")
        cursorLabel.stringValue = "\(prefix)\(L10n.tr("Ln %lld, Col %lld", line, column))"
        cursorLabel.setAccessibilityLabel(cursorLabel.stringValue)
        applyStyle()
    }

    private func applyStyle() {
        let contrast = styleSheet.increaseContrast
        divider.layer?.backgroundColor = styleSheet.rule
            .withAlphaComponent(contrast ? 0.6 : 0.35).cgColor
        cursorLabel.textColor = styleSheet.textSecondary
        unsavedDot.layer?.backgroundColor = styleSheet.accent.cgColor
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyStyle()
    }
}
