import Foundation

struct BlockCommentSpec {
    var open: [UInt8]
    var close: [UInt8]
    var nests: Bool
    var mustStartLine: Bool

    init(_ open: String, _ close: String, nests: Bool = false, mustStartLine: Bool = false) {
        self.open = Array(open.utf8)
        self.close = Array(close.utf8)
        self.nests = nests
        self.mustStartLine = mustStartLine
    }
}

struct StringSpec {
    var open: [UInt8]
    var close: [UInt8]
    var escape: UInt8?
    var spansLines: Bool

    init(_ open: String, _ close: String? = nil, escape: Character? = "\\", spansLines: Bool = false) {
        self.open = Array(open.utf8)
        self.close = Array((close ?? open).utf8)
        self.escape = escape.flatMap { $0.asciiValue }
        self.spansLines = spansLines
    }

    func escaping(_ enabled: Bool) -> StringSpec {
        var copy = self
        if !enabled { copy.escape = nil }
        return copy
    }
}

struct StringPrefixSpec {
    var bytes: [UInt8]
    var escapes: Bool

    init(_ text: String, escapes: Bool = true) {
        bytes = Array(text.lowercased().utf8)
        self.escapes = escapes
    }
}

enum RawStringStyle {
    case swiftHash
    case rustHash
    case cppDelimited
}

struct LanguageSpec {
    var name: String

    var words: WordTable = .empty
    var allCapsAreConstants: Bool = false
    var capitalisedAreTypes: Bool = false
    var callsAreFunctions: Bool = false

    var lineComments: [[UInt8]] = []
    var lineCommentNeedsWordStart: Bool = false
    var blockComments: [BlockCommentSpec] = []

    var strings: [StringSpec] = []
    var stringPrefixes: [StringPrefixSpec] = []
    var rawStrings: [RawStringStyle] = []

    var identifierExtraStarts: [Unit] = []
    var identifierExtraContinues: [Unit] = []

    var attributeSigils: [Unit] = []
    var objcStringSigil: Bool = false
    var hashAttributes: Bool = false
    var hashDirectiveToken: SyntaxToken?
    var variableSigils: [Unit] = []
    var hasSymbols: Bool = false
    var hasLifetimes: Bool = false

    var keyTerminators: [Unit] = []
    var keysFromStrings: Bool = false
    var keysFromIdentifiers: Bool = false
    /// Requiring whitespace after the terminator is what separates a CSS
    /// declaration (`color: red`) from a pseudo-class (`a:hover`), and it is
    /// also YAML's own rule.
    var keyTerminatorNeedsSpace: Bool = false
    var bracketSectionHeaders: Bool = false
}
