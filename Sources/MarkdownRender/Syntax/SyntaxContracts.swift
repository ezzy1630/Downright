import Foundation


/// A highlight class.  Deliberately small — a themeable palette, not a grammar
/// taxonomy — because `CodeTheme` has exactly these slots and VS Code / Shiki
/// themes have to map onto it (§11.2).
public enum SyntaxToken: String, Sendable, CaseIterable {
    case plain, keyword, string, number, comment, type, function, variable
    case constant, `operator`, punctuation, attribute
    case diffAdded, diffRemoved, diffHeader
}

/// One classified span.  `range` is in UTF-16 units of the code string handed
/// to `highlight`, so it can be applied to text storage without conversion.
public struct SyntaxRun: Sendable, Equatable {
    public var range: NSRange
    public var token: SyntaxToken

    public init(range: NSRange, token: SyntaxToken) {
        self.range = range
        self.token = token
    }
}

/// Pluggable so a tree-sitter backend can replace the built-in one later
/// without touching the decoration engine.
///
/// Implementations must return runs that are ascending, non-overlapping, and
/// entirely inside the input.  The decoration engine applies them in order and
/// does not sort or clamp.
public protocol SyntaxHighlighter: AnyObject {
    func highlight(_ code: String, language: String?) -> [SyntaxRun]
    func supports(language: String) -> Bool
}
