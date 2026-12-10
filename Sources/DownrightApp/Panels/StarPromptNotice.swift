import AppKit
import MarkdownRender

/// The one-time suggestion to star Downright on GitHub.
@MainActor
final class StarPromptNotice: QuietNotice {
    private let title = NSTextField(labelWithString: L10n.tr("Enjoying Downright?"))
    private let detail = NSTextField(labelWithString: L10n.tr("A GitHub star helps others discover it."))
    private let openRepository: () -> Void

    init(parent: NSWindow, openRepository: @escaping () -> Void) {
        self.openRepository = openRepository
        super.init(
            parent: parent, size: NSSize(width: 326, height: 112), label: L10n.tr("Support Downright")
        )

        title.font = PanelFont.system(12, weight: .semibold)
        detail.font = PanelFont.system(11.5)
        let star = NSButton(title: L10n.tr("Star on GitHub"), target: self, action: #selector(starClicked))
        star.bezelStyle = .rounded
        star.controlSize = .small
        star.image = NSImage(systemSymbolName: "star", accessibilityDescription: nil)
        star.imagePosition = .imageLeading
        star.setAccessibilityLabel(L10n.tr("Star Downright on GitHub"))
        close.toolTip = L10n.tr("Dismiss — won’t be shown again")
        close.setAccessibilityLabel(L10n.tr("Dismiss GitHub star suggestion"))

        for view in [title, detail, star, close] {
            view.translatesAutoresizingMaskIntoConstraints = false
            body.addSubview(view)
        }
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 16),
            title.topAnchor.constraint(equalTo: body.topAnchor, constant: 14),
            title.trailingAnchor.constraint(lessThanOrEqualTo: close.leadingAnchor, constant: -8),
            close.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -8),
            close.topAnchor.constraint(equalTo: body.topAnchor, constant: 8),
            close.widthAnchor.constraint(equalToConstant: 26),
            close.heightAnchor.constraint(equalToConstant: 26),
            detail.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            detail.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 5),
            detail.trailingAnchor.constraint(lessThanOrEqualTo: body.trailingAnchor, constant: -16),
            star.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            star.topAnchor.constraint(equalTo: detail.bottomAnchor, constant: 10),
            star.bottomAnchor.constraint(lessThanOrEqualTo: body.bottomAnchor, constant: -12),
        ])
        applyStyle()
    }

    override func apply(_ sheet: StyleSheet) {
        super.apply(sheet)
        title.textColor = sheet.text
        detail.textColor = sheet.text
    }

    @objc private func starClicked() { dismiss(); openRepository() }
}
