import Foundation

enum SavedFile<Value> {
    case missing
    case loaded(Value)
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
