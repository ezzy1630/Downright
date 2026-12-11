import Foundation

struct WhatsNew {
    struct Release: Equatable {
        let version: String
        let notes: String
    }

    let releases: [Release]

    static let lastUnrecordedVersion = "1.0.30"

    static var runningVersion: String? {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    }

    static var bundled: WhatsNew? {
        guard let url = Bundle.main.url(forResource: "CHANGELOG", withExtension: "md"),
              // unreadable-ok: part of the app itself; What's New stays hidden.
              let changelog = try? String(contentsOf: url, encoding: .utf8)
        else { return nil }
        return WhatsNew(changelog: changelog)
    }

    init(changelog: String) {
        var sections: [(version: String, lines: [String])] = []
        var reading = false
        for line in changelog.components(separatedBy: .newlines) {
            if line.hasPrefix("## ") {
                let version = line.range(of: #"(?<=^## \[)\d+\.\d+\.\d+(?=\])"#, options: .regularExpression)
                    .map { String(line[$0]) }
                reading = version != nil
                if let version { sections.append((version, [])) }
            } else if reading {
                sections[sections.count - 1].lines.append(line)
            }
        }
        releases = sections.map { section in
            let notes = section.lines.joined(separator: "\n")
            return Release(
                version: section.version, notes: notes.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }.filter { !$0.notes.isEmpty }
    }

    func releases(after previous: String, through running: String) -> [Release] {
        releases.filter { Self.isNewer($0.version, than: previous) && !Self.isNewer($0.version, than: running) }
    }

    func latest(through running: String?) -> Release? {
        releases.first { release in running.map { !Self.isNewer(release.version, than: $0) } ?? true }
    }

    static func markdown(for releases: [Release]) -> String {
        guard releases.count > 1 else { return releases.first?.notes ?? "" }
        return releases.map { "## \($0.version)\n\n\($0.notes)" }.joined(separator: "\n\n")
    }

    static func previousVersion(recorded: String, running: String, settings: Preferences.Load) -> String? {
        let previous: String
        if !recorded.isEmpty {
            previous = recorded
        } else if settings == .loaded {
            previous = lastUnrecordedVersion
        } else {
            return nil
        }
        return isNewer(running, than: previous) ? previous : nil
    }

    private static func isNewer(_ version: String, than other: String) -> Bool {
        version.compare(other, options: .numeric) == .orderedDescending
    }
}
