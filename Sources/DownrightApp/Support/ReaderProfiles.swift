import Foundation
import MarkdownRender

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

enum ReaderProfileChange {
    case upsert(ReaderProfile)
    case remove(id: String)

    func apply(to profiles: inout [ReaderProfile]) {
        switch self {
        case .upsert(let profile):
            guard !profile.isBuiltIn else { return }
            if let index = profiles.firstIndex(where: { $0.id == profile.id }) {
                profiles[index] = profile
            } else {
                profiles.append(profile)
            }
        case .remove(let id):
            profiles.removeAll { $0.id == id }
        }
    }
}

@MainActor
protocol ReaderProfileStore: AnyObject {
    func loadCustomProfiles() -> [ReaderProfile]
    func save(_ change: ReaderProfileChange) -> [ReaderProfile]?
    var loadState: JSONReaderProfileStore.LoadState { get }
}

final class JSONReaderProfileStore: ReaderProfileStore {
    enum LoadState: Equatable {
        case absent
        case loaded
        case recovered(backup: URL?)
    }

    private let url: URL
    private let fileManager: FileManager

    private(set) var loadState: LoadState = .absent

    var onLoadFault: ((LoadState) -> Void)? {
        didSet {
            if case .recovered = loadState { onLoadFault?(loadState) }
        }
    }

    private(set) var lastPersistenceError: Error?
    var onPersistenceFailure: ((Error) -> Void)?

    init(url: URL, fileManager: FileManager = .default) {
        self.url = url
        self.fileManager = fileManager
    }

    func loadCustomProfiles() -> [ReaderProfile] {
        switch SavedFile.read(url, decode: { try JSONDecoder().decode([ReaderProfile].self, from: $0) }) {
        case .missing:
            if case .recovered = loadState { return [] }
            loadState = .absent
            return []
        case .unreadable:
            return recoverUnreadableFile()
        case .loaded(let profiles):
            loadState = .loaded
            return profiles.filter { !$0.isBuiltIn }
        }
    }

    private func recoverUnreadableFile() -> [ReaderProfile] {
        loadState = .recovered(backup: fileManager.moveAside(url))
        onLoadFault?(loadState)
        return []
    }

    func save(_ change: ReaderProfileChange) -> [ReaderProfile]? {
        var profiles = loadState == .recovered(backup: nil) ? [] : loadCustomProfiles()
        guard loadState != .recovered(backup: nil) else {
            recordPersistenceFailure(CocoaError(.fileWriteUnknown))
            return nil
        }
        change.apply(to: &profiles)
        do {
            let data = try JSONEncoder().encode(profiles)
            try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            lastPersistenceError = nil
            loadState = .loaded
            return profiles
        } catch {
            recordPersistenceFailure(error)
            return nil
        }
    }

    private func recordPersistenceFailure(_ error: Error) {
        let isFirstOfRun = lastPersistenceError == nil
        lastPersistenceError = error
        if isFirstOfRun { onPersistenceFailure?(error) }
    }
}
