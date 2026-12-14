import Testing
import Foundation
@testable import FileSearchCore

struct AdvancedQueryTests {
    @Test func explicitNetworkSelectionOnlyBypassesVolumesBoundary() {
        let config = IndexExclusions(patterns: ["/Volumes/", "/Volumes/team/private/", "node_modules/"])
        #expect(config.excludes("/Volumes/team"))
        #expect(config.exclusionRule(for: "/Volumes/team", isDirectory: true, mountedShare: true) == nil)
        #expect(config.exclusionRule(for: "/Volumes/team/private/a", isDirectory: false, mountedShare: true) != nil)
        #expect(config.exclusionRule(for: "/Volumes/team/node_modules/a", isDirectory: false, mountedShare: true) != nil)
    }

    @Test func sizesUseBinaryUnitsAndRejectOverflow() throws {
        #expect(try AdvancedQuery.bytes("1.5mb") == 1_572_864)
        #expect(throws: IndexFailure.self) { try AdvancedQuery.bytes("999999999999999tb") }
    }

    @Test func dateBoundsRespectRomeDaylightSavingChanges() throws {
        let march = try AdvancedQuery.period("2026-03-29")
        let october = try AdvancedQuery.period("2026-10-25")
        #expect(march.1 - march.0 == 23 * 3_600_000)
        #expect(october.1 - october.0 == 25 * 3_600_000)
        #expect(throws: IndexFailure.self) { try AdvancedQuery.period("2026-02-31") }
    }
}
