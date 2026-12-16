import AppKit
import MarkdownRender

@MainActor
final class WhatsNewWindowController: NSWindowController {
    convenience init(notes: WhatsNew, running: String?, since previous: String?, star: (() -> Void)? = nil) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: UpdateWindowLayout.width, height: UpdateWindowLayout.regularHeight),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.title = L10n.tr("What's New in Downright")
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.contentMinSize = NSSize(width: 480, height: 340)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.contentView = WhatsNewView(notes: notes, running: running, since: previous, star: star)
        window.center()
        self.init(window: window)
    }

    override func cancelOperation(_ sender: Any?) {
        window?.performClose(sender)
    }
}

@MainActor
final class WhatsNewView: NSView {
    private let notes: WhatsNew
    private var releases: [WhatsNew.Release]
    private let header = UpdatePanelHeader()
    private let card = UpdateNotesCard()
    private var earlier: UpdatePanelButton!
    private var done: UpdatePanelButton!
    private var starRow: WhatsNewStarRow?

    init(notes: WhatsNew, running: String?, since previous: String?, star: (() -> Void)? = nil) {
        self.notes = notes
        let unseen = previous.flatMap { previous in
            running.map { notes.releases(after: previous, through: $0) }
        } ?? []
        releases = unseen.isEmpty ? notes.latest(through: running).map { [$0] } ?? [] : unseen
        super.init(frame: .zero)
        wantsLayer = true

        let detail = releases.first.map { newest in
            releases.count > 1
                ? L10n.tr("Version %@, and everything since %@", newest.version, previous ?? "")
                : L10n.tr("Version %@", newest.version)
        }
        header.update(title: L10n.tr("What's New in Downright"), detail: detail ?? "")
        earlier = UpdatePanelButton(title: L10n.tr("Earlier Versions"), kind: .secondary) { [weak self] in
            self?.showEarlierVersions()
        }
        done = UpdatePanelButton(title: L10n.tr("Done"), kind: .primary) { [weak self] in
            self?.window?.performClose(nil)
        }
        done.keyEquivalent = "\r"
        earlier.isHidden = releases.count >= notes.releases.count

        for view in [header, card, earlier, done] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 22),
            header.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -22),
            header.topAnchor.constraint(equalTo: topAnchor, constant: UpdateWindowLayout.headerTop),
            card.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            card.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            card.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 14),
            done.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            done.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -18),
            earlier.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            earlier.centerYAnchor.constraint(equalTo: done.centerYAnchor),
        ])
        if let star {
            let row = WhatsNewStarRow(star: star)
            addSubview(row)
            starRow = row
            NSLayoutConstraint.activate([
                row.leadingAnchor.constraint(equalTo: header.leadingAnchor),
                row.trailingAnchor.constraint(equalTo: header.trailingAnchor),
                row.topAnchor.constraint(equalTo: card.bottomAnchor, constant: 12),
                done.topAnchor.constraint(equalTo: row.bottomAnchor, constant: 12),
            ])
        } else {
            done.topAnchor.constraint(equalTo: card.bottomAnchor, constant: 14).isActive = true
        }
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

    private func showEarlierVersions() {
        releases = notes.releases
        earlier.isHidden = true
        refresh()
        window?.makeFirstResponder(card.scroll.documentView)
    }

    private func refresh() {
        let sheet = StyleSheet(theme: ThemeStore.shared.current, appearance: effectiveAppearance)
        window?.backgroundColor = sheet.background
        layer?.backgroundColor = sheet.background.cgColor
        header.apply(sheet: sheet)
        card.apply(sheet: sheet)
        for button in [earlier, done] { button?.apply(sheet: sheet) }
        starRow?.apply(sheet: sheet)
        let scrolled = card.scroll.contentView.bounds.origin
        card.show(WhatsNew.markdown(for: releases), sheet: sheet)
        card.scroll.contentView.scroll(to: scrolled)
    }
}

@MainActor
final class WhatsNewStarRow: NSView {
    private let message = NSTextField(wrappingLabelWithString: L10n.tr("If you like Downright, a GitHub star would really help."))
    let star: UpdatePanelButton

    init(star action: @escaping () -> Void) {
        star = UpdatePanelButton(title: L10n.tr("Star on GitHub"), kind: .secondary, action: action)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        message.font = PanelFont.system(13)
        message.translatesAutoresizingMaskIntoConstraints = false
        star.setContentCompressionResistancePriority(.required, for: .horizontal)
        star.setAccessibilityLabel(L10n.tr("Star Downright on GitHub"))
        addSubview(message)
        addSubview(star)
        NSLayoutConstraint.activate([
            message.leadingAnchor.constraint(equalTo: leadingAnchor),
            message.centerYAnchor.constraint(equalTo: centerYAnchor),
            message.topAnchor.constraint(greaterThanOrEqualTo: topAnchor),
            message.trailingAnchor.constraint(lessThanOrEqualTo: star.leadingAnchor, constant: -12),
            star.trailingAnchor.constraint(equalTo: trailingAnchor),
            star.topAnchor.constraint(equalTo: topAnchor),
            star.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    func apply(sheet: StyleSheet) {
        message.textColor = sheet.text
        star.apply(sheet: sheet)
    }
}
