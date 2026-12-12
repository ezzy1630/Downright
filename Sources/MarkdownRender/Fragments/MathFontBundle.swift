import Foundation

/// Every route into SwiftMath (`MTMathImage` → `MTFontManager` → `MTFont`)
/// loads `latinmodern-math.otf` from a resource bundle, and a miss is not a
/// failed formula: `BundleManager.onDemandRegistration` calls `fatalError`.
/// Inside the sandboxed Quick Look extension that trap is not a degraded
/// formula, it is the whole preview — any document containing math took the
/// extension down.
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

    /// Both layouts a resource bundle comes in have to be listed, because
    /// `MathResourceBundle` reaches the fonts through `Bundle`, which resolves
    /// either one.  SwiftPM has emitted a flat bundle and — from Swift 6.4's
    /// build layout — a deep one; the release pipeline flattens deep bundles
    /// before signing, so a flat-only probe agreed with SwiftMath in a shipped
    /// app while silently declining every formula under `swift test`.  A probe
    /// that is stricter than the resolver it predicts is a false negative, and
    /// a false negative here means math quietly stops rendering.
    private static let probePaths = [
        "mathFonts.bundle/latinmodern-math.otf",
        "Contents/Resources/mathFonts.bundle/latinmodern-math.otf",
    ]

    /// The one candidate deliberately left out is the vendored resolver's last
    /// resort, `Bundle.module` — its absolute build-directory path resolves
    /// only on the machine that compiled the code, so predicting it would buy
    /// nothing anywhere else and reintroduce a build-machine-only answer here.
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
