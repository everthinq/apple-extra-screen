import Foundation

/// Picks TCP or UDP video on a wireless link, from the phone's 5 s stats
/// (Apple extra screen app fork).
///
/// Measured 2026-12-09 (iPhone 11 Pro Max, clean 5 GHz Wi-Fi, Best): TCP was
/// as fast as UDP and had fewer hitches (3-15 vs 5-29 per 5 s). OpenDisplay's
/// own research shows UDP+NACK beating TCP on lossy or crowded Wi-Fi (worst
/// frame ~58 → ~30 ms). So: start on TCP, move to UDP when TCP struggles for
/// two windows in a row, return to TCP after a minute of clean UDP. Every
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
    static let badStalls = 3
    static let badNetDrops = 5
    static let badWindowsToSwitch = 2
    static let cleanSecondsToReturn: TimeInterval = 60
    static let minDwell: TimeInterval = 30
    /// Below this the screen is mostly static: the window says nothing.
    static let minFps = 10.0

    private(set) var mode: Mode = .tcp
    private var lastSwitchAt: TimeInterval = -.infinity
    private var badStreak = 0
    private var cleanSince: TimeInterval?

    mutating func observe(_ w: Window, now: TimeInterval) -> Decision {
        guard w.fps >= Self.minFps else { return .stay }
        switch mode {
        case .tcp:
            let bad = w.e2e95 > Self.badE2E95 || w.stalls >= Self.badStalls
                || w.netDrops >= Self.badNetDrops
            badStreak = bad ? badStreak + 1 : 0
            guard badStreak >= Self.badWindowsToSwitch,
                  now - lastSwitchAt >= Self.minDwell else { return .stay }
            set(.udp, now: now)
            return .switchToUDP
        case .udp:
            let clean = w.udpLost == 0 && w.stalls == 0 && w.e2e95 < Self.goodE2E95
            guard clean else { cleanSince = nil; return .stay }
            let since = cleanSince ?? now
            cleanSince = since
            guard now - since >= Self.cleanSecondsToReturn,
                  now - lastSwitchAt >= Self.minDwell else { return .stay }
            set(.tcp, now: now)
            return .switchToTCP
        }
    }

    /// The UDP flow failed on its own (no ack, no reports): video is on TCP.
    mutating func fellBackToTCP(now: TimeInterval) {
        guard mode == .udp else { return }
        set(.tcp, now: now)
    }

    private mutating func set(_ m: Mode, now: TimeInterval) {
        mode = m
        lastSwitchAt = now
        badStreak = 0
        cleanSince = nil
    }
}
