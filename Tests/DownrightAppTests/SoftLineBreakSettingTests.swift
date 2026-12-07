import Foundation
import Testing

@testable import DownrightApp

/// The "keep single newlines as line breaks" preference is off by default and
/// round-trips through the settings file.
@Suite("Soft line break setting")
struct SoftLineBreakSettingTests {
    @Test func defaultsOffAndRoundTrips() throws {
        let defaults = try JSONDecoder().decode(
            Preferences.Values.self,
            from: Data("{}".utf8)
        )
        #expect(defaults.preserveSoftLineBreaks == false)

        var values = Preferences.Values()
        values.preserveSoftLineBreaks = true
        let decoded = try JSONDecoder().decode(
            Preferences.Values.self,
            from: JSONEncoder().encode(values)
        )
        #expect(decoded.preserveSoftLineBreaks)
    }
}
