import Foundation
import MarkdownCore

/// Reads and parses a file off the main thread while its window is being
/// built, so an open costs the longer of the two instead of their sum.
final class DocumentLoad: @unchecked Sendable {
    struct Contents {
        let snapshot: (text: String, fidelity: ByteFidelity, data: Data)
        let parsed: ParsedDocument
    }

    private let finished = DispatchGroup()
    /// Written once, before `finished` empties.
    private var result: Result<Contents, Error>!

    init(_ url: URL) {
        DispatchQueue.global(qos: .userInteractive).async(group: finished) {
            self.result = Result {
                let snapshot = try DocumentIO.readSnapshot(contentsOf: url.resolvingSymlinksInPath())
                return Contents(snapshot: snapshot, parsed: MarkdownParser.parse(snapshot.text))
            }
        }
    }

    func wait() throws -> Contents {
        finished.wait()
        return try result.get()
    }
}
