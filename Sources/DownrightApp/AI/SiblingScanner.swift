import Foundation
import MarkdownCore

/// Sibling files (§8.7).
///
/// Agents don't write one file, they write six into the same folder.  When the
/// reader searches sibling files we scan the containing directory — plus one
/// level into `docs/`, `plans/`, `.claude/` and friends.  Nothing is listed or
/// watched until that search first opens.
///
/// Explicitly **not** an index and **not** a vault (§2).  No database, no
/// crawl, no "open folder" ceremony: one shallow directory listing, sorted by
/// modification time, recomputed when the directory changes.
final class SiblingScanner {
    struct Sibling: Identifiable, Equatable {
        var id: String { url.path }
        var url: URL
        var displayName: String
        var modified: Date
        /// Relative label for files found one level down, e.g. "docs".
        var group: String?
        var isCurrent: Bool
    }

    private(set) var siblings: [Sibling] = []
    var onChange: (() -> Void)?

    private let documentURL: URL
    /// Readable so the window can tell whether a settings change actually
    /// invalidated this scanner before rebuilding it.
    let extraDirectories: [String]
    private var watcher: FileWatcher?
    private let markdownExtensions: Set<String> = Set(DocumentIO.markdownExtensions)
    /// A directory full of agent output can be large; a hard cap keeps the
    /// sidebar a glance rather than a file browser.
    private let limit = 200
    private let scanQueue = DispatchQueue(label: "com.ezzy.downright.sibling-scan", qos: .utility)
    private var scanGeneration: UInt64 = 0

    init(documentURL: URL, extraDirectories: [String]) {
        self.documentURL = documentURL.resolvingSymlinksInPath()
        self.extraDirectories = extraDirectories
        scan(synchronously: true)
        startWatching()
    }

    deinit { watcher?.stop() }

    // MARK: - Scanning

    /// Lists the folder.  The first listing is synchronous so the search has
    /// files to read; rescans after a change run off the main thread.
    func scan(synchronously: Bool = false) {
        scanGeneration &+= 1
        if synchronously {
            siblings = listSiblings()
            onChange?()
            return
        }

        let generation = scanGeneration
        scanQueue.async { [weak self] in
            guard let self else { return }
            let found = self.listSiblings()
            DispatchQueue.main.async {
                guard self.scanGeneration == generation else { return }
                self.siblings = found
                self.onChange?()
            }
        }
    }

    private func listSiblings() -> [Sibling] {
        let directory = documentURL.deletingLastPathComponent()
        var found: [Sibling] = []
        found.append(contentsOf: markdownFiles(in: directory, group: nil))

        for name in extraDirectories {
            let sub = directory.appendingPathComponent(name, isDirectory: true)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: sub.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else { continue }
            found.append(contentsOf: markdownFiles(in: sub, group: name))
        }

        found.sort { a, b in
            if a.isCurrent != b.isCurrent { return a.isCurrent }
            return a.modified > b.modified
        }
        return Array(found.prefix(limit))
    }

    private func markdownFiles(in directory: URL, group: String?) -> [Sibling] {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: keys, options: [.skipsSubdirectoryDescendants]
        ) else { return [] }

        return entries.compactMap { url -> Sibling? in
            guard markdownExtensions.contains(url.pathExtension.lowercased()) else { return nil }
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true else { return nil }

            return Sibling(
                url: url,
                displayName: url.deletingPathExtension().lastPathComponent,
                modified: values.contentModificationDate ?? .distantPast,
                group: group,
                isCurrent: url.resolvingSymlinksInPath() == documentURL
            )
        }
    }

    // MARK: - Watching

    /// Watching the *directory* rather than each file means a newly written
    /// sibling appears without a rescan timer — which is the case that matters,
    /// since the sixth file usually arrives after you have opened the first.
    private func startWatching() {
        watcher = FileWatcher(url: documentURL.deletingLastPathComponent(), watchesDirectory: true) { [weak self] _ in
            self?.scan()
        }
    }
}
