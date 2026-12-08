import XCTest

final class UDPVideoTests: XCTestCase {
    private func payload(_ size: Int, keyframe: Bool, seed: UInt8 = 1) -> Data {
        var d = Data("{\"cap\":1,\"snd\":2}".utf8)
        d.append(contentsOf: [0, 0, 0, 1, keyframe ? 0x67 : 0x41])
        d.append(contentsOf: (0..<max(0, size - d.count)).map { UInt8(truncatingIfNeeded: Int($0) &+ Int(seed)) })
        return d
    }

    func testKeyframeDetection() {
        XCTAssertTrue(UDPVideoWire.isKeyframe(payload(100, keyframe: true)))
        XCTAssertFalse(UDPVideoWire.isKeyframe(payload(100, keyframe: false)))
        // HEVC: VPS (0x40) = key; TRAIL_R (0x02) = not key.
        XCTAssertTrue(UDPVideoWire.isKeyframe(Data([0, 0, 0, 1, 0x40, 0x01])))
        XCTAssertFalse(UDPVideoWire.isKeyframe(Data([0, 0, 0, 1, 0x02, 0x01])))
        XCTAssertFalse(UDPVideoWire.isKeyframe(Data("{\"type\":\"pong\"}".utf8)))
    }

    func testRoundTripInOrder() {
        let tx = UDPVideoPacketizer(), rx = UDPVideoReassembler()
        let frames = [payload(5000, keyframe: true), payload(3000, keyframe: false, seed: 7), payload(10, keyframe: false, seed: 9)]
        var got: [Data] = []
        for f in frames {
            for d in tx.packetize(f, keyframe: UDPVideoWire.isKeyframe(f), now: 0) { got += rx.ingest(d, now: 0) }
        }
        XCTAssertEqual(got, frames)
    }

    func testReorderedDatagramsStillDeliverInOrder() {
        let tx = UDPVideoPacketizer(), rx = UDPVideoReassembler()
        let a = payload(4000, keyframe: true), b = payload(4000, keyframe: false, seed: 3)
        let da = tx.packetize(a, keyframe: true, now: 0), db = tx.packetize(b, keyframe: false, now: 0)
        var got: [Data] = []
        for d in (db + da.reversed()) { got += rx.ingest(d, now: 0) }
        XCTAssertEqual(got, [a, b])
    }

    func testLostFragmentIsNackedAndRecovered() {
        let tx = UDPVideoPacketizer(), rx = UDPVideoReassembler()
        let a = payload(6000, keyframe: true), b = payload(2000, keyframe: false, seed: 5)
        var da = tx.packetize(a, keyframe: true, now: 0)
        let lost = da.remove(at: 2)
        var got: [Data] = []
        for d in da { got += rx.ingest(d, now: 0) }
        for d in tx.packetize(b, keyframe: false, now: 0.001) { got += rx.ingest(d, now: 0.001) }
        XCTAssertTrue(got.isEmpty, "b must wait for a")
        let (nacks, needKF) = rx.tick(now: 0.002)
        XCTAssertFalse(needKF)
        XCTAssertEqual(nacks.count, 1)
        let resent = tx.resend(nack: nacks[0], now: 0.003)
        XCTAssertEqual(resent.count, 1)
        XCTAssertEqual(UDPVideoWire.parseVideo(resent[0])?.0.fragIndex, UDPVideoWire.parseVideo(lost)?.0.fragIndex)
        for d in resent { got += rx.ingest(d, now: 0.004) }
        XCTAssertEqual(got, [a, b])
    }

    func testWholeFrameMissingIsNackedAsAll() {
        let tx = UDPVideoPacketizer(), rx = UDPVideoReassembler()
        let a = payload(2000, keyframe: true), b = payload(2000, keyframe: false, seed: 2), c = payload(2000, keyframe: false, seed: 4)
        var got: [Data] = []
        for d in tx.packetize(a, keyframe: true, now: 0) { got += rx.ingest(d, now: 0) }
        _ = tx.packetize(b, keyframe: false, now: 0)           // all of b lost
        for d in tx.packetize(c, keyframe: false, now: 0) { got += rx.ingest(d, now: 0) }
        XCTAssertEqual(got, [a])
        let (nacks, _) = rx.tick(now: 0.001)
        XCTAssertEqual(nacks.count, 1)
        XCTAssertEqual(UDPVideoWire.parseNack(nacks[0])?.missing, [])
        for d in tx.resend(nack: nacks[0], now: 0.002) { got += rx.ingest(d, now: 0.002) }
        XCTAssertEqual(got, [a, b, c])
    }

    func testGiveUpSkipsToNextKeyframe() {
        let tx = UDPVideoPacketizer(), rx = UDPVideoReassembler()
        let k1 = payload(2000, keyframe: true), p1 = payload(2000, keyframe: false, seed: 2)
        let p2 = payload(2000, keyframe: false, seed: 3), k2 = payload(2000, keyframe: true, seed: 4)
        var got: [Data] = []
        for d in tx.packetize(k1, keyframe: true, now: 0) { got += rx.ingest(d, now: 0) }
        _ = tx.packetize(p1, keyframe: false, now: 0)           // lost for good
        for d in tx.packetize(p2, keyframe: false, now: 0) { got += rx.ingest(d, now: 0) }
        XCTAssertEqual(got, [k1])
        let (_, needKF) = rx.tick(now: 0.2)
        XCTAssertTrue(needKF)
        XCTAssertEqual(rx.stats.framesSkipped, 1, "p2 is complete but undecodable without p1")
        for d in tx.packetize(k2, keyframe: true, now: 0.21) { got += rx.ingest(d, now: 0.21) }
        XCTAssertEqual(got, [k1, k2])
    }

    func testNewerCompleteKeyframeJumpsOverIncompleteHead() {
        let tx = UDPVideoPacketizer(), rx = UDPVideoReassembler()
        let k1 = payload(2000, keyframe: true), p1 = payload(4000, keyframe: false, seed: 2), k2 = payload(2000, keyframe: true, seed: 3)
        var got: [Data] = []
        for d in tx.packetize(k1, keyframe: true, now: 0) { got += rx.ingest(d, now: 0) }
        for d in tx.packetize(p1, keyframe: false, now: 0).dropLast() { got += rx.ingest(d, now: 0) }
        for d in tx.packetize(k2, keyframe: true, now: 0) { got += rx.ingest(d, now: 0) }
        XCTAssertEqual(got, [k1, k2])
    }

    func testJoinMidStreamWaitsForKeyframe() {
        let tx = UDPVideoPacketizer(), rx = UDPVideoReassembler()
        let p = payload(1000, keyframe: false), k = payload(1000, keyframe: true, seed: 2)
        var got: [Data] = []
        for d in tx.packetize(p, keyframe: false, now: 0) { got += rx.ingest(d, now: 0) }
        XCTAssertTrue(rx.tick(now: 0.01).needKeyframe)
        for d in tx.packetize(k, keyframe: true, now: 0.02) { got += rx.ingest(d, now: 0.02) }
        XCTAssertEqual(got, [k])
    }

    func testFrameIdWraparound() {
        XCTAssertTrue(UDPVideoWire.isNewer(0, than: UInt32.max))
        XCTAssertFalse(UDPVideoWire.isNewer(UInt32.max, than: 0))
    }

    func testProbeIsIgnoredByReassembler() {
        let rx = UDPVideoReassembler()
        XCTAssertTrue(rx.ingest(UDPVideoWire.probe(), now: 0).isEmpty)
        XCTAssertEqual(UDPVideoWire.parseVideo(UDPVideoWire.probe())?.0.flags.contains(.probe), true)
    }

    /// Review finding: a lost last frame before a static screen. Nothing newer
    /// arrives, so only the heartbeat reveals it; it is then NACKed whole.
    func testLostTailFrameIsRecoveredViaHeartbeat() {
        let tx = UDPVideoPacketizer(), rx = UDPVideoReassembler()
        let k = payload(2000, keyframe: true), p = payload(300, keyframe: false, seed: 6)
        var got: [Data] = []
        for d in tx.packetize(k, keyframe: true, now: 0) { got += rx.ingest(d, now: 0) }
        _ = tx.packetize(p, keyframe: false, now: 0)          // single datagram, lost
        XCTAssertTrue(rx.tick(now: 0.05).nacks.isEmpty, "nothing is known missing yet")
        XCTAssertTrue(rx.ingest(UDPVideoWire.heartbeat(lastFrameId: tx.lastFrameId), now: 0.1).isEmpty)
        rx.noteHeartbeat(lastFrameId: tx.lastFrameId, now: 0.1)
        let (nacks, _) = rx.tick(now: 0.101)
        XCTAssertEqual(nacks.count, 1)
        for n in nacks { for d in tx.resend(nack: n, now: 0.102) { got += rx.ingest(d, now: 0.103) } }
        XCTAssertEqual(got, [k, p])
    }

    /// Review finding #1 (checked: not a bug): the very first keyframe of a
    /// flow, with a fragment lost, is still NACKed and repaired.
    func testFirstKeyframeWithLostFragmentIsRepaired() {
        let tx = UDPVideoPacketizer(), rx = UDPVideoReassembler()
        let k = payload(20000, keyframe: true)
        var da = tx.packetize(k, keyframe: true, now: 0)
        da.remove(at: 5)
        var got: [Data] = []
        for d in da { got += rx.ingest(d, now: 0) }
        let (nacks, needKF) = rx.tick(now: 0.01)
        XCTAssertFalse(needKF)
        XCTAssertEqual(nacks.count, 1)
        for n in nacks { for d in tx.resend(nack: n, now: 0.011) { got += rx.ingest(d, now: 0.012) } }
        XCTAssertEqual(got, [k])
    }

    func testReportAndHeartbeatWire() {
        XCTAssertTrue(UDPVideoWire.isReport(UDPVideoWire.report()))
        XCTAssertFalse(UDPVideoWire.isReport(UDPVideoWire.encodeNack(frameId: 1, missing: [])))
        XCTAssertEqual(UDPVideoWire.parseVideo(UDPVideoWire.probe(nonce: 42))?.0.frameId, 42)
        XCTAssertEqual(UDPVideoWire.parseVideo(UDPVideoWire.heartbeat(lastFrameId: 7))?.0.flags.contains(.heartbeat), true)
    }

    /// 600 frames over a lossy, reordering link (8% datagram loss both ways,
    /// keyframe every 60): every delivered frame must be in order and
    /// decodable (a frame after a gap must be a keyframe), and NACK resends
    /// must recover nearly everything.
    func testRandomLossAndReorderingSimulation() {
        var rng = SystemRandomNumberGenerator()
        let tx = UDPVideoPacketizer(), rx = UDPVideoReassembler()
        var inFlight: [(at: Double, data: Data)] = []      // sender → receiver
        var nackFlight: [(at: Double, data: Data)] = []    // receiver → sender
        var sent: [Data] = [], delivered: [Data] = []
        var forceKey = false
        let lossRate = 0.08
        func lose() -> Bool { Double.random(in: 0..<1, using: &rng) < lossRate }
        func jitter() -> Double { Double.random(in: 0.002...0.012, using: &rng) }
        var t = 0.0
        var frameNo = 0
        while t < 25 {
            if frameNo < 600, t >= Double(frameNo) / 60 * 2, Int(t * 2) % 2 == 0 || frameNo % 60 == 59 {
                let key = frameNo % 60 == 0 || forceKey
                forceKey = false
                let f = payload(Int.random(in: 500...(key ? 30000 : 6000), using: &rng), keyframe: key, seed: UInt8(frameNo & 0xFF))
                sent.append(f)
                for d in tx.packetize(f, keyframe: key, now: t) where !lose() { inFlight.append((t + jitter(), d)) }
                frameNo += 1
            }
            inFlight.sort { $0.at < $1.at }
            while let first = inFlight.first, first.at <= t {
                inFlight.removeFirst()
                if let (h, _) = UDPVideoWire.parseVideo(first.data), h.flags.contains(.heartbeat) {
                    rx.noteHeartbeat(lastFrameId: h.frameId, now: t)
                } else {
                    delivered += rx.ingest(first.data, now: t)
                }
            }
            nackFlight.sort { $0.at < $1.at }
            while let first = nackFlight.first, first.at <= t {
                nackFlight.removeFirst()
                for d in tx.resend(nack: first.data, now: t) where !lose() { inFlight.append((t + jitter(), d)) }
            }
            if Int((t * 1000).rounded()) % 100 == 0, !lose() {
                inFlight.append((t + jitter(), UDPVideoWire.heartbeat(lastFrameId: tx.lastFrameId)))
            }
            let (nacks, needKF) = rx.tick(now: t)
            for n in nacks where !lose() { nackFlight.append((t + jitter(), n)) }
            if needKF { forceKey = true }
            t += 0.001
        }
        // In order, and every jump over a missing frame lands on a keyframe.
        var lastIndex = -1
        for f in delivered {
            guard let i = sent.firstIndex(of: f) else { return XCTFail("unknown frame") }
            XCTAssertGreaterThan(i, lastIndex)
            if i != lastIndex + 1 { XCTAssertTrue(UDPVideoWire.isKeyframe(f), "gap must resume at a keyframe") }
            lastIndex = i
        }
        let ratio = Double(delivered.count) / Double(sent.count)
        XCTAssertGreaterThan(ratio, 0.90, "delivered \(delivered.count)/\(sent.count), lost \(rx.stats.framesLost)")
    }
}
