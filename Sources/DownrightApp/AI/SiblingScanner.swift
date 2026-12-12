import Foundation
import MarkdownCore

/// Agents don't write one file, they write six into the same folder.  When the
/// reader searches sibling files we scan the containing directory — plus one
/// level into `docs/`, `plans/`, `.claude/` and friends.  Nothing is listed or
/// watched until that search first opens.
final class SiblingScanner {
    struct Sibling: Identifiable, Equatable {
        var id: String { url.path }
        var url: URL
        var displayName: String
        var modified: Date
        var group: String?
        var isCurrent: Bool
    }

    private(set) var siblings: [Sibling] = []
    var onChange: (() -> Void)?

    private let documentURL: URL
    let extraDirectories: [String]
    private var watcher: FileWatcher?
    private let markdownExtensions: Set<String> = Set(DocumentIO.markdownExtensions)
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

    private func startWatching() {
        watcher = FileWatcher(url: documentURL.deletingLastPathComponent(), watchesDirectory: true) { [weak self] _ in
            self?.scan()
        }
    }
}
