import AppKit
import MarkdownRender

@MainActor
final class StarPopupWindowController: NSWindowController {
    convenience init(openRepository: @escaping () -> Void) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: StarPopupView.width, height: 260),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.title = L10n.tr("Enjoying Downright?")
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.collectionBehavior = [.fullScreenAuxiliary]
        for button in [NSWindow.ButtonType.miniaturizeButton, .zoomButton] {
            window.standardWindowButton(button)?.isHidden = true
        }
        let view = StarPopupView(
            star: { [weak window] in window?.close(); openRepository() },
            notNow: { [weak window] in window?.close() }
        )
        window.contentView = view
        window.setContentSize(NSSize(width: StarPopupView.width, height: view.fittingSize.height))
        self.init(window: window)
    }

    func show(over parent: NSWindow) {
        guard let window else { return }
        window.setFrameOrigin(NSPoint(
            x: (parent.frame.midX - window.frame.width / 2).rounded(),
            y: (parent.frame.midY - window.frame.height / 2).rounded()
        ))
        window.setFrame(window.constrainFrameRect(window.frame, to: parent.screen), display: false)
        showWindow(nil)
        window.makeKeyAndOrderFront(nil)
        // AppKit would focus the star button, where Space presses it.
        window.makeFirstResponder(nil)
    }
}

@MainActor
final class StarPopupView: NSView {
    static let width: CGFloat = 360

    private let icon = NSImageView()
    private let title = NSTextField(labelWithString: L10n.tr("Enjoying Downright?"))
    private let message = NSTextField(wrappingLabelWithString: L10n.tr(
        "A GitHub star would really help. It's how other people find the app."
    ))
    // No Return shortcut: the popup can arrive as someone starts typing, and a
    // stray key must not open a browser.
    let star: UpdatePanelButton
    let notNow: UpdatePanelButton

    init(star starAction: @escaping () -> Void, notNow notNowAction: @escaping () -> Void) {
        star = UpdatePanelButton(title: L10n.tr("Star on GitHub"), kind: .primary, action: starAction)
        notNow = UpdatePanelButton(title: L10n.tr("Not Now"), kind: .secondary, action: notNowAction)
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: 260))
        wantsLayer = true

        icon.image = NSApp.applicationIconImage
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.setAccessibilityElement(false)
        title.font = .systemFont(ofSize: 17, weight: .semibold)
        title.alignment = .center
        message.font = PanelFont.system(13)
        message.alignment = .center
        star.setAccessibilityLabel(L10n.tr("Star Downright on GitHub"))
        notNow.keyEquivalent = "\u{1b}"

        for view in [icon, title, message, star, notNow] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.width),
            icon.topAnchor.constraint(equalTo: topAnchor, constant: 34),
            icon.centerXAnchor.constraint(equalTo: centerXAnchor),
            icon.widthAnchor.constraint(equalToConstant: 64),
            icon.heightAnchor.constraint(equalToConstant: 64),
            title.topAnchor.constraint(equalTo: icon.bottomAnchor, constant: 14),
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 28),
            title.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -28),
            message.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 6),
            message.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            message.trailingAnchor.constraint(equalTo: title.trailingAnchor),
            star.topAnchor.constraint(equalTo: message.bottomAnchor, constant: 20),
            star.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            star.trailingAnchor.constraint(equalTo: title.trailingAnchor),
            notNow.topAnchor.constraint(equalTo: star.bottomAnchor, constant: 8),
            notNow.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            notNow.trailingAnchor.constraint(equalTo: title.trailingAnchor),
            notNow.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -22),
        ])
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.applyThemeAppearance(for: ThemeStore.shared.current)
        refresh()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refresh()
    }

    private func refresh() {
        let sheet = StyleSheet(theme: ThemeStore.shared.current, appearance: effectiveAppearance)
        window?.backgroundColor = sheet.background
        layer?.backgroundColor = sheet.background.cgColor
        title.textColor = sheet.text
        message.textColor = sheet.text
        star.apply(sheet: sheet)
        notNow.apply(sheet: sheet)
    }
}
