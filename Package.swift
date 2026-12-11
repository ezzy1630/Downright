// swift-tools-version: 6.0
import Foundation
import PackageDescription

// XCTest ships with Xcode, not with the Command Line Tools.  swift-testing
// *does* ship with the CLT, but it sits outside SwiftPM's default framework
// search path, so `swift test` finds neither out of the box on a CLT-only
// machine.  Detect that and add the paths; on a machine with Xcode this is a
// no-op and the standard toolchain is used unmodified.
let cltFrameworks = "/Library/Developer/CommandLineTools/Library/Developer/Frameworks"
let cltLibraries = "/Library/Developer/CommandLineTools/Library/Developer/usr/lib"
let selectedDeveloperPath: String = {
    let process = Process()
    let output = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
    process.arguments = ["-p"]
    process.standardOutput = output
    guard (try? process.run()) != nil else { return "" }
    process.waitUntilExit()
    return String(data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
}()
let needsCLTTestPaths = FileManager.default.fileExists(
    atPath: cltFrameworks + "/Testing.framework"
) && selectedDeveloperPath.hasPrefix("/Library/Developer/CommandLineTools")

let testSwiftSettings: [SwiftSetting] = needsCLTTestPaths
    ? [.swiftLanguageMode(.v5), .unsafeFlags(["-F", cltFrameworks])]
    : [.swiftLanguageMode(.v5)]

// `-rpath` is a linker flag, not a driver flag, so it has to be handed through
// with `-Xlinker`; passing it bare makes swiftc reject the whole invocation.
let testLinkerSettings: [LinkerSetting] = needsCLTTestPaths
    ? [.unsafeFlags([
        "-F", cltFrameworks,
        "-Xlinker", "-rpath", "-Xlinker", cltFrameworks,
        "-Xlinker", "-rpath", "-Xlinker", cltLibraries,
      ])]
    : []

// Downright — a native macOS markdown reader/editor for a world where most
// markdown is written by machines.  See markdown-app-spec.md.
//
// Layout mirrors §12 of the spec:
//   MarkdownCore    parse + extension passes + AST diff   (no UI, no AppKit)
//   MarkdownRender  decoration engine, layout fragments   (AppKit)
//   DownrightApp    windows, modes, sidebar, AI layer
//   DownrightQL     Quick Look preview extension          (needs Xcode to bundle)
//   DownrightThumb  Quick Look thumbnail extension        (needs Xcode to bundle)
//   down            terminal launcher
//
// MarkdownCore and MarkdownRender are the standalone artifacts worth releasing
// on their own, so they carry no dependency on the app target.

let package = Package(
    name: "Downright",
    defaultLocalization: "en",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "MarkdownCore", targets: ["MarkdownCore"]),
        .library(name: "MarkdownRender", targets: ["MarkdownRender"]),
        .library(name: "drdownright", targets: ["drdownright"]),
        // The shipped app and its Quick Look preview load this one framework
        // instead of each carrying its own copy of the parser and renderer.
        .library(
            name: "DownrightEngine",
            type: .dynamic,
            targets: ["MarkdownCore", "MarkdownRender", "DownrightSpotlightMetadata", "drdownright"]
        ),
        .library(name: "DownrightSpotlightMetadata", targets: ["DownrightSpotlightMetadata"]),
        .library(
            name: "DownrightSpotlightImporter",
            type: .dynamic,
            targets: ["DownrightSpotlightImporter"]
        ),
        .executable(name: "Downright", targets: ["DownrightApp"]),
        .executable(name: "down", targets: ["down"]),
        .executable(name: "drbench", targets: ["drbench"]),
    ],
    dependencies: [
        // Pinned upstream sources with a measured cmark conversion patch.
        // Vendor/swift-markdown/PATCHES.md records provenance and verification.
        .package(path: "Vendor/swift-markdown"),
        // SwiftMath is vendored, not fetched: its generated `Bundle.module`
        // accessor resolves only on the machine that compiled it and calls
        // `fatalError` everywhere else, so a shipped bundle needs a three-line
        // patch inside the package.  Vendor/SwiftMath/PATCHES.md records the
        // version, the diff, and how to re-apply it after an update.
        .package(path: "Vendor/SwiftMath"),
        .package(url: "https://github.com/lukilabs/beautiful-mermaid-swift.git", from: "1.0.0"),
        // Sparkle is a binary framework pinned exactly: update ordering, secure
        // download, validation, extraction, authorization, atomic replacement,
        // and relaunch are all owned by Sparkle 2.10.1.  Only the host app links
        // it — never MarkdownCore, MarkdownRender, the CLI, or Quick Look.
        .package(url: "https://github.com/sparkle-project/Sparkle.git", exact: "2.10.1"),
    ],
    targets: [
        .target(
            name: "MarkdownCore",
            dependencies: [.product(name: "Markdown", package: "swift-markdown")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // AppKit's native enumeration callback must not cross a Swift override
        // on macOS 26. MarkdownRender supplies its lazy elements to this adapter.
        .target(name: "MarkdownTextKitBridge"),
        .target(
            name: "PlantUMLRuntime",
            resources: [.copy("Resources/PlantUML")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "MarkdownRender",
            dependencies: [
                "MarkdownCore", "MarkdownTextKitBridge",
                .product(name: "SwiftMath", package: "SwiftMath"),
                .product(name: "BeautifulMermaid", package: "beautiful-mermaid-swift"),
            ],
            resources: [.copy("Themes")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // The app and the filesystem importer must derive Spotlight metadata
        // from one parser-backed implementation. Keeping this target free of
        // AppKit also lets mdworker load it without starting the application.
        .target(
            name: "DownrightSpotlightMetadata",
            dependencies: ["MarkdownCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // The CFPlugIn bridge is intentionally a tiny C target. It owns the
        // ABI Spotlight loads; DownrightSpotlightMetadata owns all Markdown
        // interpretation and is linked into this dynamic bundle.
        .target(
            name: "DownrightSpotlightImporter",
            dependencies: ["DownrightSpotlightMetadata"],
            path: "Sources/DownrightSpotlightImporter",
            linkerSettings: [
                .linkedFramework("CoreServices"),
                // Spotlight's CFPlugIn loader expects an MH_BUNDLE image,
                // which is distinct from the MH_DYLIB produced by a normal
                // dynamic library product.
                .unsafeFlags(["-Xlinker", "-bundle"]),
            ]
        ),
        .executableTarget(
            name: "DownrightApp",
            dependencies: [
                "MarkdownCore",
                "MarkdownRender",
                "DownrightSpotlightMetadata",
                // The app and `down` share one definition of the agent hook, so
                // the Settings toggle and the CLI can never disagree about what
                // is installed.
                "drdownright",
                .product(name: "Sparkle", package: "Sparkle"),
            ],
            resources: [.process("Resources")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // The §12 budget, made runnable: `swift run -c release drbench`.
        .executableTarget(
            name: "drbench",
            dependencies: [
                "MarkdownCore", "MarkdownRender",
                .product(name: "Markdown", package: "swift-markdown"),
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "down",
            dependencies: ["drdownright", "PlantUMLRuntime"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "drdownright",
            dependencies: ["MarkdownCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // The Quick Look extensions build as libraries here so they are
        // type-checked in CI.  Producing the actual `.appex` bundles needs an
        // Xcode app-extension target — see Docs/QUICKLOOK.md.
        .target(
            name: "DownrightQL",
            dependencies: ["MarkdownCore", "MarkdownRender"],
            resources: [.process("Resources")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "DownrightThumb",
            dependencies: ["MarkdownCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "NativeUITestSupport",
            dependencies: ["NativeUITestBridge"],
            path: "Tests/NativeUITestSupport",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(name: "NativeUITestBridge", path: "Tests/NativeUITestBridge"),
        .testTarget(
            name: "MarkdownCoreTests",
            dependencies: ["MarkdownCore"],
            swiftSettings: testSwiftSettings,
            linkerSettings: testLinkerSettings
        ),
        .testTarget(
            name: "MarkdownRenderTests",
            dependencies: ["MarkdownRender", "NativeUITestSupport"],
            swiftSettings: testSwiftSettings,
            linkerSettings: testLinkerSettings
        ),
        .testTarget(
            name: "DownrightAppTests",
            dependencies: ["DownrightApp", "NativeUITestSupport"],
            swiftSettings: testSwiftSettings,
            linkerSettings: testLinkerSettings
        ),
        .testTarget(
            name: "DownrightQLTests",
            dependencies: ["DownrightQL", "DownrightThumb", "NativeUITestSupport"],
            swiftSettings: testSwiftSettings,
            linkerSettings: testLinkerSettings
        ),
        .testTarget(
            name: "MarkdownCLITests",
            dependencies: ["drdownright"],
            swiftSettings: testSwiftSettings,
            linkerSettings: testLinkerSettings
        ),
    ]
)
