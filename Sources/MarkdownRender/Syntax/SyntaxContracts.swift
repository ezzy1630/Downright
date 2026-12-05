import Foundation

// The code-highlighting surface (§11.3).
//
// §12 names SwiftTreeSitter + Neon.  Taken literally that is one SPM grammar
// package per language — twenty-plus large C targets — to colour code *blocks*
// inside prose.  That is a bad trade for this app: the grammars dominate build
// time and binary size, and the Quick Look extension (§10, <400ms, <60MB) has
// to pay for them too.  So the shipped implementation is a hand-written
// single-pass lexer.
//
// `BuiltinSyntaxHighlighter` is the one highlighting backend. Runs it returns
// are ascending, non-overlapping, and entirely inside the input; the
// decoration engine applies them in order and does not sort or clamp.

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
