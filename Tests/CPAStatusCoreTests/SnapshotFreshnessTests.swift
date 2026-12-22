import XCTest
@testable import CPAStatusCore

final class SnapshotFreshnessTests: XCTestCase {
    func testQuotasTurnStaleOnceTheRefreshIntervalHasPassed() {
        let fetchedAt = Date(timeIntervalSince1970: 1_000_000)
        let snapshot = PoolSnapshot(providers: [], fetchedAt: fetchedAt)
        XCTAssertFalse(snapshot.isStale(after: 300, at: fetchedAt))
        XCTAssertFalse(snapshot.isStale(after: 300, at: fetchedAt.addingTimeInterval(299)))
        XCTAssertTrue(snapshot.isStale(after: 300, at: fetchedAt.addingTimeInterval(300)))
        XCTAssertTrue(snapshot.isStale(after: 300, at: fetchedAt.addingTimeInterval(86_400)))
    }

    func testAFetchTimeAfterTheClockWasSetBackCountsAsStale() {
        let fetchedAt = Date(timeIntervalSince1970: 1_000_000)
        let snapshot = PoolSnapshot(providers: [], fetchedAt: fetchedAt)
        XCTAssertTrue(snapshot.isStale(after: 300, at: fetchedAt.addingTimeInterval(-60)))
    }
}
