import XCTest

final class TransportPolicyTests: XCTestCase {
    private func w(fps: Double = 60, e2e95: Double = 25, stalls: Int = 0,
                   udpLost: Int = 0, netDrops: Int = 0) -> TransportPolicy.Window {
        .init(fps: fps, e2e95: e2e95, stalls: stalls, udpLost: udpLost, netDrops: netDrops)
    }

    func testStartsOnTCPAndStaysWhileClean() {
        var p = TransportPolicy()
        for i in 0..<20 { XCTAssertEqual(p.observe(w(), now: Double(i * 5)), .stay) }
        XCTAssertEqual(p.mode, .tcp)
    }

    func testOneBadWindowIsNotEnough() {
        var p = TransportPolicy()
        XCTAssertEqual(p.observe(w(e2e95: 120), now: 0), .stay)
        XCTAssertEqual(p.observe(w(), now: 5), .stay)
        XCTAssertEqual(p.observe(w(e2e95: 120), now: 10), .stay)
        XCTAssertEqual(p.mode, .tcp)
    }

    func testTwoBadWindowsSwitchToUDP() {
        var p = TransportPolicy()
        XCTAssertEqual(p.observe(w(stalls: 4), now: 0), .stay)
        XCTAssertEqual(p.observe(w(netDrops: 9), now: 5), .switchToUDP)
        XCTAssertEqual(p.mode, .udp)
    }

    func testReturnsToTCPAfterAMinuteOfCleanUDP() {
        var p = TransportPolicy()
        _ = p.observe(w(e2e95: 90), now: 0)
        XCTAssertEqual(p.observe(w(e2e95: 90), now: 5), .switchToUDP)
        var t = 10.0
        while t < 70 { XCTAssertEqual(p.observe(w(), now: t), .stay); t += 5 }
        XCTAssertEqual(p.observe(w(), now: 70), .switchToTCP)
    }

    func testDirtyUDPWindowRestartsTheCleanClock() {
        var p = TransportPolicy()
        _ = p.observe(w(e2e95: 90), now: 0)
        _ = p.observe(w(e2e95: 90), now: 5)
        _ = p.observe(w(), now: 10)
        _ = p.observe(w(udpLost: 2), now: 50)       // loss: UDP is earning its keep
        XCTAssertEqual(p.observe(w(), now: 70), .stay)
        XCTAssertEqual(p.observe(w(), now: 115), .stay)
        XCTAssertEqual(p.observe(w(), now: 130), .switchToTCP)
    }

    func testMinimumDwellPreventsFlipFlop() {
        var p = TransportPolicy()
        _ = p.observe(w(e2e95: 90), now: 0)
        _ = p.observe(w(e2e95: 90), now: 5)          // → UDP at 5
        p.fellBackToTCP(now: 6)                       // flow failed at 6
        _ = p.observe(w(e2e95: 90), now: 10)
        XCTAssertEqual(p.observe(w(e2e95: 90), now: 15), .stay, "within 30 s of the last switch")
        XCTAssertEqual(p.observe(w(e2e95: 90), now: 40), .switchToUDP)
    }

    func testStaticScreenWindowsAreIgnored() {
        var p = TransportPolicy()
        _ = p.observe(w(e2e95: 90), now: 0)
        XCTAssertEqual(p.observe(w(fps: 2, e2e95: 300, stalls: 9), now: 5), .stay)
        XCTAssertEqual(p.observe(w(e2e95: 90), now: 10), .switchToUDP, "the static window neither counts nor resets")
    }
}
