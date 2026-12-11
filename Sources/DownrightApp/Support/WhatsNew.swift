import Foundation

/// What changed in the versions someone hasn't seen yet, from the changelog
/// the app carries with it.
struct WhatsNew {
    struct Release: Equatable {
        let version: String
        let notes: String
    }

    /// Newest first, as the changelog lists them.
    let releases: [Release]

    /// The last version that didn't record which version it was.  Someone with
    /// settings but no record came from here or earlier.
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

    /// Reads the `## [X.Y.Z]` sections.  Anything under another `##` heading —
    /// work that hasn't shipped, notes from before versions — is left out.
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

    /// Every release after `previous`, up to and including `running`.
    func releases(after previous: String, through running: String) -> [Release] {
        releases.filter { Self.isNewer($0.version, than: previous) && !Self.isNewer($0.version, than: running) }
    }

    /// The running version's release, or the newest one before it for a build
    /// the changelog doesn't name.
    func latest(through running: String?) -> Release? {
        releases.first { release in running.map { !Self.isNewer(release.version, than: $0) } ?? true }
    }

    /// A single release speaks for itself; several each need their version.
    static func markdown(for releases: [Release]) -> String {
        guard releases.count > 1 else { return releases.first?.notes ?? "" }
        return releases.map { "## \($0.version)\n\n\($0.notes)" }.joined(separator: "\n\n")
    }

    /// The version someone was on before this one, or nil when nothing is new
    /// to them: the same version, an older one, or a first install.
    ///
    /// Versions through 1.0.30 kept no record, but every launch of them wrote
    /// a settings file.  So settings without a record mean an update from one
    /// of those, and no settings mean a first install.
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
