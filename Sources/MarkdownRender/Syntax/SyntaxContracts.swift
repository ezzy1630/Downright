import Foundation

public enum SyntaxToken: String, Sendable, CaseIterable {
    case plain, keyword, string, number, comment, type, function, variable
    case constant, `operator`, punctuation, attribute
    case diffAdded, diffRemoved, diffHeader
}

public struct SyntaxRun: Sendable, Equatable {
    public var range: NSRange
    public var token: SyntaxToken

    public init(range: NSRange, token: SyntaxToken) {
        self.range = range
        self.token = token
    }
}

public protocol SyntaxHighlighter: AnyObject {
    func highlight(_ code: String, language: String?) -> [SyntaxRun]
    func supports(language: String) -> Bool
}
