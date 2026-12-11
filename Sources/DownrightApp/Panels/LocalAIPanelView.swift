import AppKit
import MarkdownRender

@MainActor
protocol LocalAIPanelViewDelegate: AnyObject {
    func localAIPanel(_ panel: LocalAIPanelView, didRequest task: LocalAITask)
    func localAIPanel(_ panel: LocalAIPanelView, didApply preview: LocalAIPreview)
    func localAIPanelDidCancel(_ panel: LocalAIPanelView)
}

@MainActor
final class LocalAIPanelView: NSView, PanelSurface {
    weak var delegate: LocalAIPanelViewDelegate?

    var styleSheet: StyleSheet { didSet { backdrop.styleSheet = styleSheet; applyStyle() } }
    var availability: LocalAIAvailability = .systemUnavailable { didSet { updateStatus() } }
    var result: LocalAIResult? { didSet { updateResult() } }
    var isRunning = false { didSet { updateStatus() } }
    var preferredWidth: CGFloat { PanelMetrics.detailWidth }

    private let backdrop: PanelBackdrop
    private weak var applyButton: NSButton?
    private let titleLabel = NSTextField(labelWithString: Command.localAI.panelTitle)
    private let taskPopup = NSPopUpButton()
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let previewLabel = NSTextField(wrappingLabelWithString: "")
    private var actions: [ButtonAction] = []

    convenience init() { self.init(styleSheet: .current) }

    init(styleSheet: StyleSheet) {
        self.styleSheet = styleSheet
        backdrop = PanelBackdrop(styleSheet: styleSheet)
        super.init(frame: .zero)
        installBackdrop(backdrop)
        buildInterface()
        applyStyle()
        updateStatus()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func buildInterface() {
        titleLabel.font = PanelFont.header
        taskPopup.addItems(withTitles: LocalAITask.allCases.map(\.title))
        taskPopup.target = self
        taskPopup.action = #selector(runRequested(_:))
        taskPopup.setAccessibilityLabel(L10n.tr("Local AI task"))

        statusLabel.font = PanelFont.secondary
        statusLabel.lineBreakMode = .byWordWrapping
        statusLabel.maximumNumberOfLines = 3
        previewLabel.font = PanelFont.row
        previewLabel.lineBreakMode = .byWordWrapping
        previewLabel.maximumNumberOfLines = 12
        previewLabel.setAccessibilityLabel(L10n.tr("Local AI preview"))

        let applyAction = ButtonAction { [weak self] in self?.applyRequested() }
        let cancelAction = ButtonAction { [weak self] in
            guard let self else { return }
            self.delegate?.localAIPanelDidCancel(self)
        }
        actions = [applyAction, cancelAction]
        let apply = PanelButton.text(L10n.tr("Apply Preview"), action: applyAction)
        let cancel = PanelButton.text(L10n.tr("Close"), action: cancelAction)

        apply.isEnabled = false
        applyButton = apply
        let buttonRow = NSStackView(views: [cancel, apply])
        buttonRow.orientation = .horizontal
        buttonRow.alignment = .centerY
        buttonRow.spacing = 6
        buttonRow.translatesAutoresizingMaskIntoConstraints = false
        for button in [cancel, apply] {
            button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }

        for view in [titleLabel, taskPopup, statusLabel, previewLabel, buttonRow] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: PanelMetrics.inset),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -PanelMetrics.inset),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: PanelMetrics.headerTopPadding),
            taskPopup.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            taskPopup.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -PanelMetrics.inset),
            taskPopup.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 8),
            statusLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            statusLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -PanelMetrics.inset),
            statusLabel.topAnchor.constraint(equalTo: taskPopup.bottomAnchor, constant: 10),
            previewLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            previewLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -PanelMetrics.inset),
            previewLabel.topAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: 10),
            buttonRow.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            buttonRow.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -PanelMetrics.inset),
            buttonRow.topAnchor.constraint(equalTo: previewLabel.bottomAnchor, constant: 12),
        ])
        setAccessibilityRole(.group)
        setAccessibilityLabel(L10n.tr("Local on-device AI"))
    }

    private func applyStyle() {
        titleLabel.textColor = styleSheet.textSecondary
        statusLabel.textColor = styleSheet.textFaint
        previewLabel.textColor = styleSheet.text
    }

    private func updateStatus() {
        if isRunning {
            statusLabel.stringValue = L10n.tr("Working on this Mac…")
        } else {
            switch availability {
            case .available: statusLabel.stringValue = L10n.tr("On-device only. Nothing is sent to a server.")
            case .frameworkUnavailable: statusLabel.stringValue = L10n.tr("Apple on-device AI is not installed.")
            case .systemUnavailable: statusLabel.stringValue = L10n.tr("This Mac does not provide Apple on-device AI.")
            }
        }
        statusLabel.setAccessibilityLabel(statusLabel.stringValue)
    }

    private func updateResult() {
        applyButton?.isEnabled = result?.preview != nil
        guard let result else { previewLabel.stringValue = L10n.tr("Select a task to preview a result."); return }
        if let preview = result.preview {
            previewLabel.stringValue = L10n.tr("Original:\n%@\n\nProposed:\n%@", preview.originalSource, preview.proposedSource)
        } else {
            previewLabel.stringValue = result.text
        }
        previewLabel.setAccessibilityValue(previewLabel.stringValue)
    }

    @objc private func runRequested(_ sender: NSPopUpButton) {
        guard let task = LocalAITask.allCases.element(at: sender.indexOfSelectedItem) else { return }
        delegate?.localAIPanel(self, didRequest: task)
    }

    private func applyRequested() {
        guard let preview = result?.preview else { return }
        delegate?.localAIPanel(self, didApply: preview)
    }
}
