import AppKit
import MarkdownRender

/// What changed, from the notes the app carries with it.  A window of its own
/// rather than a sheet, so it never holds up a document.
@MainActor
final class WhatsNewWindowController: NSWindowController {
    convenience init(notes: WhatsNew, running: String?, since previous: String?) {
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
        window.contentView = WhatsNewView(notes: notes, running: running, since: previous)
        window.center()
        self.init(window: window)
    }

    /// Esc closes it, like every other summonable surface.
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

    init(notes: WhatsNew, running: String?, since previous: String?) {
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
            done.topAnchor.constraint(equalTo: card.bottomAnchor, constant: 14),
            done.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            done.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -18),
            earlier.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            earlier.centerYAnchor.constraint(equalTo: done.centerYAnchor),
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

    /// Older notes follow the new ones, in the same list.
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
        let scrolled = card.scroll.contentView.bounds.origin
        card.show(WhatsNew.markdown(for: releases), sheet: sheet)
        card.scroll.contentView.scroll(to: scrolled)
    }
}
