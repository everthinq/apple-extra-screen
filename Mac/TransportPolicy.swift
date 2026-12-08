import Foundation

/// Picks TCP or UDP video on a wireless link, from the phone's 5 s stats
/// (Apple extra screen app fork).
///
/// Measured 2026-12-09 (iPhone 11 Pro Max, clean 5 GHz Wi-Fi, Best): TCP was
/// as fast as UDP and had fewer hitches (3-15 vs 5-29 per 5 s). OpenDisplay's
/// own research shows UDP+NACK beating TCP on lossy or crowded Wi-Fi (worst
/// frame ~58 → ~30 ms). So: start on TCP, move to UDP when TCP struggles for
/// two windows in a row (slow frames, send backlog), return to TCP after a
/// minute of clean UDP (no loss, fast frames).
/// Windows are the phone's 5 s totals (fps, stalls, udpLost) and e2e95. Every
/// switch costs a keyframe, so each mode is held at least `minDwell`.
struct TransportPolicy {
    enum Mode: Equatable { case tcp, udp }
    enum Decision: Equatable { case stay, switchToUDP, switchToTCP }

    /// One phone stats window (~5 s) plus the Mac's own send drops in it.
    struct Window {
        var fps: Double
        var e2e95: Double      // ms, worst 5% of frames
        var stalls: Int        // frames > 50 ms late
        var udpLost: Int       // frames given up on the UDP path
        var netDrops: Int      // frames skipped because TCP sends backed up
    }

    static let badE2E95 = 60.0
    static let goodE2E95 = 40.0
    // Stalls (frame gaps > 50 ms) per 5 s window. Measured 2026-12-09 on
    // clean Wi-Fi: 0-9 depending on what's on screen (content gaps), with
    // e2e95 ~30 ms; under a Wi-Fi flood 5-12 with e2e95 > 50. So stalls count
    // as network trouble only together with slow frames (e2e95 > 40 ms).
    static let badStalls = 8
    static let badNetDrops = 5
    static let badWindowsToSwitch = 2
    static let cleanSecondsToReturn: TimeInterval = 60
    static let minDwell: TimeInterval = 30
    /// A session's first windows hold its startup (first keyframe, display
    /// setup: fps ~20, e2e95 ~70-90 ms, seen 2026-12-09) — not the network.
    static let warmupWindows = 2
    /// Below this the screen is mostly static: the window says nothing.
    static let minFps = 10.0

    /// After the UDP flow fails on its own (blocked port, lost replies),
    /// UDP is not tried again for 30 s, then 60, 120 … up to 10 min.
    static let maxUDPBackoff: TimeInterval = 600

    private(set) var mode: Mode = .tcp
    private var lastSwitchAt: TimeInterval = -.infinity
    private var udpFailures = 0
    private var udpAllowedAt: TimeInterval = -.infinity
    private var badStreak = 0
    private var cleanSince: TimeInterval?
    private var windowsSeen = 0

    mutating func observe(_ w: Window, now: TimeInterval) -> Decision {
        windowsSeen += 1
        guard windowsSeen > Self.warmupWindows, w.fps >= Self.minFps else { return .stay }
        switch mode {
        case .tcp:
            let bad = w.e2e95 > Self.badE2E95 || w.netDrops >= Self.badNetDrops
                || (w.stalls >= Self.badStalls && w.e2e95 > Self.goodE2E95)
            badStreak = bad ? badStreak + 1 : 0
            guard badStreak >= Self.badWindowsToSwitch,
                  now - lastSwitchAt >= Self.minDwell,
                  now >= udpAllowedAt else { return .stay }
            set(.udp, now: now)
            return .switchToUDP
        case .udp:
            let clean = w.udpLost == 0 && w.e2e95 < Self.goodE2E95
            guard clean else { cleanSince = nil; return .stay }
            let since = cleanSince ?? now
            cleanSince = since
            guard now - since >= Self.cleanSecondsToReturn,
                  now - lastSwitchAt >= Self.minDwell else { return .stay }
            udpFailures = 0   // UDP worked: forget earlier failures
            set(.tcp, now: now)
            return .switchToTCP
        }
    }

    /// The UDP flow failed on its own (no ack, no reports): video is on TCP.
    mutating func fellBackToTCP(now: TimeInterval) {
        guard mode == .udp else { return }
        udpFailures += 1
        let backoff = min(Self.maxUDPBackoff, Self.minDwell * pow(2, Double(udpFailures - 1)))
        udpAllowedAt = now + backoff
        set(.tcp, now: now)
    }

    private mutating func set(_ m: Mode, now: TimeInterval) {
        mode = m
        lastSwitchAt = now
        badStreak = 0
        cleanSince = nil
    }
}
