import AppKit
import MarkdownCore
import MarkdownRender

/// The version timeline (§8.3, `⌘⇧V`).
///
/// A separate window rather than an in-window overlay (§15 Q6): scrubbing
/// through a month of an agent's rewrites is a *comparison* activity, and the
/// document you are comparing against needs to stay visible next to it.
@MainActor
final class VersionTimelineWindowController: NSWindowController {
    private let markdownDocument: MarkdownDocument
    private let previewStorage = NSTextStorage()
    private var preview: MarkdownContainerView!
    private let timeline = VersionTimelineView()
    private var versions: [SnapshotStore.VersionRecord] = []
    private var styleSheet: StyleSheet

    init(document: MarkdownDocument, styleSheet: StyleSheet) {
        self.markdownDocument = document
        self.styleSheet = styleSheet
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 880, height: 720),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: false
        )
        window.title = L10n.tr("History — %@", markdownDocument.displayName)
        super.init(window: window)
        build()
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    private func build() {
        versions = markdownDocument.versions()
        preview = MarkdownContainerView(storage: previewStorage)
        preview.textView.styleSheet = styleSheet
        preview.textView.mode = .read
        preview.translatesAutoresizingMaskIntoConstraints = false

        timeline.styleSheet = styleSheet
        timeline.versions = versions
        timeline.selectedIndex = max(0, versions.count - 1)
        timeline.delegate = self
        timeline.translatesAutoresizingMaskIntoConstraints = false

        let root = NSView()
        root.addSubview(preview)
        root.addSubview(timeline)
        NSLayoutConstraint.activate([
            preview.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            preview.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            preview.topAnchor.constraint(equalTo: root.topAnchor),

            timeline.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            timeline.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            timeline.topAnchor.constraint(equalTo: preview.bottomAnchor),
            timeline.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            timeline.heightAnchor.constraint(equalToConstant: 96),
        ])
        window?.contentView = root

        if versions.isEmpty {
            showEmptyState(in: root)
        } else if let newest = versions.last {
            show(newest)
        }
    }

    private func showEmptyState(in root: NSView) {
        let label = NSTextField(wrappingLabelWithString: L10n.tr("""
        No history yet.

        Downright snapshots this file every time something outside the app \
        rewrites it. Come back after an agent has touched it.
        """))
        label.alignment = .center
        label.textColor = .secondaryLabelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        label.maximumNumberOfLines = 0
        label.preferredMaxLayoutWidth = 384
        root.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: root.centerYAnchor),
            label.widthAnchor.constraint(lessThanOrEqualToConstant: 380),
        ])
    }

    /// Renders one version, highlighting what changed relative to the version
    /// immediately before it — so scrubbing shows changes *between steps*
    /// rather than against the current buffer.
    private func show(_ record: SnapshotStore.VersionRecord) {
        guard let text = SnapshotStore.shared.text(for: record) else {
            // Say so in the preview instead of leaving the previous
            // version on screen pretending to be this one.
            let message = L10n.tr("Could not read this version.")
            previewStorage.replaceCharacters(
                in: NSRange(location: 0, length: previewStorage.length), with: message
            )
            preview.textView.changeMarks = []
            preview.textView.update(document: MarkdownParser.parse(message), dirty: .wholesale)
            return
        }
        previewStorage.replaceCharacters(
            in: NSRange(location: 0, length: previewStorage.length), with: text
        )
        let parsed = MarkdownParser.parse(text)
        preview.textView.update(document: parsed, dirty: .wholesale)

        guard let index = versions.firstIndex(of: record), index > 0,
              let previous = SnapshotStore.shared.text(for: versions[index - 1])
        else {
            preview.textView.changeMarks = []
            return
        }
        preview.textView.changeMarks = TextDiff.hunks(old: previous, new: text).map {
            MarkdownTextView.ChangeMark(
                kind: $0.kind,
                range: TextDiff.anchorRange(for: $0, inNewTextOfLength: (text as NSString).length),
                words: $0.wordRanges,
                deletedText: $0.kind == .deleted
                    ? (previous as NSString).substring(with: $0.oldRange) : ""
            )
        }
    }
}

extension VersionTimelineWindowController: VersionTimelineDelegate {
    func versionTimeline(_ view: VersionTimelineView, didScrubTo record: SnapshotStore.VersionRecord) {
        show(record)
    }

    func versionTimeline(_ view: VersionTimelineView, didRequestRestore record: SnapshotStore.VersionRecord) {
        // A version the preview already reports unreadable must not be
        // promised a replacement it cannot deliver: say so instead of
        // showing the restore alert and then failing silently.
        guard SnapshotStore.shared.text(for: record) != nil else {
            reportUnreadableVersion()
            return
        }
        let alert = NSAlert()
        alert.messageText = L10n.tr("Restore this version?")
        alert.informativeText = L10n.tr(
            "The current text is replaced with the version from %@. This is an ordinary edit — ⌘Z undoes it.",
            L10n.formatDate(record.date, dateStyle: .medium, timeStyle: .short)
        )
        alert.addButton(withTitle: L10n.tr("Restore"))
        alert.addButton(withTitle: L10n.tr("Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        // The version may have been pruned or damaged since the preview, so
        // the restore itself still gets the last word — and a failure keeps
        // this window open with the reason on screen instead of closing as
        // if the restore had happened.
        guard markdownDocument.restore(version: record) else {
            reportUnreadableVersion()
            return
        }
        close()
    }

    private func reportUnreadableVersion() {
        let alert = NSAlert()
        alert.messageText = L10n.tr("Could not read this version.")
        alert.informativeText = L10n.tr("This version was not restored.")
        alert.addButton(withTitle: L10n.tr("OK"))
        alert.alertStyle = .warning
        alert.runModal()
    }
}
