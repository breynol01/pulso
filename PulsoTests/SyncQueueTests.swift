import XCTest
@testable import Pulso

/// Counts runs and lets a test hold the first one open.
private actor Probe {
    private(set) var runs = 0
    private var gate: CheckedContinuation<Void, Never>?
    private var holdFirst: Bool

    init(holdFirst: Bool) { self.holdFirst = holdFirst }

    func work() async {
        runs += 1
        if holdFirst {
            holdFirst = false
            await withCheckedContinuation { gate = $0 }
        }
    }

    func release() {
        gate?.resume()
        gate = nil
    }

    var isHolding: Bool { gate != nil }
}

final class SyncQueueTests: XCTestCase {
    /// A HealthKit wake fires one observer per enabled type (58 at once).
    /// While one pass runs, every further background request must join a
    /// single pending pass instead of queueing its own.
    func testBackgroundRequestsDuringARunningPassCoalesceIntoOne() async {
        let queue = SyncQueue()
        let probe = Probe(holdFirst: true)

        let first = Task { await queue.submit(coalesce: true) { await probe.work() } }
        while !(await probe.isHolding) { await Task.yield() }

        let followers = (0..<57).map { _ in
            Task { await queue.submit(coalesce: true) { await probe.work() } }
        }
        // Let every follower reach the queue before the running pass ends.
        for _ in 0..<200 { await Task.yield() }
        await probe.release()

        await first.value
        for f in followers { await f.value }
        let runs = await probe.runs
        XCTAssertEqual(runs, 2, "one running pass plus one coalesced pending pass")
    }

    /// User-visible requests (app opened, manual) never coalesce: each must
    /// get a pass that starts after it was requested.
    func testNonCoalescingRequestsEachRun() async {
        let queue = SyncQueue()
        let probe = Probe(holdFirst: false)
        for _ in 0..<3 {
            await queue.submit(coalesce: false) { await probe.work() }
        }
        let runs = await probe.runs
        XCTAssertEqual(runs, 3)
    }

    /// Once the pending pass has started, a new background request must get
    /// a fresh pass (data may have arrived after the pending one began reading).
    func testRequestAfterPendingPassStartsGetsItsOwnPass() async {
        let queue = SyncQueue()
        let probe = Probe(holdFirst: false)
        await queue.submit(coalesce: true) { await probe.work() }
        await queue.submit(coalesce: true) { await probe.work() }
        let runs = await probe.runs
        XCTAssertEqual(runs, 2)
    }
}
