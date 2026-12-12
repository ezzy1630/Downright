#!/usr/bin/env swift
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Converts one image to an 8-bit sRGB PNG, keeping its transparency.

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("make-icon: \(message)\n".utf8))
    exit(66)
}

guard CommandLine.arguments.count == 3 else { fail("usage: make-icon.swift <input> <output.png>") }
let input = URL(fileURLWithPath: CommandLine.arguments[1])
let output = URL(fileURLWithPath: CommandLine.arguments[2])

guard let source = CGImageSourceCreateWithURL(input as CFURL, nil),
      let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
    fail("cannot read \(input.path)")
}
guard let space = CGColorSpace(name: CGColorSpace.sRGB),
      let context = CGContext(
        data: nil, width: image.width, height: image.height,
        bitsPerComponent: 8, bytesPerRow: 0, space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
      ) else {
    fail("cannot allocate a canvas")
}
context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))

guard let converted = context.makeImage(),
      let destination = CGImageDestinationCreateWithURL(
        output as CFURL, UTType.png.identifier as CFString, 1, nil
      ) else {
    fail("cannot write \(output.path)")
}
CGImageDestinationAddImage(destination, converted, nil)
guard CGImageDestinationFinalize(destination) else { fail("cannot write \(output.path)") }
