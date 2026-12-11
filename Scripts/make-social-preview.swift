#!/usr/bin/env swift
import AppKit

// Builds the GitHub social preview card from the same brand master the app
// bundle and README use.  Deriving the card from Resources/AppIcon.png keeps
// the repository link card, the app icon, and the README hero in sync.
//
// The card is 1280x640, which is what GitHub asks for; it renders the link
// card at 640x320 and as small as 320x160, so the lockup has to survive a 4x
// downscale.  Uploading it is a web-UI step: GitHub exposes no API for the
// social preview, so regenerating this file does not change the live card.

let arguments = CommandLine.arguments
let repositoryRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
let outputURL = arguments.count >= 2
    ? URL(fileURLWithPath: arguments[1])
    : repositoryRoot.appendingPathComponent("Docs/marketing/github-social-preview.png")
let masterURL = repositoryRoot.appendingPathComponent("Resources/AppIcon.png")

guard let icon = NSImage(contentsOf: masterURL) else {
    FileHandle.standardError.write(Data("missing icon master: \(masterURL.path)\n".utf8))
    exit(66)
}

// MARK: - Brand palette, sampled from the master

func srgb(_ hex: UInt32) -> NSColor {
    NSColor(
        srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
        green: CGFloat((hex >> 8) & 0xFF) / 255,
        blue: CGFloat(hex & 0xFF) / 255,
        alpha: 1
    )
}

let cream = srgb(0xEFE7DD)
let navyTop = srgb(0x101924)
let navyBottom = srgb(0x1F2E40)
let accent = srgb(0x4C8CD4)
let muted = srgb(0x93A6BC)

// MARK: - Compose the 1280x640 card

let cardSize = NSSize(width: 1280, height: 640)
guard let canvas = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: Int(cardSize.width),
    pixelsHigh: Int(cardSize.height),
    bitsPerSample: 8,
    samplesPerPixel: 4,
    hasAlpha: true,
    isPlanar: false,
    colorSpaceName: .deviceRGB,
    bytesPerRow: 0,
    bitsPerPixel: 0
) else { exit(70) }
canvas.size = cardSize

NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: canvas)
NSGraphicsContext.current?.imageInterpolation = .high
let context = NSGraphicsContext.current!.cgContext

let cardRect = NSRect(origin: .zero, size: cardSize)
NSGradient(colors: [navyBottom, navyTop])!.draw(in: cardRect, angle: 78)

// A cool wash behind the icon so its paper is never the only light source.
context.saveGState()
context.clip(to: cardRect)
let glow = NSGradient(colors: [
    accent.withAlphaComponent(0.20),
    accent.withAlphaComponent(0),
])!
glow.draw(
    fromCenter: NSPoint(x: 268, y: 330),
    radius: 0,
    toCenter: NSPoint(x: 268, y: 330),
    radius: 430,
    options: []
)
context.restoreGState()

// Hairline frame, so the card still reads as a card against dark link surfaces.
cream.withAlphaComponent(0.09).setStroke()
let frame = NSBezierPath(rect: cardRect.insetBy(dx: 0.5, dy: 0.5))
frame.lineWidth = 1
frame.stroke()

let iconSide: CGFloat = 288
let iconRect = NSRect(x: 104, y: (cardSize.height - iconSide) / 2, width: iconSide, height: iconSide)
context.saveGState()
context.setShadow(
    offset: CGSize(width: 0, height: -14),
    blur: 42,
    color: NSColor.black.withAlphaComponent(0.55).cgColor
)
icon.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1)
context.restoreGState()

// MARK: - Type

func serif(_ size: CGFloat, _ weight: NSFont.Weight) -> NSFont {
    let base = NSFont.systemFont(ofSize: size, weight: weight)
    let descriptor = base.fontDescriptor.withDesign(.serif) ?? base.fontDescriptor
    return NSFont(descriptor: descriptor, size: size) ?? base
}

func draw(
    _ text: String,
    at point: NSPoint,
    font: NSFont,
    color: NSColor,
    tracking: CGFloat = 0,
    lineHeight: CGFloat? = nil
) {
    let paragraph = NSMutableParagraphStyle()
    if let lineHeight {
        paragraph.minimumLineHeight = lineHeight
        paragraph.maximumLineHeight = lineHeight
    }
    var attributes: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: color,
        .paragraphStyle: paragraph,
    ]
    if tracking != 0 { attributes[.kern] = tracking }
    NSAttributedString(string: text, attributes: attributes).draw(at: point)
}

let textLeft: CGFloat = 452

draw("Downright", at: NSPoint(x: textLeft, y: 372), font: serif(92, .bold), color: cream, tracking: -1.5)

// Accent rule keyed to the blue line in the icon.
accent.setFill()
NSBezierPath(roundedRect: NSRect(x: textLeft + 2, y: 346, width: 72, height: 5), xRadius: 2.5, yRadius: 2.5).fill()

draw(
    "A beautiful native Markdown editor\nand reader for macOS.",
    at: NSPoint(x: textLeft, y: 236),
    font: NSFont.systemFont(ofSize: 33, weight: .medium),
    color: muted,
    lineHeight: 45
)

draw(
    "MACOS 14+   ·   OPEN SOURCE   ·   MIT",
    at: NSPoint(x: textLeft + 1, y: 186),
    font: NSFont.systemFont(ofSize: 18, weight: .semibold),
    color: muted.withAlphaComponent(0.72),
    tracking: 2.6
)

NSGraphicsContext.restoreGraphicsState()

guard let png = canvas.representation(using: .png, properties: [:]) else { exit(70) }

// GitHub rejects a social preview larger than 1 MB.
let uploadLimit = 1_048_576
guard png.count <= uploadLimit else {
    FileHandle.standardError.write(Data(
        "social preview is \(png.count) bytes, over GitHub's \(uploadLimit) byte limit\n".utf8
    ))
    exit(65)
}

try FileManager.default.createDirectory(
    at: outputURL.deletingLastPathComponent(),
    withIntermediateDirectories: true
)
try png.write(to: outputURL, options: .atomic)
let headroom = uploadLimit - png.count
print("wrote \(outputURL.path) (\(png.count) bytes, \(headroom) under the GitHub limit)")
