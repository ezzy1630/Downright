import AppKit
import MarkdownRender


/// Compact history controls for the shared inspector. Full rendered comparison
/// remains a separate window because it needs document-scale room.
@MainActor
final class HistoryInspectorView: NSView {
    var onFullHistoryRequested: (() -> Void)?
    var onRestoreRequested: ((_ record: SnapshotStore.VersionRecord) -> Void)?

    var styleSheet: StyleSheet {
        didSet {
            timeline.styleSheet = styleSheet
            applyStyle()
        }
    }

    var versions: [SnapshotStore.VersionRecord] = [] {
        didSet {
            timeline.versions = versions
            timeline.selectedIndex = max(0, versions.count - 1)
            updateCaption()
        }
    }

    private let backdrop: PanelBackdrop
    private let timeline: VersionTimelineView
    private let caption = NSTextField(wrappingLabelWithString: "")
    private let openButton: NSButton
    private var openAction: ButtonAction?

    init(styleSheet: StyleSheet = .current) {
        self.styleSheet = styleSheet
        backdrop = PanelBackdrop(styleSheet: styleSheet)
        timeline = VersionTimelineView(styleSheet: styleSheet)
        openButton = PanelButton.text(L10n.tr("Open comparison…"), action: ButtonAction({}))
        super.init(frame: .zero)

        installBackdrop(backdrop)

        timeline.onScrubTo = { [weak self] _ in self?.updateCaption() }
        timeline.onRequestRestore = { [weak self] record in self?.onRestoreRequested?(record) }
        timeline.translatesAutoresizingMaskIntoConstraints = false
        addSubview(timeline)

        caption.font = PanelFont.row
        caption.maximumNumberOfLines = 0
        caption.translatesAutoresizingMaskIntoConstraints = false
        addSubview(caption)

        let action = ButtonAction { [weak self] in
            guard let self else { return }
            onFullHistoryRequested?()
        }
        openAction = action
        openButton.target = action
        openButton.action = #selector(ButtonAction.fire(_:))
        openButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(openButton)

        NSLayoutConstraint.activate([
            timeline.leadingAnchor.constraint(equalTo: leadingAnchor),
            timeline.trailingAnchor.constraint(equalTo: trailingAnchor),
            timeline.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            caption.leadingAnchor.constraint(equalTo: leadingAnchor, constant: PanelMetrics.inset),
            caption.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -PanelMetrics.inset),
            caption.topAnchor.constraint(equalTo: timeline.bottomAnchor, constant: 8),
            openButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: PanelMetrics.inset),
            openButton.topAnchor.constraint(equalTo: caption.bottomAnchor, constant: 12),
        ])

        setAccessibilityRole(.group)
        setAccessibilityLabel(L10n.tr("Version history"))
        applyStyle()
        updateCaption()
    }

    required init?(coder: NSCoder) { nil }

    private func updateCaption() {
        guard let selected = timeline.selectedRecord else {
            caption.stringValue = L10n.tr("No saved versions yet. Downright records local snapshots when this file changes.")
            openButton.isEnabled = false
            return
        }
        caption.stringValue = L10n.tr("Selected %@. Open comparison to review it beside the current document.", RelativeTime.long(selected.date))
        openButton.isEnabled = true
    }

    private func applyStyle() {
        caption.textColor = styleSheet.textSecondary
    }
}

