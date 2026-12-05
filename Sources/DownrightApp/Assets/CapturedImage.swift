import AppKit
import Foundation

enum CapturedImage {


    struct Payload: Equatable {
        var data: Data
        var fileExtension: String
    }

    static let passthroughTypes: [(type: NSPasteboard.PasteboardType, fileExtension: String)] = [
        (.png, "png"),
        (NSPasteboard.PasteboardType("public.jpeg"), "jpg"),
        (NSPasteboard.PasteboardType("public.heic"), "heic"),
    ]

    static func acceptsReturnType(_ type: NSPasteboard.PasteboardType) -> Bool {
        NSImage.imageTypes.contains(type.rawValue)
    }

    static func payload(from pasteboard: NSPasteboard) -> Payload? {
        for candidate in passthroughTypes {
            guard pasteboard.availableType(from: [candidate.type]) != nil,
                  let data = pasteboard.data(forType: candidate.type), !data.isEmpty
            else { continue }
            return Payload(data: data, fileExtension: candidate.fileExtension)
        }
        guard let image = NSImage(pasteboard: pasteboard),
              let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:])
        else { return nil }
        return Payload(data: png, fileExtension: "png")
    }


    static func slug(_ name: String) -> String {
        var out = ""
        var lastWasDash = false
        for scalar in name.unicodeScalars {
            let character = Character(scalar)
            if character.isWhitespace || scalar == "_" {
                if !lastWasDash, !out.isEmpty { out.append("-"); lastWasDash = true }
                continue
            }
            if "/\\:#?%()[]<>|\"'*\u{0}".unicodeScalars.contains(scalar) { continue }
            if scalar.properties.generalCategory == .control { continue }
            out.append(character)
            lastWasDash = false
        }
        while out.hasSuffix("-") || out.hasSuffix(".") { out.removeLast() }
        while out.hasPrefix("-") || out.hasPrefix(".") { out.removeFirst() }
        return out
    }

    static func uniqueFileName(
        stem: String,
        fileExtension: String,
        exists: (String) -> Bool
    ) -> String {
        for index in 1...999 {
            let candidate = index == 1
                ? "\(stem).\(fileExtension)"
                : "\(stem)-\(index).\(fileExtension)"
            if !exists(candidate) { return candidate }
        }
        return "\(stem)-\(UUID().uuidString).\(fileExtension)"
    }

    static func uniqueFileName(
        documentBaseName: String,
        fileExtension: String,
        exists: (String) -> Bool
    ) -> String {
        let base = slug(documentBaseName)
        return uniqueFileName(
            stem: base.isEmpty ? "photo" : base + "-photo",
            fileExtension: fileExtension,
            exists: exists
        )
    }

    static func uniqueFileName(
        in directory: URL,
        documentBaseName: String,
        fileExtension: String
    ) -> String {
        uniqueFileName(documentBaseName: documentBaseName, fileExtension: fileExtension) { name in
            FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path)
        }
    }


    static func insertion(
        destination: String,
        altText: String,
        in source: String,
        at caret: Int
    ) -> (replacement: String, origin: Int, caret: Int) {
        insertion(block: "![\(altText)](\(destination))", in: source, at: caret)
    }

    static func insertion(
        block: String,
        in source: String,
        at caret: Int
    ) -> (replacement: String, origin: Int, caret: Int) {
        let text = source as NSString
        let position = min(max(0, caret), text.length)

        var leadingNewlines = 0
        var index = position - 1
        while index >= 0, leadingNewlines < 2, text.character(at: index) == 0x0A {
            leadingNewlines += 1
            index -= 1
        }
        let prefix = position == 0 ? "" : String(repeating: "\n", count: 2 - leadingNewlines)

        var trailingNewlines = 0
        index = position
        while index < text.length, trailingNewlines < 2, text.character(at: index) == 0x0A {
            trailingNewlines += 1
            index += 1
        }
        let suffix = position == text.length ? "" : String(repeating: "\n", count: 2 - trailingNewlines)

        return (
            prefix + block + suffix,
            position,
            position + (prefix + block).utf16.count
        )
    }

    static func altText(forFileNamed fileName: String) -> String {
        let stem = (fileName as NSString).deletingPathExtension
        return stem.isEmpty ? "Photo" : stem
    }
}
