import AppKit
import Foundation
import MarkdownRender

enum DroppedAsset {


    enum Payload: Equatable {
        case files([URL])
        case imageData(CapturedImage.Payload)
    }

    static func payload(from pasteboard: NSPasteboard) -> Payload? {
        let urls = pasteboard.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] ?? []
        let existing = urls.filter { FileManager.default.fileExists(atPath: $0.path) }
        if !existing.isEmpty { return .files(existing) }
        if let image = CapturedImage.payload(from: pasteboard) { return .imageData(image) }
        return nil
    }


    enum Destination: Equatable {
        case relative(String)
        case angled(String)
        case absolute(URL)

        var markdownText: String {
            switch self {
            case .relative(let path): return path
            case .angled(let path): return "<\(path)>"
            case .absolute(let url): return url.absoluteString
            }
        }

        var isRelative: Bool {
            switch self {
            case .relative, .angled: return true
            case .absolute: return false
            }
        }
    }

    private static let bareHazards: Set<Character> = [" ", "\t", "#", "?", "%", "(", ")"]
    private static let angledHazards: Set<Character> = ["<", ">", "\n", "\r"]

    static func destination(for file: URL, relativeTo directory: URL?) -> Destination {
        guard let directory, let relative = relativePath(of: file, in: directory) else {
            return .absolute(file.standardizedFileURL)
        }
        if !relative.contains(where: bareHazards.contains) { return .relative(relative) }
        if !relative.contains(where: angledHazards.contains) { return .angled(relative) }
        return .absolute(file.standardizedFileURL)
    }

    static func relativePath(of file: URL, in directory: URL) -> String? {
        guard let child = LocalAssetPolicy.canonicalFileURL(file),
              let root = LocalAssetPolicy.canonicalFileURL(directory),
              LocalAssetPolicy.isWithin(child, root) else { return nil }
        let components = child.pathComponents.dropFirst(root.pathComponents.count)
        guard !components.isEmpty else { return nil }
        return components.joined(separator: "/")
    }

    private static let imageExtensions = AssetResolutionContext().supportedExtensions

    static func isImage(_ url: URL) -> Bool {
        imageExtensions.contains(url.pathExtension.lowercased())
    }


    struct Write: Equatable {
        var fileName: String
        var contents: Contents

        enum Contents: Equatable {
            case copyOf(URL)
            case data(Data)
        }
    }

    struct Insertion: Equatable {
        var write: Write?
        var markdown: String
        var isBlock: Bool
    }

    static func plan(
        for payload: Payload,
        documentDirectory: URL?,
        documentBaseName: String,
        isTaken: (String) -> Bool
    ) -> [Insertion] {
        var taken: Set<String> = []
        func claim(stem: String, fileExtension: String) -> String {
            let name = CapturedImage.uniqueFileName(stem: stem, fileExtension: fileExtension) {
                taken.contains($0) || isTaken($0)
            }
            taken.insert(name)
            return name
        }

        switch payload {
        case .imageData(let image):
            guard documentDirectory != nil else { return [] }
            let base = CapturedImage.slug(documentBaseName)
            let name = claim(
                stem: base.isEmpty ? "image" : base + "-image",
                fileExtension: image.fileExtension
            )
            return [Insertion(
                write: Write(fileName: name, contents: .data(image.data)),
                markdown: imageMarkdown(alt: altText(for: name), destination: .relative(name)),
                isBlock: true
            )]

        case .files(let urls):
            return urls.map { url in
                let placement = destination(for: url, relativeTo: documentDirectory)
                guard isImage(url) else {
                    return Insertion(
                        write: nil,
                        markdown: linkMarkdown(label: altText(for: url.lastPathComponent),
                                               destination: placement),
                        isBlock: false
                    )
                }
                if placement.isRelative || documentDirectory == nil {
                    return Insertion(
                        write: nil,
                        markdown: imageMarkdown(alt: altText(for: url.lastPathComponent),
                                                destination: placement),
                        isBlock: true
                    )
                }
                let stem = CapturedImage.slug(url.deletingPathExtension().lastPathComponent)
                let name = claim(
                    stem: stem.isEmpty ? "image" : stem,
                    fileExtension: url.pathExtension.lowercased()
                )
                return Insertion(
                    write: Write(fileName: name, contents: .copyOf(url)),
                    markdown: imageMarkdown(
                        alt: altText(for: url.lastPathComponent),
                        destination: .relative(name)
                    ),
                    isBlock: true
                )
            }
        }
    }

    static func edit(
        insertions: [Insertion],
        in source: String,
        at offset: Int
    ) -> (replacement: String, origin: Int, caret: Int)? {
        guard !insertions.isEmpty else { return nil }
        let isBlock = insertions.count > 1 || insertions.contains(where: \.isBlock)
        let body = insertions.map(\.markdown).joined(separator: isBlock ? "\n\n" : " ")
        guard isBlock else {
            let text = source as NSString
            let position = min(max(0, offset), text.length)
            return (body, position, position + body.utf16.count)
        }
        return CapturedImage.insertion(block: body, in: source, at: offset)
    }


    static func imageMarkdown(alt: String, destination: Destination) -> String {
        "![\(alt)](\(destination.markdownText))"
    }

    static func linkMarkdown(label: String, destination: Destination) -> String {
        "[\(label)](\(destination.markdownText))"
    }

    static func altText(for fileName: String) -> String {
        let stem = (fileName as NSString).deletingPathExtension
        let base = stem.isEmpty ? fileName : stem
        var out = ""
        for character in base {
            if character == "\\" || character == "[" || character == "]" { out.append("\\") }
            if character.isNewline { out.append(" "); continue }
            out.append(character)
        }
        let trimmed = out.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? "Image" : trimmed
    }
}
