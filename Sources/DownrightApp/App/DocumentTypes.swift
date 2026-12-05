import UniformTypeIdentifiers

enum DocumentTypes {
    static let fileExtensions = ["md", "markdown", "mdown", "mkd", "mdx", "mdc", "qmd", "rmd"]

    static var contentTypes: [UTType] {
        var types: [UTType] = []
        if let markdown = UTType("net.daringfireball.markdown") { types.append(markdown) }
        for ext in fileExtensions {
            if let type = UTType(filenameExtension: ext), !types.contains(type) {
                types.append(type)
            }
        }
        types.append(.plainText)
        return types
    }

    static func isMarkdown(_ pathExtension: String) -> Bool {
        fileExtensions.contains(pathExtension.lowercased())
    }

    private static let executableExtensions: Set<String> = [
        "app", "bundle", "appex", "xpc", "plugin", "kext",
        "prefpane", "qlgenerator", "workflow", "action",
        "command", "term", "terminal", "tool",
    ]

    static func executesWhenOpened(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return false
        }
        let pathExtension = url.pathExtension.lowercased()
        if isDirectory.boolValue {
            return executableExtensions.contains(pathExtension)
        }
        if executableExtensions.contains(pathExtension) {
            return true
        }
        return pathExtension.isEmpty && FileManager.default.isExecutableFile(atPath: url.path)
    }
}
