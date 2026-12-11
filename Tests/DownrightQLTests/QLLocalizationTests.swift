import Foundation
import Testing
@testable import DownrightQL

@Suite(.serialized)
struct QLLocalizationTests {
    private func loadStrings(language: String) throws -> [String: String] {
        let root = QLL10n.resourceBundle
        let path = root.path(forResource: language, ofType: "lproj")
            ?? root.path(forResource: language.lowercased(), ofType: "lproj")
        let lprojPath = try #require(path, "Missing \(language).lproj in \(root.bundlePath)")
        let url = URL(fileURLWithPath: lprojPath).appendingPathComponent("Localizable.strings")
        return try #require(NSDictionary(contentsOf: url) as? [String: String])
    }

    @Test func quickLookLocalizationHasNoDuplicateEnglishTableAndTranslates() throws {
        let root = QLL10n.resourceBundle
        if let enLproj = root.path(forResource: "en", ofType: "lproj") {
            let enLocalizable = URL(fileURLWithPath: enLproj).appendingPathComponent("Localizable.strings")
            #expect(!FileManager.default.fileExists(atPath: enLocalizable.path))
        }

        let zh = try loadStrings(language: "zh-Hans")
        #expect(!zh.isEmpty)
        QLL10n.withLanguage("zh-Hans") {
            #expect(QLL10n.tr("Open in Downright") == "在 Downright 中打开")
            #expect(QLL10n.tr("Showing part of this large file") == "文件较大，当前仅预览开头部分")
            #expect(QLL10n.tr("Section %lld of %lld", 2, 5) == "第 2 / 5 节")
            #expect(QLL10n.formatNumber(12_345) == "12,345")
        }
        QLL10n.withLanguage("en") {
            #expect(QLL10n.tr("Open in Downright") == "Open in Downright")
        }
        QLL10n.withLanguage("pseudo") {
            let pseudo = QLL10n.tr("Section %lld of %lld", 2, 5)
            #expect(pseudo.hasPrefix("["))
            #expect(pseudo.hasSuffix("]"))
            #expect(pseudo.contains("2"))
            #expect(pseudo.contains("5"))
        }
    }

    @Test func quickLookFollowsSystemBeforeAppLaunchAndRespectsStoredLanguage() {
        // Cold start: host app has never launched, so PreviewAppearanceStore.language is nil.
        #expect(QLL10n.resolveLanguage(storedPreference: nil, preferredLanguages: ["zh-Hans-CN", "en-US"]) == "zh-Hans")
        #expect(QLL10n.resolveLanguage(storedPreference: nil, preferredLanguages: ["zh-Hant-TW", "en-US"]) == "en")
        #expect(QLL10n.resolveLanguage(storedPreference: nil, preferredLanguages: ["zh-Hant-HK"]) == "en")
        #expect(QLL10n.resolveLanguage(storedPreference: nil, preferredLanguages: ["en-US"]) == "en")

        // Explicit in-app selection overrides host system language.
        #expect(QLL10n.resolveLanguage(storedPreference: "zh-Hans", preferredLanguages: ["en-US"]) == "zh-Hans")
        #expect(QLL10n.resolveLanguage(storedPreference: "en", preferredLanguages: ["zh-Hans-CN"]) == "en")
        #expect(QLL10n.resolveLanguage(storedPreference: "system", preferredLanguages: ["zh-Hans-CN", "en-US"]) == "zh-Hans")
    }
}
