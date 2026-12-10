import AppKit
import MarkdownCore
import MarkdownRender

/// Compare any two files, or two versions of one file, as a **rendered** diff
/// (§9.3) — not two columns of `+`/`-` source lines.  Changed blocks get a
/// margin bar and changed words are highlighted inside the prose on the side
/// they belong to, which is the same treatment §8.1 gives an external write.
@MainActor
final class CompareWindowController: NSWindowController {
    private let leftStorage = NSTextStorage()
    private let rightStorage = NSTextStorage()
    private var leftContainer: MarkdownContainerView?
    private var rightContainer: MarkdownContainerView?
    private var scrollLocked = true
    private var isSyncingScroll = false
    /// Tokens returned by the block-based scroll observers.  Removing
    /// `self` in `deinit` does nothing for those — each token must be
    /// removed explicitly or the closures (and their weak captures'
    /// targets' scroll views) outlive this window.
    private var scrollObserverTokens: [NSObjectProtocol] = []
    private var styleSheet = StyleSheet(theme: ThemeStore.shared.current, appearance: NSApp.effectiveAppearance)

    convenience init(left: URL, right: URL) {
        func readSide(_ url: URL) -> (text: String, error: String?) {
            do {
                return (try DocumentIO.read(contentsOf: url).text, nil)
            } catch {
                // An unreadable side is shown as the error itself, in
                // place of the document — never as a fake empty file that
                // reads as "everything on the other side was added".
                let message = L10n.tr(
                    "Could not read %@. %@", url.lastPathComponent,
                    error.localizedDescription
                )
                return ("", message)
            }
        }
        let leftSide = readSide(left)
        let rightSide = readSide(right)
        self.init(
            leftText: leftSide.text, leftTitle: left.lastPathComponent,
            rightText: rightSide.text, rightTitle: right.lastPathComponent,
            documentURL: left,
            leftError: leftSide.error, rightError: rightSide.error
        )
    }

    init(
        leftText: String, leftTitle: String, rightText: String, rightTitle: String,
        documentURL: URL?, leftError: String? = nil, rightError: String? = nil
    ) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1180, height: 760),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: false
        )
        window.title = "\(leftTitle) ⟷ \(rightTitle)"
        super.init(window: window)
        build(
            leftText: leftText, leftTitle: leftTitle, rightText: rightText, rightTitle: rightTitle,
            leftError: leftError, rightError: rightError
        )
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    private func build(
        leftText: String, leftTitle: String, rightText: String, rightTitle: String,
        leftError: String?, rightError: String?
    ) {
        leftStorage.replaceCharacters(in: NSRange(location: 0, length: 0), with: leftText)
        rightStorage.replaceCharacters(in: NSRange(location: 0, length: 0), with: rightText)

        // A side that could not be read shows its error in place of the
        // document; there is nothing honest to diff against it.
        let leftContent: NSView
        if let leftError {
            leftContent = errorPane(message: leftError)
        } else {
            let container = MarkdownContainerView(storage: leftStorage)
            leftContainer = container
            container.textView.styleSheet = styleSheet
            container.textView.mode = .read
            container.textView.update(document: MarkdownParser.parse(leftText), dirty: .wholesale)
            leftContent = container
        }

        let rightContent: NSView
        if let rightError {
            rightContent = errorPane(message: rightError)
        } else {
            let container = MarkdownContainerView(storage: rightStorage)
            rightContainer = container
            container.textView.styleSheet = styleSheet
            container.textView.mode = .read
            container.textView.update(document: MarkdownParser.parse(rightText), dirty: .wholesale)
            rightContent = container
        }

        if leftError == nil, rightError == nil, let leftContainer, let rightContainer {
            // Diff each direction so deletions mark up on the left and insertions
            // on the right, rather than both sides showing the same hunk list.
            let forward = TextDiff.hunks(old: leftText, new: rightText)
            rightContainer.textView.changeMarks = forward.map {
                MarkdownTextView.ChangeMark(
                    kind: $0.kind,
                    range: TextDiff.anchorRange(for: $0, inNewTextOfLength: (rightText as NSString).length),
                    words: $0.wordRanges,
                    deletedText: $0.kind == .deleted
                        ? (leftText as NSString).substring(with: $0.oldRange) : ""
                )
            }
            let backward = TextDiff.hunks(old: rightText, new: leftText)
            leftContainer.textView.changeMarks = backward.map {
                MarkdownTextView.ChangeMark(
                    kind: $0.kind,
                    range: TextDiff.anchorRange(for: $0, inNewTextOfLength: (leftText as NSString).length),
                    words: $0.wordRanges,
                    deletedText: $0.kind == .deleted
                        ? (rightText as NSString).substring(with: $0.oldRange) : ""
                )
            }
        }

        let split = ThemedSplitView(styleSheet: styleSheet)
        split.translatesAutoresizingMaskIntoConstraints = false
        split.addArrangedSubview(pane(titled: leftTitle, content: leftContent))
        split.addArrangedSubview(pane(titled: rightTitle, content: rightContent))

        let root = NSView()
        root.addSubview(split)
        NSLayoutConstraint.activate([
            split.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            split.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            split.topAnchor.constraint(equalTo: root.topAnchor),
            split.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        window?.contentView = root

        if let leftContainer, let rightContainer {
            observeScroll(leftContainer, mirror: rightContainer)
            observeScroll(rightContainer, mirror: leftContainer)
        }

        let toolbar = NSToolbar(identifier: "CompareToolbar")
        toolbar.delegate = self
        window?.toolbar = toolbar
    }

    private func pane(titled title: String, content: NSView) -> NSView {
        let header = NSTextField(labelWithString: title)
        header.font = .systemFont(ofSize: 11, weight: .medium)
        header.textColor = .secondaryLabelColor
        header.translatesAutoresizingMaskIntoConstraints = false

        let pane = NSView()
        content.translatesAutoresizingMaskIntoConstraints = false
        pane.addSubview(header)
        pane.addSubview(content)
        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: pane.leadingAnchor, constant: 12),
            header.topAnchor.constraint(equalTo: pane.topAnchor, constant: 6),
            content.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
            content.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 6),
            content.bottomAnchor.constraint(equalTo: pane.bottomAnchor),
        ])
        return pane
    }

    /// A pane standing in for a document that could not be read.
    private func errorPane(message: String) -> NSView {
        ErrorPaneView(message: message)
    }

    /// Scroll-locked by default: comparing two documents means reading the same
    /// place in both.  Locking on *fraction* rather than on point offset keeps
    /// the panes together even when one side is substantially longer.
    private func observeScroll(_ source: MarkdownContainerView, mirror: MarkdownContainerView) {
        source.scrollView.contentView.postsBoundsChangedNotifications = true
        let token = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: source.scrollView.contentView, queue: .main
        ) { [weak self, weak source, weak mirror] _ in
            MainActor.assumeIsolated {
                guard let self, self.scrollLocked, !self.isSyncingScroll,
                      let source, let mirror else { return }
                self.isSyncingScroll = true
                defer { self.isSyncingScroll = false }

                let sourceHeight = max(1, (source.scrollView.documentView?.bounds.height ?? 1)
                    - source.scrollView.contentView.bounds.height)
                let fraction = min(1, max(0, source.scrollView.contentView.bounds.origin.y / sourceHeight))
                let mirrorHeight = max(1, (mirror.scrollView.documentView?.bounds.height ?? 1)
                    - mirror.scrollView.contentView.bounds.height)
                mirror.scrollView.contentView.scroll(to: NSPoint(x: 0, y: fraction * mirrorHeight))
                mirror.scrollView.reflectScrolledClipView(mirror.scrollView.contentView)
            }
        }
        scrollObserverTokens.append(token)
    }

    @objc private func toggleScrollLock(_ sender: NSButton) {
        scrollLocked = sender.state == .on
    }

    deinit {
        for token in scrollObserverTokens {
            NotificationCenter.default.removeObserver(token)
        }
    }
}

/// A pane standing in for a document that could not be read.  The wrapping
/// label measures against an explicit width taken from the laid-out pane —
/// without a `preferredMaxLayoutWidth` it reports a single long line, so a
/// wrapped error message clips to one line instead of breaking at the pane
/// edge.  Same pattern as the constrained labels in `TrustPromptView`.
private final class ErrorPaneView: NSView {
    private let label: NSTextField

    init(message: String) {
        label = NSTextField(wrappingLabelWithString: message)
        super.init(frame: .zero)
        label.font = .systemFont(ofSize: 12)
        label.textColor = .secondaryLabelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    override func layout() {
        // The pane's laid-out width minus its 12pt margins on both sides.
        // Set before `super.layout()` so the label wraps (and sizes its
        // height) at the width it will actually be given.
        let width = max(0, bounds.width - 24)
        if label.preferredMaxLayoutWidth != width {
            label.preferredMaxLayoutWidth = width
        }
        super.layout()
    }
}

extension CompareWindowController: NSToolbarDelegate {
    private static let lockItem = NSToolbarItem.Identifier("scrollLock")

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, Self.lockItem]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, Self.lockItem]
    }

    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        guard identifier == Self.lockItem else { return nil }
        let button = NSButton(
            image: NSImage(systemSymbolName: "link", accessibilityDescription: L10n.tr("Scroll lock")) ?? NSImage(),
            target: self, action: #selector(toggleScrollLock(_:))
        )
        button.setButtonType(.pushOnPushOff)
        button.state = .on
        button.bezelStyle = .texturedRounded
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.view = button
        item.label = L10n.tr("Scroll Lock")
        return item
    }
}
