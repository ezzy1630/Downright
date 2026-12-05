import Foundation

enum MathFontBundle {

    static let isAvailable: Bool = probe(roots: candidateRoots)

    static func probe(roots: [URL]) -> Bool {
        let fileManager = FileManager.default
        return roots.contains { root in
            let bundle = root.appendingPathComponent(bundleName)
            return probePaths.contains { probe in
                fileManager.fileExists(atPath: bundle.appendingPathComponent(probe).path)
            }
        }
    }

    static func resolverWouldFind(roots: [URL]) -> Bool {
        roots.contains { root in
            guard let bundle = Bundle(url: root.appendingPathComponent(bundleName)),
                  let fonts = bundle.url(forResource: "mathFonts", withExtension: "bundle")
            else { return false }
            return FileManager.default.fileExists(
                atPath: fonts.appendingPathComponent("latinmodern-math.otf").path)
        }
    }

    private static let bundleName = "SwiftMath_SwiftMath.bundle"

    private static let probePaths = [
        "mathFonts.bundle/latinmodern-math.otf",
        "Contents/Resources/mathFonts.bundle/latinmodern-math.otf",
    ]

    private static var candidateRoots: [URL] {
        let token = Bundle(for: BundleToken.self)
        return [
            Bundle.main.resourceURL,
            token.resourceURL,
            token.bundleURL.deletingLastPathComponent(),
            Bundle.main.bundleURL,
        ].compactMap { $0 }
    }
}

private final class BundleToken {}
