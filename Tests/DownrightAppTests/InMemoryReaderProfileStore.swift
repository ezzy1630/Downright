import Foundation
@testable import DownrightApp

final class InMemoryReaderProfileStore: ReaderProfileStore {
    var profiles: [ReaderProfile]

    init(_ profiles: [ReaderProfile] = []) { self.profiles = profiles }

    func loadCustomProfiles() -> [ReaderProfile] { profiles }
    func saveCustomProfiles(_ profiles: [ReaderProfile]) { self.profiles = profiles }
}
