import Foundation
import Testing
@testable import MarkdownRender

/// `MathFontBundle` exists to predict whether SwiftMath's own resolver will
/// find `latinmodern-math.otf`, because a miss inside SwiftMath is a
/// `fatalError` rather than a failed formula.  A probe that is *stricter* than
/// the resolver is therefore not safe-by-default: it declines formulas SwiftMath
/// could have typeset, and the only symptom is math quietly not rendering.
@Suite("Math font bundle probe")
struct MathFontBundleTests {
    private let bundleName = "SwiftMath_SwiftMath.bundle"

    private func fontsDirectory(deep: Bool, in root: URL) -> URL {
        root.appendingPathComponent(bundleName)
            .appendingPathComponent(deep ? "Contents/Resources" : "")
            .appendingPathComponent("mathFonts.bundle")
    }

    @discardableResult
    private func makeBundle(deep: Bool, in root: URL) throws -> URL {
        let fonts = fontsDirectory(deep: deep, in: root)
        try FileManager.default.createDirectory(at: fonts, withIntermediateDirectories: true)
        try Data().write(to: fonts.appendingPathComponent("latinmodern-math.otf"))
        return root
    }

    private func withTemporaryDirectory(_ body: (URL) throws -> Void) throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("downright-mathfonts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root)
    }

    @Test(arguments: [false, true])
    func theProbeAgreesWithTheResolverInBothBundleLayouts(deep: Bool) throws {
        try withTemporaryDirectory { root in
            _ = try makeBundle(deep: deep, in: root)
            #expect(MathFontBundle.probe(roots: [root]))
            #expect(MathFontBundle.resolverWouldFind(roots: [root]))
        }
    }

    @Test func aRootWithoutTheFontIsDeclinedByBoth() throws {
        try withTemporaryDirectory { root in
            #expect(!MathFontBundle.probe(roots: [root]))
            #expect(!MathFontBundle.resolverWouldFind(roots: [root]))
        }
    }

    @Test(arguments: [false, true])
    func aBundleMissingTheFontFileIsDeclinedByBoth(deep: Bool) throws {
        try withTemporaryDirectory { root in
            try makeBundle(deep: deep, in: root)
            try FileManager.default.removeItem(
                at: fontsDirectory(deep: deep, in: root)
                    .appendingPathComponent("latinmodern-math.otf"))
            #expect(!MathFontBundle.probe(roots: [root]))
            #expect(!MathFontBundle.resolverWouldFind(roots: [root]))
        }
    }

    @Test func theRunningProcessCanReachTheMathFonts() {
        #expect(MathFontBundle.isAvailable)
    }
}
