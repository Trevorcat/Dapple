import XCTest
@testable import dapple_engine

final class SonyWifiLeaseGuardTests: XCTestCase {
    func testCancelledApplyMustSettleBeforeAnotherJoin() {
        let guardState = DappleSonyWifiLeaseGuard()
        let old = guardState.begin()!
        XCTAssertEqual(guardState.release(old), old)
        XCTAssertNil(guardState.begin())
        XCTAssertFalse(guardState.settleApply(old))
        XCTAssertNotNil(guardState.begin())
    }

    func testOldReleaseAndCallbackCannotAffectNewLease() {
        let guardState = DappleSonyWifiLeaseGuard()
        let old = guardState.begin()!
        XCTAssertTrue(guardState.settleApply(old))
        guardState.release(old)
        let current = guardState.begin()!
        XCTAssertNil(guardState.release(old))
        XCTAssertFalse(guardState.settleApply(old))
        XCTAssertTrue(guardState.accepts(current))
        XCTAssertEqual(guardState.applying, current)
    }

    func testExplicitStopIsIdempotentAndRejectsLateCompletion() {
        let guardState = DappleSonyWifiLeaseGuard()
        let id = guardState.begin()!
        XCTAssertNotNil(guardState.release())
        XCTAssertNil(guardState.release())
        XCTAssertFalse(guardState.accepts(id))
        XCTAssertFalse(guardState.settleApply(id))
    }
}
