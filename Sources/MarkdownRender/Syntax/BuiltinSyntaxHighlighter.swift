import Foundation

public final class BuiltinSyntaxHighlighter: SyntaxHighlighter {
    public static let shared = BuiltinSyntaxHighlighter()

    public init() {}

    public func highlight(_ code: String, language: String?) -> [SyntaxRun] {
        guard
            let raw = language,
            let canonical = BuiltinSyntaxHighlighter.canonicalLanguage(raw),
            let scanner = LanguageCatalog.scanner(for: canonical),
            !code.isEmpty
        else { return [] }
        return scanner.highlight(Array(code.utf16))
    }

    public func supports(language: String) -> Bool {
        BuiltinSyntaxHighlighter.canonicalLanguage(language) != nil
    }

    public static func canonicalLanguage(_ raw: String) -> String? {
        LanguageCatalog.canonical(raw)
    }

    public static var supportedLanguages: [String] { LanguageCatalog.canonicalNames }
}
