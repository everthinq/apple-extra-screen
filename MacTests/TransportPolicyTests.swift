import XCTest

final class TransportPolicyTests: XCTestCase {
    private func w(fps: Double = 60, e2e95: Double = 25, stalls: Int = 0,
                   udpLost: Int = 0, netDrops: Int = 0) -> TransportPolicy.Window {
        .init(fps: fps, e2e95: e2e95, stalls: stalls, udpLost: udpLost, netDrops: netDrops)
    }

    /// A policy past its startup windows.
    private func warm() -> TransportPolicy {
        var p = TransportPolicy()
        for _ in 0..<TransportPolicy.warmupWindows { _ = p.observe(w(), now: -100) }
        return p
    }

    func testSessionStartupIsIgnored() {
        var p = TransportPolicy()
        XCTAssertEqual(p.observe(w(fps: 21, e2e95: 68, stalls: 9), now: 0), .stay)
        XCTAssertEqual(p.observe(w(e2e95: 89, stalls: 9), now: 5), .stay)
        XCTAssertEqual(p.observe(w(), now: 10), .stay)
        XCTAssertEqual(p.mode, .tcp)
    }

    func testStartsOnTCPAndStaysWhileClean() {
        var p = warm()
        for i in 0..<20 { XCTAssertEqual(p.observe(w(), now: Double(i * 5)), .stay) }
        XCTAssertEqual(p.mode, .tcp)
    }

    func testOneBadWindowIsNotEnough() {
        var p = warm()
        XCTAssertEqual(p.observe(w(e2e95: 120), now: 0), .stay)
        XCTAssertEqual(p.observe(w(), now: 5), .stay)
        XCTAssertEqual(p.observe(w(e2e95: 120), now: 10), .stay)
        XCTAssertEqual(p.mode, .tcp)
    }

    func testTwoBadWindowsSwitchToUDP() {
        var p = warm()
        XCTAssertEqual(p.observe(w(e2e95: 45, stalls: 9), now: 0), .stay)
        XCTAssertEqual(p.observe(w(netDrops: 9), now: 5), .switchToUDP)
        XCTAssertEqual(p.mode, .udp)
    }

    func testReturnsToTCPAfterAMinuteOfCleanUDP() {
        var p = warm()
        _ = p.observe(w(e2e95: 90), now: 0)
        XCTAssertEqual(p.observe(w(e2e95: 90), now: 5), .switchToUDP)
        var t = 10.0
        while t < 70 { XCTAssertEqual(p.observe(w(), now: t), .stay); t += 5 }
        XCTAssertEqual(p.observe(w(), now: 70), .switchToTCP)
    }

    func testDirtyUDPWindowRestartsTheCleanClock() {
        var p = warm()
        _ = p.observe(w(e2e95: 90), now: 0)
        _ = p.observe(w(e2e95: 90), now: 5)
        _ = p.observe(w(), now: 10)
        _ = p.observe(w(udpLost: 2), now: 50)       // loss: UDP is earning its keep
        XCTAssertEqual(p.observe(w(), now: 70), .stay)
        XCTAssertEqual(p.observe(w(), now: 115), .stay)
        XCTAssertEqual(p.observe(w(), now: 130), .switchToTCP)
    }

    func testMinimumDwellPreventsFlipFlop() {
        var p = warm()
        _ = p.observe(w(e2e95: 90), now: 0)
        _ = p.observe(w(e2e95: 90), now: 5)          // → UDP at 5
        p.fellBackToTCP(now: 6)                       // flow failed at 6
        _ = p.observe(w(e2e95: 90), now: 10)
        XCTAssertEqual(p.observe(w(e2e95: 90), now: 15), .stay, "within 30 s of the last switch")
        XCTAssertEqual(p.observe(w(e2e95: 90), now: 40), .switchToUDP)
    }

    func testStaticScreenWindowsAreIgnored() {
        var p = warm()
        _ = p.observe(w(e2e95: 90), now: 0)
        XCTAssertEqual(p.observe(w(fps: 2, e2e95: 300, stalls: 9), now: 5), .stay)
        XCTAssertEqual(p.observe(w(e2e95: 90), now: 10), .switchToUDP, "the static window neither counts nor resets")
    }

    func testFailedUDPBacksOffExponentially() {
        var p = warm()
        _ = p.observe(w(e2e95: 90), now: 0)
        XCTAssertEqual(p.observe(w(e2e95: 90), now: 5), .switchToUDP)
        p.fellBackToTCP(now: 8)                       // 1st failure: 30 s
        _ = p.observe(w(e2e95: 90), now: 35)
        XCTAssertEqual(p.observe(w(e2e95: 90), now: 40), .switchToUDP)
        p.fellBackToTCP(now: 43)                      // 2nd failure: 60 s → 103
        _ = p.observe(w(e2e95: 90), now: 80)
        XCTAssertEqual(p.observe(w(e2e95: 90), now: 100), .stay)
        XCTAssertEqual(p.observe(w(e2e95: 90), now: 105), .switchToUDP)
    }

    func testBackoffIsCappedAndClearedByWorkingUDP() {
        var p = warm()
        var t = 0.0
        for _ in 0..<8 {                              // many failures
            _ = p.observe(w(e2e95: 90), now: t); t += 5
            while p.observe(w(e2e95: 90), now: t) != .switchToUDP { t += 5 }
            p.fellBackToTCP(now: t)
        }
        let failedAt = t
        _ = p.observe(w(e2e95: 90), now: t + 595)
        XCTAssertEqual(p.observe(w(e2e95: 90), now: failedAt + 605), .switchToUDP, "capped at 10 min")
        t = failedAt + 605
        while p.observe(w(), now: t + 5) != .switchToTCP { t += 5 }   // UDP worked
        t += 40
        _ = p.observe(w(e2e95: 90), now: t)
        XCTAssertEqual(p.observe(w(e2e95: 90), now: t + 5), .switchToUDP, "failures forgotten")
    }

    func testNormalVideoGapsAreNotTrouble() {
        var p = warm()
        for i in 0..<10 { XCTAssertEqual(p.observe(w(e2e95: 30, stalls: 9), now: Double(i * 5)), .stay) }
        _ = p.observe(w(e2e95: 90), now: 50)
        XCTAssertEqual(p.observe(w(e2e95: 90), now: 55), .switchToUDP)
        var t = 60.0
        while t < 115 { XCTAssertEqual(p.observe(w(stalls: 7), now: t), .stay); t += 5 }
        XCTAssertEqual(p.observe(w(stalls: 9), now: 120), .switchToTCP, "content gaps with fast frames are clean")
    }
}
