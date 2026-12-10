import AppKit
import MarkdownRender

/// One quiet line after an update: which version this is, and a way to see
/// what changed.  It waits out a trip to another app, and clicks made as the
/// window comes up, so that nobody loses it before reading it.
@MainActor
final class WhatsNewNotice: QuietNotice {
    private let title: NSTextField
    private let showChanges: () -> Void
    let whatsNew = NSButton(title: L10n.tr("What's New"), target: nil, action: nil)

    init(parent: NSWindow, version: String, showChanges: @escaping () -> Void) {
        title = NSTextField(labelWithString: L10n.tr("Updated to %@", version))
        self.showChanges = showChanges
        super.init(
            parent: parent, size: NSSize(width: 280, height: 40), label: L10n.tr("Updated to %@", version),
            dismissesWhenInactive: false, ignoresOutsideClicksFor: 4
        )

        title.font = PanelFont.system(12, weight: .semibold)
        whatsNew.target = self
        whatsNew.action = #selector(whatsNewClicked)
        whatsNew.bezelStyle = .rounded
        whatsNew.controlSize = .small
        whatsNew.toolTip = L10n.tr("See what changed since your last version")

        for view in [title, whatsNew, close] {
            view.translatesAutoresizingMaskIntoConstraints = false
            view.setContentCompressionResistancePriority(.required, for: .horizontal)
            body.addSubview(view)
        }
        NSLayoutConstraint.activate([
            body.heightAnchor.constraint(equalToConstant: 40),
            title.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 14),
            title.centerYAnchor.constraint(equalTo: body.centerYAnchor),
            whatsNew.leadingAnchor.constraint(equalTo: title.trailingAnchor, constant: 12),
            whatsNew.centerYAnchor.constraint(equalTo: body.centerYAnchor),
            close.leadingAnchor.constraint(equalTo: whatsNew.trailingAnchor, constant: 4),
            close.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -7),
            close.centerYAnchor.constraint(equalTo: body.centerYAnchor),
            close.widthAnchor.constraint(equalToConstant: 26),
            close.heightAnchor.constraint(equalToConstant: 26),
        ])
        panel.setContentSize(body.fittingSize)
        applyStyle()
    }

    override func apply(_ sheet: StyleSheet) {
        super.apply(sheet)
        title.textColor = sheet.text
    }

    @objc private func whatsNewClicked() { dismiss(); showChanges() }
}
