import Foundation
import MarkdownCore

/// Everything here is a *file*, deliberately.  AirDrop, Mail, Messages, and
/// Notes all attach what they are given: hand them an `NSString` and the
/// receiver gets pasted text with no name and no extension, and nothing they
/// can open in a Markdown reader.  Hand them a URL and AirDrop sends a real
/// `.md`.  So the only question Share has to answer is *which* file, and the
/// answer is not always the document's own.
enum DocumentShareSource: Equatable {
    case documentFile(URL)
    case bufferSnapshot(fileName: String)

    static func choose(url: URL?, hasUnsavedChanges: Bool, displayName: String) -> DocumentShareSource {
        if let url, !hasUnsavedChanges { return .documentFile(url) }
        return .bufferSnapshot(fileName: snapshotFileName(url: url, displayName: displayName))
    }

    static func snapshotFileName(url: URL?, displayName: String) -> String {
        if let url, !url.lastPathComponent.isEmpty { return url.lastPathComponent }
        let base = sanitizedFileBaseName(displayName)
        return base.isEmpty ? "Untitled.md" : base + ".md"
    }

    static func sanitizedFileBaseName(_ name: String) -> String {
        var cleaned = name.components(separatedBy: CharacterSet(charactersIn: "/:\0"))
            .joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while let first = cleaned.first, first == "." || first == "-" {
            cleaned.removeFirst()
        }
        return cleaned
    }
}

enum DocumentShareStaging {
    static func makeDirectory(root: URL = FileManager.default.temporaryDirectory) throws -> URL {
        let directory = root
            .appendingPathComponent("Downright-Share", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    static func fileURL(
        for source: DocumentShareSource,
        text: @autoclosure () -> String,
        fidelity: ByteFidelity,
        root: URL = FileManager.default.temporaryDirectory
    ) throws -> URL {
        switch source {
        case .documentFile(let url):
            return url
        case .bufferSnapshot(let fileName):
            let directory = try makeDirectory(root: root)
            let destination = directory.appendingPathComponent(fileName)
            try DocumentIO.write(text(), to: destination, fidelity: fidelity)
            return destination
        }
    }

    static func pdfURL(displayName: String, root: URL = FileManager.default.temporaryDirectory) throws -> URL {
        let base = DocumentShareSource.sanitizedFileBaseName(displayName)
        let directory = try makeDirectory(root: root)
        return directory.appendingPathComponent((base.isEmpty ? "Untitled" : base) + ".pdf")
    }
}
