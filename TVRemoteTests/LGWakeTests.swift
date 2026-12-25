import XCTest
@testable import TVRemote

final class LGWakeTests: XCTestCase {
    func testLiveWindowOutlastsTheOldFourPollCutoff() {
        XCTAssertGreaterThan(LGWakeTiming.live.window, TimeInterval(LGWakeTiming.legacyPollLimit))
        XCTAssertGreaterThanOrEqual(LGWakeTiming.live.window, 20)
        XCTAssertEqual(LGWakeCopy.failed, "The LG didn't wake up. Turn on Mobile TV On / Turn on via Wi-Fi, then try again.")
    }

    func testWakeThatOpensAfterTheOldCutoffConnectsWithoutFailing() async {
        let clock = FakeWakeClock()
        let tv = FakeLGWakeTV(opensOnBurst: 6, clock: clock)
        let result = await makeRunner(clock: clock, tv: tv, window: 12).run(reconnect: true)

        XCTAssertEqual(result, .connected)
        XCTAssertFalse(LGWakeBanner.shouldShowWakeFailure(result))
        XCTAssertGreaterThan(tv.bursts, LGWakeTiming.legacyPollLimit)
        XCTAssertEqual(tv.connectAttempts, 1)
        XCTAssertTrue(tv.connected)
    }

    func testLegacyFourPollWindowWouldMissTheSameWake() async {
        let clock = FakeWakeClock()
        let tv = FakeLGWakeTV(opensOnBurst: 6, clock: clock)
        var timing = LGWakeTiming.live
        timing.window = 3
        timing.pauseNanoseconds = 1_000_000_000
        let result = await makeRunner(clock: clock, tv: tv, timing: timing).run(reconnect: true)

        XCTAssertEqual(result, .gaveUp)
        XCTAssertTrue(LGWakeBanner.shouldShowWakeFailure(result))
        XCTAssertEqual(tv.connectAttempts, 0)
        XCTAssertLessThanOrEqual(tv.bursts, LGWakeTiming.legacyPollLimit)
    }

    func testTransientHandshakeMissRetriesAndConnects() async {
        let clock = FakeWakeClock()
        let tv = FakeLGWakeTV(opensOnBurst: 2, clock: clock, connectFailuresBeforeSuccess: 1)
        let result = await makeRunner(clock: clock, tv: tv, window: 12).run(reconnect: true)

        XCTAssertEqual(result, .connected)
        XCTAssertFalse(LGWakeBanner.shouldShowWakeFailure(result))
        XCTAssertEqual(tv.connectAttempts, 2)
        XCTAssertTrue(LGWakeBanner.shouldSuppressConnectFailure(wakeInProgress: true))
        XCTAssertFalse(LGWakeBanner.showsError(linkState: .reconnecting))
        XCTAssertFalse(LGWakeBanner.showsError(linkState: .connecting))
    }

    func testWakeFailureBannerAppearsOnlyAfterTheWindow() async {
        let clock = FakeWakeClock()
        let tv = FakeLGWakeTV(opensOnBurst: nil, clock: clock)
        let result = await makeRunner(clock: clock, tv: tv, window: 5).run(reconnect: true)

        XCTAssertEqual(result, .gaveUp)
        XCTAssertTrue(LGWakeBanner.shouldShowWakeFailure(result))
        XCTAssertTrue(LGWakeBanner.showsError(linkState: .notFound))
        XCTAssertEqual(tv.connectAttempts, 0)
        XCTAssertGreaterThanOrEqual(clock.elapsed, 5)
        XCTAssertFalse(LGWakeBanner.shouldSuppressConnectFailure(wakeInProgress: false))
    }

    func testPortOpensThenHandshakeKeepsFailingShowsWakeError() async {
        let clock = FakeWakeClock()
        let tv = FakeLGWakeTV(opensOnBurst: 1, clock: clock, connectFailuresBeforeSuccess: 100)
        let result = await makeRunner(clock: clock, tv: tv, window: 4).run(reconnect: true)

        XCTAssertEqual(result, .gaveUp)
        XCTAssertTrue(LGWakeBanner.shouldShowWakeFailure(result))
        XCTAssertGreaterThan(tv.connectAttempts, 1)
        XCTAssertTrue(LGWakeBanner.showsError(linkState: .notFound))
    }

    func testScreenWakeSendsBurstsWithoutConnectingOrFailing() async {
        let clock = FakeWakeClock()
        let tv = FakeLGWakeTV(opensOnBurst: nil, clock: clock)
        let result = await makeRunner(clock: clock, tv: tv, window: 3).run(reconnect: false)

        XCTAssertEqual(result, .burstsOnly)
        XCTAssertFalse(LGWakeBanner.shouldShowWakeFailure(result))
        XCTAssertEqual(tv.connectAttempts, 0)
        XCTAssertGreaterThan(tv.bursts, 1)
    }

    func testCancelledWakeDoesNotReportFailure() async {
        let clock = FakeWakeClock()
        let tv = FakeLGWakeTV(opensOnBurst: nil, clock: clock)
        tv.cancelAfterBursts = 2
        let result = await makeRunner(clock: clock, tv: tv, window: 10).run(reconnect: true)

        XCTAssertEqual(result, .cancelled)
        XCTAssertFalse(LGWakeBanner.shouldShowWakeFailure(result))
        XCTAssertFalse(LGWakeBanner.showsError(linkState: .reconnecting))
    }

    func testErrorBannerStaysOffWhileWakeIsStillRunning() {
        XCTAssertFalse(LGWakeBanner.showsError(linkState: .idle))
        XCTAssertFalse(LGWakeBanner.showsError(linkState: .connecting))
        XCTAssertFalse(LGWakeBanner.showsError(linkState: .reconnecting))
        XCTAssertFalse(LGWakeBanner.showsError(linkState: .connected))
        XCTAssertFalse(LGWakeBanner.showsError(linkState: .pairing))
        XCTAssertTrue(LGWakeBanner.showsError(linkState: .notFound))
        XCTAssertTrue(LGWakeBanner.showsError(linkState: .lost))
    }

    private func makeRunner(
        clock: FakeWakeClock,
        tv: FakeLGWakeTV,
        window: TimeInterval
    ) -> LGWakeRunner {
        var timing = LGWakeTiming.live
        timing.window = window
        timing.pauseNanoseconds = 1_000_000_000
        return makeRunner(clock: clock, tv: tv, timing: timing)
    }

    private func makeRunner(
        clock: FakeWakeClock,
        tv: FakeLGWakeTV,
        timing: LGWakeTiming
    ) -> LGWakeRunner {
        LGWakeRunner(
            timing: timing,
            now: { clock.now },
            sleep: { nanoseconds in
                clock.sleep(nanoseconds)
            },
            isCancelled: { tv.cancelled },
            isConnected: { tv.connected },
            sendBurst: { _ in
                tv.bursts += 1
                if let cancelAfter = tv.cancelAfterBursts, tv.bursts >= cancelAfter {
                    tv.cancelled = true
                }
            },
            portOpen: { tv.portOpen },
            connectAndWait: { tv.connect() }
        )
    }
}

private final class FakeWakeClock {
    private(set) var now = Date(timeIntervalSince1970: 1_000)
    private let start = Date(timeIntervalSince1970: 1_000)

    var elapsed: TimeInterval {
        now.timeIntervalSince(start)
    }

    func sleep(_ nanoseconds: UInt64) {
        now = now.addingTimeInterval(TimeInterval(nanoseconds) / 1_000_000_000)
    }
}

private final class FakeLGWakeTV {
    let opensOnBurst: Int?
    let clock: FakeWakeClock
    var connectFailuresBeforeSuccess: Int
    var bursts = 0
    var connectAttempts = 0
    var connected = false
    var cancelled = false
    var cancelAfterBursts: Int?

    init(opensOnBurst: Int?, clock: FakeWakeClock, connectFailuresBeforeSuccess: Int = 0) {
        self.opensOnBurst = opensOnBurst
        self.clock = clock
        self.connectFailuresBeforeSuccess = connectFailuresBeforeSuccess
    }

    var portOpen: Bool {
        guard let opensOnBurst else { return false }
        return bursts >= opensOnBurst
    }

    func connect() -> Bool {
        connectAttempts += 1
        if connectFailuresBeforeSuccess > 0 {
            connectFailuresBeforeSuccess -= 1
            return false
        }
        connected = true
        return true
    }
}
