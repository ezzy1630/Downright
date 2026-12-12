import Foundation

enum DocumentTrustState: String, Codable, CaseIterable, Sendable {
    case standard
    case trustedFolder
    case rawSource

    var title: String {
        switch self {
        case .standard: L10n.tr("Standard", context: "trustState")
        case .trustedFolder: L10n.tr("Trusted Folder")
        case .rawSource: L10n.tr("Raw Source")
        }
    }
}

enum TrustEffect: String, Codable, CaseIterable, Hashable, Sendable {
    case openExternalLink
    case loadRemoteAsset
    case readLocalAsset
    case launchPathOrEditor
    case automationAppIntent

    var title: String {
        switch self {
        case .openExternalLink: L10n.tr("Open an external link")
        case .loadRemoteAsset: L10n.tr("Load a remote image")
        case .readLocalAsset: L10n.tr("Read a local asset")
        case .launchPathOrEditor: L10n.tr("Open a path or editor")
        case .automationAppIntent: L10n.tr("Run an app or automation intent")
        }
    }
}

enum TrustScope: String, Codable, CaseIterable, Sendable {
    case file
    case folder
}

enum TrustDecision: String, Codable, Sendable {
    case allow
    case deny
    case ask
}

struct TrustTarget: Sendable, Equatable {
    let displayName: String
    let canonicalPath: String?
    let externalURL: String?

    init(displayName: String, canonicalPath: String? = nil, externalURL: String? = nil) {
        self.displayName = displayName
        self.canonicalPath = canonicalPath
        self.externalURL = externalURL
    }
}

struct TrustRequest: Sendable, Equatable {
    let effect: TrustEffect
    let target: TrustTarget
    let documentPath: String?

    init(effect: TrustEffect, target: TrustTarget, documentURL: URL? = nil) {
        self.effect = effect
        self.target = target
        self.documentPath = documentURL.flatMap(DocumentTrust.canonicalFilePath)?.path
    }
}

struct TrustGrant: Codable, Hashable, Sendable {
    let scope: TrustScope
    let canonicalPath: String
    let effects: Set<TrustEffect>
    let externalURL: String?

    init(scope: TrustScope, canonicalPath: String, effects: Set<TrustEffect>, externalURL: String? = nil) {
        self.scope = scope
        self.canonicalPath = canonicalPath
        self.effects = effects
        self.externalURL = externalURL
    }
}

struct DocumentTrust: Sendable {
    let state: DocumentTrustState
    let grants: [TrustGrant]

    init(state: DocumentTrustState = .standard, grants: [TrustGrant] = []) {
        self.state = state
        self.grants = grants
    }

    func decision(for request: TrustRequest) -> TrustDecision {
        guard state != .rawSource else { return .deny }
        guard let scopePath = request.target.canonicalPath ?? request.documentPath else { return .ask }
        let target = URL(fileURLWithPath: scopePath)
        let matching = grants.contains { grant in
            guard grant.effects.contains(request.effect) else { return false }
            guard request.target.externalURL == grant.externalURL else { return false }
            let root = URL(fileURLWithPath: grant.canonicalPath)
            switch grant.scope {
            case .file:
                return target.path == root.path
            case .folder:
                return DocumentTrust.isWithin(target, root)
            }
        }
        return matching ? .allow : .ask
    }

    static func canonicalFilePath(_ url: URL) -> URL? {
        guard url.isFileURL else { return nil }
        return url.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
    }

    static func isWithin(_ child: URL, _ root: URL) -> Bool {
        let childParts = child.standardizedFileURL.pathComponents
        let rootParts = root.standardizedFileURL.pathComponents
        guard childParts.count >= rootParts.count else { return false }
        return Array(childParts.prefix(rootParts.count)) == rootParts
    }

    static func folderScope(for target: URL, isDirectory: Bool) -> URL {
        isDirectory ? target : target.deletingLastPathComponent()
    }
}
