import XCTest
@testable import Pulso

final class HistoryResendTests: XCTestCase {
    private var defaults: UserDefaults!
    private let suite = "HistoryResendTests"

    override func setUp() {
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    func testWorkoutsResendUntilMarkedDone() {
        XCTAssertTrue(HistoryResend.isPending("workout", defaults: defaults))
        XCTAssertTrue(HistoryResend.isPending("workout", defaults: defaults))
        HistoryResend.markDone("workout", defaults: defaults)
        XCTAssertFalse(HistoryResend.isPending("workout", defaults: defaults))
    }

    func testOtherTypesNeverResend() {
        XCTAssertFalse(HistoryResend.isPending("heartRate", defaults: defaults))
        XCTAssertNotNil(TypeRegistry.all.first { HistoryResend.keys.contains($0.key) })
    }
}
