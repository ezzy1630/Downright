import Darwin
import Foundation
import MarkdownCore

/// The public, open-only handoff. Unlike the CLI's private handoff, all
/// fields here are supplied by an untrusted caller.
public struct DocumentLink: Equatable, Sendable {
    public static let scheme = "downright"
    private static let prefix = "\(scheme)://open?"
    private static let maximumURLBytes = 4096
    private static let pathCharacters = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~/"
    )
    private static let encodedPathCharacters = pathCharacters.union(CharacterSet(charactersIn: "%"))

    public let path: String
    public let line: Int?
    public let review: Bool

    public init?(url: URL) {
        let text = url.absoluteString
        // Check the authority as written. URLComponents can, for example,
        // represent an explicitly empty port as nil.
        guard text.utf8.count <= Self.maximumURLBytes,
              text.hasPrefix(Self.prefix), !text.contains("#") else { return nil }
        let query = text.dropFirst(Self.prefix.count)
        let items = query.split(separator: "&", omittingEmptySubsequences: false)
        guard (1...3).contains(items.count) else { return nil }
        var path: String?
        var line: Int?
        var review = false
        for item in items {
            let pair = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2, let key = pair[0].removingPercentEncoding,
                  let value = pair[1].removingPercentEncoding else { return nil }
            switch key {
            case "path" where path == nil:
                guard pair[1].unicodeScalars.allSatisfy(Self.encodedPathCharacters.contains),
                      LocalLinkFile.isAbsolutePath(value), !value.hasSuffix("/") else { return nil }
                path = value
            case "line" where line == nil:
                guard let parsed = Self.positiveLine(value) else { return nil }
                line = parsed
            case "review" where !review:
                guard value == "1" else { return nil }
                review = true
            default:
                return nil
            }
        }
        guard let path else { return nil }
        self.path = path
        self.line = line
        self.review = review
    }

    static func positiveLine(_ value: String) -> Int? {
        guard value.utf8.allSatisfy({ (48...57).contains($0) }),
              let line = Int(value), line > 0 else { return nil }
        return line
    }

    public static func url(path: String, line: Int? = nil, review: Bool = false) -> URL? {
        guard LocalLinkFile.isAbsolutePath(path), !path.hasSuffix("/"),
              let encoded = path.addingPercentEncoding(withAllowedCharacters: pathCharacters)
        else { return nil }
        var text = Self.prefix + "path=" + encoded
        if let line {
            guard line > 0 else { return nil }
            text += "&line=\(line)"
        }
        if review { text += "&review=1" }
        guard text.utf8.count <= maximumURLBytes else { return nil }
        return URL(string: text)
    }

    public func openLocalFile() -> LocalLinkFile? {
        LocalLinkFile.open(path, requiresMarkdown: true)
    }
}

/// Walks a public link a component at a time. Check the mount table before
/// each lookup so even symlink destinations cannot trigger an automount.
/// Read through the verified descriptor so a replacement cannot turn the
/// initial document read into a blocking pipe or a read from another file.
public struct LocalLinkFile {
    public let url: URL
    private let handle: FileHandle
    private static let triggerPolicyLock = NSLock()

    public func readData(maximumBytes: Int? = nil) throws -> Data {
        try Self.withoutMaterialization {
            if let maximumBytes {
                return try handle.read(upToCount: maximumBytes) ?? Data()
            }
            return try handle.readToEnd() ?? Data()
        }
    }

    private static func withoutMaterialization<T>(_ operation: () throws -> T) throws -> T {
        let type = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let scope = IOPOL_SCOPE_THREAD
        let previous = getiopolicy_np(type, scope)
        guard previous >= 0, setiopolicy_np(type, scope, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0
        else { throw CocoaError(.fileReadNoPermission) }
        defer { _ = setiopolicy_np(type, scope, previous) }
        return try operation()
    }

    public static func open(_ path: String, requiresMarkdown: Bool) -> Self? {
        guard isAbsolutePath(path) else { return nil }
        // The kernel's trigger policy is process-scoped. Serialize the
        // short metadata walk and restore it before handing off to the app.
        return triggerPolicyLock.withLock {
            let type = IOPOL_TYPE_VFS_TRIGGER_RESOLVE
            let scope = IOPOL_SCOPE_PROCESS
            let previous = getiopolicy_np(type, scope)
            guard previous >= 0, setiopolicy_np(type, scope, IOPOL_VFS_TRIGGER_RESOLVE_OFF) == 0
            else { return nil }
            defer { _ = setiopolicy_np(type, scope, previous) }
            guard let volumes = LocalLinkVolumes() else { return nil }
            return try? withoutMaterialization {
                resolve(path, requiresMarkdown: requiresMarkdown, volumes: volumes)
            }
        }
    }

    private static func resolve(_ path: String, requiresMarkdown: Bool, volumes: LocalLinkVolumes) -> Self? {
        var pending = Array(path.split(separator: "/").reversed())
        var resolved: [Substring] = []
        var symlinks = 0
        var components = 0
        while let component = pending.popLast() {
            components += 1
            guard components <= Int(PATH_MAX) else { return nil }
            if component == "." { continue }
            if component == ".." {
                if !resolved.isEmpty { resolved.removeLast() }
                continue
            }
            let candidate = "/" + (resolved + [component]).joined(separator: "/")
            var status = stat()
            guard candidate.utf8.count < Int(PATH_MAX), volumes.permits(candidate),
                  fstatat(AT_FDCWD, candidate, &status, AT_SYMLINK_NOFOLLOW | AT_SYMLINK_NOFOLLOW_ANY) == 0,
                  status.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
            switch status.st_mode & S_IFMT {
            case S_IFLNK:
                symlinks += 1
                guard symlinks <= 32, let target = symlinkTarget(candidate), !target.hasSuffix("/") || !pending.isEmpty
                else { return nil }
                if target.hasPrefix("/") {
                    guard isAbsolutePath(target) else { return nil }
                    resolved.removeAll()
                }
                pending.append(contentsOf: target.split(separator: "/").reversed())
            case S_IFDIR where !pending.isEmpty:
                resolved.append(component)
            case S_IFREG where pending.isEmpty:
                if requiresMarkdown {
                    let ext = (String(component) as NSString).pathExtension.lowercased()
                    guard DocumentIO.markdownExtensions.contains(ext) else { return nil }
                }
                return openRegularFile(candidate, expected: status)
            default:
                return nil
            }
        }
        return nil
    }

    fileprivate static func isAbsolutePath(_ path: String) -> Bool {
        path.hasPrefix("/") && !path.hasPrefix("//") && path.utf8.count < Int(PATH_MAX)
            && path.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
    }

    private static func symlinkTarget(_ path: String) -> String? {
        let parent = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        let directory = Darwin.open(parent, O_SEARCH | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard directory >= 0 else { return nil }
        defer { close(directory) }
        var bytes = [UInt8](repeating: 0, count: Int(PATH_MAX))
        let count = bytes.withUnsafeMutableBytes { readlinkat(directory, name, $0.baseAddress, $0.count) }
        guard count > 0, count < bytes.count, let target = String(bytes: bytes[..<count], encoding: .utf8),
              !target.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return target
    }

    private static func openRegularFile(_ path: String, expected: stat) -> Self? {
        let descriptor = Darwin.open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_NOCTTY)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var status = stat()
        var volume = statfs()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG,
              status.st_dev == expected.st_dev, status.st_ino == expected.st_ino,
              status.st_flags & UInt32(SF_DATALESS) == 0,
              fstatfs(descriptor, &volume) == 0, LocalLinkVolumes.isLocalFileVolume(volume)
        else { return nil }
        return Self(url: URL(fileURLWithPath: path, isDirectory: false), handle: handle)
    }
}

struct LocalLinkVolumes {
    private let mounts: [String: Bool]

    init?() {
        var pointer: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&pointer, MNT_NOWAIT)
        guard let pointer else { return nil }
        defer { free(pointer) }
        guard count > 0 else { return nil }
        var mounts: [String: Bool] = [:]
        for volume in UnsafeBufferPointer(start: pointer, count: Int(count)) {
            guard let path = Self.string(volume.f_mntonname) else { return nil }
            let key = Self.mountKey(path)
            if key == "/", path != "/" { continue } // APFS Data's alias for the root
            mounts[key] = (mounts[key] ?? true) && Self.isLocalFileVolume(volume)
        }
        self.init(mounts: mounts)
    }

    init(mounts: [String: Bool]) {
        self.mounts = mounts
    }

    func permits(_ path: String) -> Bool {
        let key = Self.mountKey(path)
        let components = key.split(separator: "/")
        switch components.first {
        case "net", "network", "home": return false
        case "volumes" where components.count >= 2:
            // Unknown volume names may be stale or automounter triggers.
            guard mounts["/volumes/" + components[1]] == true else { return false }
        default: break
        }
        var prefix = ""
        for component in components {
            prefix += "/" + component
            if mounts[prefix] == false { return false }
        }
        return mounts["/"] == true
    }

    static func isLocalFileVolume(_ volume: statfs) -> Bool {
        let onDiskFileSystems: Set<String> = ["apfs", "hfs", "exfat", "msdos", "ntfs", "udf", "cd9660"]
        guard volume.f_flags & UInt32(MNT_LOCAL) != 0,
              volume.f_flags & UInt32(MNT_AUTOMOUNTED) == 0,
              let fileSystem = string(volume.f_fstypename) else { return false }
        return onDiskFileSystems.contains(fileSystem)
    }

    private static func mountKey(_ path: String) -> String {
        let key = path.precomposedStringWithCanonicalMapping.lowercased()
        let dataVolume = "/system/volumes/data"
        if key == dataVolume { return "/" }
        if key.hasPrefix(dataVolume + "/") { return String(key.dropFirst(dataVolume.count)) }
        return key
    }

    private static func string<T>(_ tuple: T) -> String? {
        withUnsafeBytes(of: tuple) { bytes in
            guard let end = bytes.firstIndex(of: 0) else { return nil }
            return String(bytes: bytes[..<end], encoding: .utf8)
        }
    }
}
