import Foundation

/// The one way to read a file Downright later writes back.
///
/// "No file yet" and "a file that can't be read" must never share an answer.
/// Treating the second as the first starts from defaults, and the next save
/// writes those defaults over the reader's own data. Every case is here so a
/// caller cannot merge them by accident.
enum SavedFile<Value> {
    case missing
    case loaded(Value)
    /// Something is there but could not be read or decoded. Don't write to it
    /// until `FileManager.moveAside(_:)` has kept the original.
    case unreadable(any Error)

    static func read(_ url: URL, decode: (Data) throws -> Value) -> SavedFile {
        do {
            return .loaded(try decode(Data(contentsOf: url)))
        } catch let error as CocoaError where [.fileReadNoSuchFile, .fileNoSuchFile].contains(error.code) {
            return .missing
        } catch {
            return .unreadable(error)
        }
    }

    /// For state a fresh start can replace. An unreadable original is moved
    /// aside first, so the next save destroys nothing.
    static func readOrMoveAside(_ url: URL, decode: (Data) throws -> Value) -> Value? {
        switch read(url, decode: decode) {
        case .loaded(let value): return value
        case .missing: return nil
        case .unreadable:
            FileManager.default.moveAside(url)
            return nil
        }
    }
}

extension FileManager {
    /// Renames an unreadable file to `name.bad` (or the next free `bad.N`, so
    /// an earlier backup survives). Returns where it went, or nil if it could
    /// not be moved, in which case the caller must leave the file alone.
    @discardableResult
    func moveAside(_ url: URL) -> URL? {
        var backup = url.appendingPathExtension("bad")
        var counter = 1
        while fileExists(atPath: backup.path) {
            backup = url.appendingPathExtension("bad.\(counter)")
            counter += 1
        }
        do {
            try moveItem(at: url, to: backup)
            return backup
        } catch {
            return nil
        }
    }
}
