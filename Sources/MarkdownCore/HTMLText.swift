import Foundation

/// The HTML rules every exporter shares.
public enum HTMLText {
    /// Works on scalars, as a browser does. Swift treats a quote followed by a
    /// combining mark as one `Character` that is not a quote, and leaving it
    /// alone would let a document end the attribute it was written into.
    public static func escaped(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.utf8.count)
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    /// Whether a browser could read the text before the first colon as a scheme.
    public static func hasURLScheme(_ source: String) -> Bool {
        let prefix = source.unicodeScalars.prefix { $0 != ":" }
        guard !prefix.isEmpty, prefix.endIndex < source.unicodeScalars.endIndex else { return false }
        let scheme = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "+-."))
        return prefix.allSatisfy { scheme.contains($0) }
    }
}
