#!/usr/bin/env swift
import AppKit
import UniformTypeIdentifiers

// Builds AppIcon.icns from the approved brand master.  Keeping one source
// image prevents the app bundle, start screen, and README from drifting apart.
//
// The container is written here rather than by `iconutil`, which accepts only
// PNG.  The artwork is a photographic texture, so PNG spends 1.8 MB on the
// largest size alone; icns also takes JPEG 2000, at a sixth of that.  Each
// pixel size is stored once: `iconutil` writes 256 and 512 twice.

let arguments = CommandLine.arguments
guard arguments.count >= 2 else {
    FileHandle.standardError.write(Data("usage: make-icon.swift <output.icns>\n".utf8))
    exit(64)
}

let output = URL(fileURLWithPath: arguments[1])
let repositoryRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
let masterURL = repositoryRoot.appendingPathComponent("Resources/AppIcon.png")

guard let master = NSImage(contentsOf: masterURL) else {
    FileHandle.standardError.write(Data("missing icon master: \(masterURL.path)\n".utf8))
    exit(66)
}

func encoded(pixels: Int, quality: Double?) throws -> Data {
    guard let target = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixels,
        pixelsHigh: pixels,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else { throw CocoaError(.fileWriteUnknown) }

    target.size = NSSize(width: pixels, height: pixels)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: target)
    NSGraphicsContext.current?.imageInterpolation = .high
    master.draw(
        in: NSRect(x: 0, y: 0, width: pixels, height: pixels),
        from: .zero,
        operation: .copy,
        fraction: 1
    )
    NSGraphicsContext.restoreGraphicsState()

    let data = NSMutableData()
    let type = quality == nil ? UTType.png.identifier : "public.jpeg-2000"
    guard let image = target.cgImage,
          let destination = CGImageDestinationCreateWithData(data, type as CFString, 1, nil)
    else { throw CocoaError(.fileWriteUnknown) }
    let properties = quality.map { [kCGImageDestinationLossyCompressionQuality: $0] as CFDictionary }
    CGImageDestinationAddImage(destination, image, properties)
    guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
    return data as Data
}

func bigEndian(_ value: Int) -> Data {
    withUnsafeBytes(of: UInt32(value).bigEndian) { Data($0) }
}

// Small sizes stay lossless: they are tiny, and every pixel shows.
let entries: [(type: String, pixels: Int, quality: Double?)] = [
    ("icp4", 16, nil), ("icp5", 32, nil), ("ic11", 32, nil), ("ic12", 64, nil), ("ic07", 128, nil),
    ("ic13", 256, 0.8), ("ic14", 512, 0.75), ("ic10", 1024, 0.6),
]
var body = Data()
for entry in entries {
    let image = try encoded(pixels: entry.pixels, quality: entry.quality)
    body += Data(entry.type.utf8) + bigEndian(image.count + 8) + image
}
try (Data("icns".utf8) + bigEndian(body.count + 8) + body).write(to: output, options: .atomic)
print("wrote \(output.path)")
