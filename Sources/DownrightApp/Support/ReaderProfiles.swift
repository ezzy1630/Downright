import Foundation
import MarkdownRender

/// A reader profile changes presentation only. It never changes document text,
/// the selected theme, or the document's saved state.
enum ReaderProfileID: String, Codable, CaseIterable, Sendable {
    case documentation
    case longForm = "long-form"
    case academic
    case specification
    case github
    case presentation
}

enum ReaderTypographyScale: String, Codable, CaseIterable, Sendable {
    case compact
    case standard
    case large
    case extraLarge = "extra-large"

    var value: CGFloat {
        switch self {
        case .compact: 0.9
        case .standard: 1
        case .large: 1.12
        case .extraLarge: 1.25
        }
    }

    var title: String {
        switch self {
        case .compact: L10n.tr("Compact", context: "typographyScale")
        case .standard: L10n.tr("Standard", context: "typographyScale")
        case .large: L10n.tr("Large", context: "typographyScale")
        case .extraLarge: L10n.tr("Extra large", context: "typographyScale")
        }
    }
}

enum ReaderChromeDensity: String, Codable, CaseIterable, Sendable {
    case compact
    case comfortable
    case spacious

    var title: String {
        switch self {
        case .compact: L10n.tr("Compact", context: "chromeDensity")
        case .comfortable: L10n.tr("Comfortable", context: "chromeDensity")
        case .spacious: L10n.tr("Spacious", context: "chromeDensity")
        }
    }
}

enum ReaderMotionPreference: String, Codable, CaseIterable, Sendable {
    case followSystem = "follow-system"
    case reduced
    case full

    var title: String {
        switch self {
        case .followSystem: L10n.tr("Follow system")
        case .reduced: L10n.tr("Reduced")
        case .full: L10n.tr("Full")
        }
    }
}

struct ReaderProfile: Codable, Equatable, Hashable, Identifiable, Sendable {
    var id: String
    var name: String
    var isBuiltIn: Bool
    var typographyScale: ReaderTypographyScale
    var measureCharacters: CGFloat
    var chromeDensity: ReaderChromeDensity
    var motionPreference: ReaderMotionPreference

    init(
        id: String,
        name: String,
        isBuiltIn: Bool = false,
        typographyScale: ReaderTypographyScale = .standard,
        measureCharacters: CGFloat = 70,
        chromeDensity: ReaderChromeDensity = .comfortable,
        motionPreference: ReaderMotionPreference = .followSystem
    ) {
        self.id = id
        self.name = name
        self.isBuiltIn = isBuiltIn
        self.typographyScale = typographyScale
        self.measureCharacters = TypographyConfig.clampedMeasureCharacters(measureCharacters)
        self.chromeDensity = chromeDensity
        self.motionPreference = motionPreference
    }

    var displayName: String {
        guard isBuiltIn else { return name }
        switch id {
        case ReaderProfileID.documentation.rawValue: return L10n.tr("Documentation", context: "readerProfile")
        case ReaderProfileID.longForm.rawValue: return L10n.tr("Long-form", context: "readerProfile")
        case ReaderProfileID.academic.rawValue: return L10n.tr("Academic", context: "readerProfile")
        case ReaderProfileID.specification.rawValue: return L10n.tr("Specification", context: "readerProfile")
        case ReaderProfileID.github.rawValue: return L10n.tr("GitHub", context: "readerProfile")
        case ReaderProfileID.presentation.rawValue: return L10n.tr("Presentation", context: "readerProfile")
        default: return name
        }
    }

    static let builtIns: [ReaderProfile] = [
        ReaderProfile(id: ReaderProfileID.documentation.rawValue, name: "Documentation", isBuiltIn: true, measureCharacters: 70),
        ReaderProfile(id: ReaderProfileID.longForm.rawValue, name: "Long-form", isBuiltIn: true, typographyScale: .large, measureCharacters: 68, chromeDensity: .compact),
        ReaderProfile(id: ReaderProfileID.academic.rawValue, name: "Academic", isBuiltIn: true, measureCharacters: 68),
        ReaderProfile(id: ReaderProfileID.specification.rawValue, name: "Specification", isBuiltIn: true, typographyScale: .compact, measureCharacters: 72, chromeDensity: .comfortable),
        ReaderProfile(id: ReaderProfileID.github.rawValue, name: "GitHub", isBuiltIn: true, measureCharacters: 72, chromeDensity: .compact),
        ReaderProfile(id: ReaderProfileID.presentation.rawValue, name: "Presentation", isBuiltIn: true, typographyScale: .extraLarge, measureCharacters: 68, chromeDensity: .spacious)
    ]

    static func custom(id: String = UUID().uuidString, name: String) -> ReaderProfile {
        ReaderProfile(id: id, name: name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Custom" : name)
    }
}

protocol ReaderProfileStore: AnyObject {
    func loadCustomProfiles() -> [ReaderProfile]
    func saveCustomProfiles(_ profiles: [ReaderProfile])
    /// How the last load ended, so callers can tell the user when an
    /// unreadable profiles file was moved aside (`recovered`).
    var loadState: JSONReaderProfileStore.LoadState { get }
}

final class JSONReaderProfileStore: ReaderProfileStore {
    /// How the profiles file was read.  "Missing" and "unreadable" are
    /// different events and must not share a code path: the first is the
    /// ordinary first run, the second is a file that still holds the
    /// user's custom profiles and must never be quietly overwritten by
    /// the next save — mirroring `Preferences.Load`.
    enum LoadState: Equatable {
        case absent
        case loaded
        /// The file existed but could not be read or decoded.  The original
        /// was moved aside (`reader-profiles.json.bad`); a nil backup means
        /// even that failed and the file is still in place.
        case recovered(backup: URL?)
    }

    private let url: URL
    private let fileManager: FileManager

    private(set) var loadState: LoadState = .absent

    /// Installed by the app so a recovery reaches the user; assigning it
    /// after the fact reports immediately, mirroring `Preferences`.
    var onLoadFault: ((LoadState) -> Void)? {
        didSet {
            if case .recovered = loadState { onLoadFault?(loadState) }
        }
    }

    /// Last save failure, if any; edge-triggered through
    /// `onPersistenceFailure`, like `Preferences`.
    private(set) var lastPersistenceError: Error?
    var onPersistenceFailure: ((Error) -> Void)?

    init(url: URL, fileManager: FileManager = .default) {
        self.url = url
        self.fileManager = fileManager
    }

    func loadCustomProfiles() -> [ReaderProfile] {
        guard fileManager.fileExists(atPath: url.path) else {
            loadState = .absent
            return []
        }
        do {
            let data = try Data(contentsOf: url)
            let profiles = try JSONDecoder().decode([ReaderProfile].self, from: data)
            loadState = .loaded
            return profiles.filter { !$0.isBuiltIn }
        } catch {
            loadState = .recovered(backup: moveAside(url))
            onLoadFault?(loadState)
            return []
        }
    }

    func saveCustomProfiles(_ profiles: [ReaderProfile]) {
        // While the original file could not be moved aside, it is still on
        // disk and still the only copy of the user's profiles: writing over
        // it would destroy exactly what the recovery preserved.  Hold the
        // save (and report it as a persistence failure) until a later load
        // manages to move the original aside.  Once it was moved aside, or
        // the file loaded cleanly, saving is an explicit user action; if it
        // succeeds the file on disk is healthy again, so the recovered
        // state clears below.  A failed write leaves the recovered state
        // (and the original, unmoved file) exactly as it was.
        if case .recovered(let backup) = loadState, backup == nil {
            recordPersistenceFailure(CocoaError(.fileWriteUnknown))
            return
        }
        let custom = profiles.filter { !$0.isBuiltIn }
        do {
            let data = try JSONEncoder().encode(custom)
            try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            lastPersistenceError = nil
            loadState = .loaded
        } catch {
            recordPersistenceFailure(error)
        }
    }

    /// Edge-triggered failure reporting, mirroring `Preferences`: only the
    /// first failure of a run is reported until a write succeeds again.
    private func recordPersistenceFailure(_ error: Error) {
        let isFirstOfRun = lastPersistenceError == nil
        lastPersistenceError = error
        if isFirstOfRun { onPersistenceFailure?(error) }
    }

    /// Moves an unreadable profiles file aside under the next free
    /// `bad`/`bad.N` name so an earlier backup is never destroyed.
    /// Returns where it went, or nil if even that failed.
    private func moveAside(_ url: URL) -> URL? {
        var backup = url.appendingPathExtension("bad")
        var counter = 1
        while fileManager.fileExists(atPath: backup.path) {
            backup = url.appendingPathExtension("bad.\(counter)")
            counter += 1
        }
        do {
            try fileManager.moveItem(at: url, to: backup)
            return backup
        } catch {
            return nil
        }
    }
}
