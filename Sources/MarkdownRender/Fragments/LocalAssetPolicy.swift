import Foundation

public struct LocalAssetRequest: Sendable, Equatable {
    public let url: URL
    public let isSafeRelative: Bool

    public init(url: URL, isSafeRelative: Bool) {
        self.url = url
        self.isSafeRelative = isSafeRelative
    }
}

public enum LocalAssetPolicy {
    public static func request(raw: String, documentURL: URL?) -> LocalAssetRequest? {
        guard !raw.isEmpty, let documentURL,
              let document = canonicalFileURL(documentURL) else { return nil }

        let relative = !raw.hasPrefix("/") && !raw.hasPrefix("~") && !raw.contains("://")
        let hasTraversal = raw.split(separator: "/", omittingEmptySubsequences: false)
            .contains("..")

        let candidate: URL
        if raw.contains("://") {
            guard let parsed = URL(string: raw), parsed.isFileURL else { return nil }
            candidate = parsed
        } else if raw.hasPrefix("~") {
            candidate = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath)
        } else if raw.hasPrefix("/") {
            candidate = URL(fileURLWithPath: raw)
        } else {
            candidate = URL(fileURLWithPath: raw, relativeTo: document.deletingLastPathComponent())
        }

        guard let canonical = canonicalFileURL(candidate) else { return nil }
        let safeRelative = relative && !hasTraversal
            && isWithin(canonical, document.deletingLastPathComponent())
        return LocalAssetRequest(url: canonical, isSafeRelative: safeRelative)
    }

    public static func allows(
        _ request: LocalAssetRequest,
        authorizer: ((URL) -> Bool)? = nil
    ) -> Bool {
        request.isSafeRelative || authorizer?(request.url) == true
    }

    public static func canonicalFileURL(_ url: URL) -> URL? {
        guard url.isFileURL else { return nil }
        return url.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
    }

    public static func isWithin(_ child: URL, _ root: URL) -> Bool {
        guard let child = canonicalFileURL(child), let root = canonicalFileURL(root) else {
            return false
        }
        let childParts = child.pathComponents
        let rootParts = root.pathComponents
        guard childParts.count >= rootParts.count else { return false }
        return Array(childParts.prefix(rootParts.count)) == rootParts
    }
}
