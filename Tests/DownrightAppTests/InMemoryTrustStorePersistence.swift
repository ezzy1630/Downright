import Foundation
@testable import DownrightApp

final class InMemoryTrustStorePersistence: TrustStorePersistence {
    private(set) var values: [TrustGrant]

    init(_ values: [TrustGrant] = []) { self.values = values }
    func load() throws -> [TrustGrant] { values }
    func save(_ grants: [TrustGrant]) throws { values = grants }
}
