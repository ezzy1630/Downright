import Foundation
@testable import DownrightApp

/// Deterministic local provider for tests.  It performs no I/O and is safe
/// for sample documents.
final class DeterministicLocalAIProvider: LocalAIProvider {
    let availability: LocalAIAvailability = .available

    func run(_ request: LocalAIRequest) async throws -> LocalAIResult {
        try Task.checkCancellation()
        let source = request.selection.flatMap { range in
            guard range.location >= 0, range.upperBound <= (request.source as NSString).length else { return nil }
            return (request.source as NSString).substring(with: range)
        } ?? request.source
        guard !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw LocalAIError.emptyInput }
        switch request.task {
        case .summarize:
            let sentence = source.split(whereSeparator: { ".!?\n".contains($0) }).first.map(String.init) ?? source
            return LocalAIResult(task: request.task, text: sentence.trimmingCharacters(in: .whitespaces), preview: nil)
        case .suggestTitle:
            let title = source.split(whereSeparator: { $0 == " " || $0 == "\n" }).prefix(8).joined(separator: " ")
            return LocalAIResult(task: request.task, text: title.isEmpty ? "Untitled" : title.capitalized, preview: nil)
        case .improveClarity:
            let improved = source.replacingOccurrences(of: " in order to ", with: " to ")
            let range = request.selection ?? NSRange(location: 0, length: (request.source as NSString).length)
            return LocalAIResult(
                task: request.task,
                text: improved,
                preview: LocalAIPreview(range: range, originalSource: source, proposedSource: improved)
            )
        }
    }
}

final class InMemoryTrustStorePersistence: TrustStorePersistence {
    private(set) var values: [TrustGrant]

    init(_ values: [TrustGrant] = []) { self.values = values }
    func load() throws -> [TrustGrant] { values }
    func save(_ grants: [TrustGrant]) throws { values = grants }
}
