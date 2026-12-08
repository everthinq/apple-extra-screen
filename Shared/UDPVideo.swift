import Foundation

// UDP video path ("udpnack"), added for the "Apple extra screen app" fork.
//
// Why: OpenDisplay's own transport study (research/transport-2026-09-30)
// found that on Wi-Fi, UDP with resend requests was the only mode that beat
// TCP — the worst frame dropped from ~58 to ~30 ms at 5K and the rare
// 150–350 ms TCP tails under interference went away. On a cable TCP stays
// best, so this path is used on wireless links only (router Wi-Fi or AWDL).
//
// Wire format (all integers big-endian):
//   Video datagram (sender → receiver), 12-byte header + fragment bytes:
//     'O' 'V' ver flags | frameId u32 | fragIndex u16 | fragCount u16 | bytes
//     flags: bit0 keyframe, bit1 resend,
//            bit2 probe     (no frame, fragCount 0; frameId = flow nonce,
//                            echoed in the TCP videoAck),
//            bit3 heartbeat (no frame, fragCount 0; frameId = last frame sent,
//                            every 100 ms, so a lost tail frame on a static
//                            screen is still noticed and NACKed)
//   NACK datagram (receiver → sender, on the same UDP flow):
//     'O' 'N' ver 0 | frameId u32 | n u16 | n × fragIndex u16
//     n == 0 means "nothing of this frame arrived — resend all of it".
//   Report datagram (receiver → sender, answers each heartbeat):
//     'O' 'R' ver 0  — proves the UDP path still delivers; without reports
//     the sender falls back to TCP.
// The reassembled frame is byte-for-byte the payload the TCP path carries
// after its 4-byte length prefix (telemetry JSON prefix + Annex B).

enum UDPVideoWire {
    static let version: UInt8 = 1
    static let headerSize = 12
    /// Fits a 1280-byte IPv6 minimum MTU with UDP/IP headers to spare, so no
    /// IP fragmentation on AWDL (IPv6 link-local) or Wi-Fi.
    static let maxDatagram = 1200
    static var maxFragmentBytes: Int { maxDatagram - headerSize }
    static let maxNackIndices = 500

    struct Flags: OptionSet {
        let rawValue: UInt8
        static let keyframe = Flags(rawValue: 1 << 0)
        static let resend = Flags(rawValue: 1 << 1)
        static let probe = Flags(rawValue: 1 << 2)
        static let heartbeat = Flags(rawValue: 1 << 3)
    }

    struct Header: Equatable {
        var flags: Flags
        var frameId: UInt32
        var fragIndex: UInt16
        var fragCount: UInt16

        static func == (a: Header, b: Header) -> Bool {
            a.flags.rawValue == b.flags.rawValue && a.frameId == b.frameId
                && a.fragIndex == b.fragIndex && a.fragCount == b.fragCount
        }
    }

    static func encodeVideo(_ h: Header, fragment: Data) -> Data {
        var d = Data(capacity: headerSize + fragment.count)
        d.append(UInt8(ascii: "O")); d.append(UInt8(ascii: "V"))
        d.append(version); d.append(h.flags.rawValue)
        appendU32(&d, h.frameId)
        appendU16(&d, h.fragIndex)
        appendU16(&d, h.fragCount)
        d.append(fragment)
        return d
    }

    static func probe(nonce: UInt32 = 0) -> Data {
        encodeVideo(Header(flags: .probe, frameId: nonce, fragIndex: 0, fragCount: 0), fragment: Data())
    }

    static func heartbeat(lastFrameId: UInt32) -> Data {
        encodeVideo(Header(flags: .heartbeat, frameId: lastFrameId, fragIndex: 0, fragCount: 0), fragment: Data())
    }

    static func report() -> Data {
        Data([UInt8(ascii: "O"), UInt8(ascii: "R"), version, 0])
    }

    static func isReport(_ d: Data) -> Bool {
        d.count >= 4 && d[d.startIndex] == UInt8(ascii: "O") && d[d.startIndex + 1] == UInt8(ascii: "R")
    }

    /// Header + the fragment's byte range inside `d`.
    static func parseVideo(_ d: Data) -> (Header, Range<Data.Index>)? {
        guard d.count >= headerSize else { return nil }
        let b = d.startIndex
        guard d[b] == UInt8(ascii: "O"), d[b + 1] == UInt8(ascii: "V"), d[b + 2] == version else { return nil }
        let h = Header(flags: Flags(rawValue: d[b + 3]),
                       frameId: readU32(d, b + 4),
                       fragIndex: readU16(d, b + 8),
                       fragCount: readU16(d, b + 10))
        return (h, (b + headerSize)..<d.endIndex)
    }

    static func encodeNack(frameId: UInt32, missing: [UInt16]) -> Data {
        let list = missing.prefix(maxNackIndices)
        var d = Data(capacity: 10 + list.count * 2)
        d.append(UInt8(ascii: "O")); d.append(UInt8(ascii: "N"))
        d.append(version); d.append(0)
        appendU32(&d, frameId)
        appendU16(&d, UInt16(list.count))
        for i in list { appendU16(&d, i) }
        return d
    }

    static func parseNack(_ d: Data) -> (frameId: UInt32, missing: [UInt16])? {
        guard d.count >= 10 else { return nil }
        let b = d.startIndex
        guard d[b] == UInt8(ascii: "O"), d[b + 1] == UInt8(ascii: "N"), d[b + 2] == version else { return nil }
        let frameId = readU32(d, b + 4)
        let n = Int(readU16(d, b + 8))
        guard d.count >= 10 + n * 2 else { return nil }
        let missing = (0..<n).map { readU16(d, b + 10 + $0 * 2) }
        return (frameId, missing)
    }

    /// True when a framed video payload (optional `{...}` telemetry prefix +
    /// Annex B) is a keyframe. The sender's encoder puts the parameter sets
    /// first on every keyframe (VideoEncoder.EncodedFrame): H.264 SPS
    /// (nal type 7) or HEVC VPS (type 32, header byte 0x40). Neither byte can
    /// start a non-key frame of the other codec, so no codec hint is needed.
    static func isKeyframe(_ payload: Data) -> Bool {
        let limit = min(payload.endIndex, payload.startIndex + 512) - 4
        var i = payload.startIndex
        while i < limit {
            if payload[i] == 0, payload[i + 1] == 0, payload[i + 2] == 0, payload[i + 3] == 1 {
                let nal = payload[i + 4]
                return nal == 0x40 || (nal & 0x9F) == 0x07
            }
            i += 1
        }
        return false
    }

    /// Serial-number comparison (RFC 1982): is `a` after `b`, wrapping at 2^32.
    @inline(__always)
    static func isNewer(_ a: UInt32, than b: UInt32) -> Bool {
        Int32(bitPattern: a &- b) > 0
    }

    private static func appendU32(_ d: inout Data, _ v: UInt32) {
        d.append(UInt8(v >> 24)); d.append(UInt8((v >> 16) & 0xFF))
        d.append(UInt8((v >> 8) & 0xFF)); d.append(UInt8(v & 0xFF))
    }
    private static func appendU16(_ d: inout Data, _ v: UInt16) {
        d.append(UInt8(v >> 8)); d.append(UInt8(v & 0xFF))
    }
    private static func readU32(_ d: Data, _ i: Data.Index) -> UInt32 {
        UInt32(d[i]) << 24 | UInt32(d[i + 1]) << 16 | UInt32(d[i + 2]) << 8 | UInt32(d[i + 3])
    }
    private static func readU16(_ d: Data, _ i: Data.Index) -> UInt16 {
        UInt16(d[i]) << 8 | UInt16(d[i + 1])
    }
}

// MARK: - Sender side

/// Splits frames into datagrams and keeps recent frames for resends.
/// Not thread-safe: use from one queue (MacSender's `queue`).
final class UDPVideoPacketizer {
    private struct Sent {
        let frameId: UInt32
        let keyframe: Bool
        let payload: Data
        let at: TimeInterval
    }

    /// Frames older than this are not resent: by then the receiver has given
    /// up on them and asked for a keyframe (see UDPVideoReassembler.giveUp).
    var historyAge: TimeInterval = 0.5
    var historyFrames = 64
    private var nextId: UInt32 = 1
    private var history: [Sent] = []

    private(set) var resentDatagrams = 0
    private(set) var nacksReceived = 0
    /// Id of the newest frame handed out (for heartbeats).
    var lastFrameId: UInt32 { nextId &- 1 }

    func packetize(_ payload: Data, keyframe: Bool, now: TimeInterval) -> [Data] {
        let id = nextId
        nextId &+= 1
        history.append(Sent(frameId: id, keyframe: keyframe, payload: payload, at: now))
        prune(now: now)
        return datagrams(frameId: id, keyframe: keyframe, payload: payload, only: nil, resend: false)
    }

    /// Datagrams answering one NACK; empty if the frame is unknown or too old.
    func resend(nack: Data, now: TimeInterval) -> [Data] {
        guard let (frameId, missing) = UDPVideoWire.parseNack(nack) else { return [] }
        nacksReceived += 1
        prune(now: now)
        guard let sent = history.first(where: { $0.frameId == frameId }) else { return [] }
        let out = datagrams(frameId: sent.frameId, keyframe: sent.keyframe, payload: sent.payload,
                            only: missing.isEmpty ? nil : missing, resend: true)
        resentDatagrams += out.count
        return out
    }

    func reset() {
        history.removeAll()
    }

    private func prune(now: TimeInterval) {
        history.removeAll { now - $0.at > historyAge }
        if history.count > historyFrames { history.removeFirst(history.count - historyFrames) }
    }

    private func datagrams(frameId: UInt32, keyframe: Bool, payload: Data,
                           only: [UInt16]?, resend: Bool) -> [Data] {
        let chunk = UDPVideoWire.maxFragmentBytes
        let count = max(1, (payload.count + chunk - 1) / chunk)
        guard count <= Int(UInt16.max) else { return [] }
        var flags: UDPVideoWire.Flags = keyframe ? .keyframe : []
        if resend { flags.insert(.resend) }
        let indices: [Int] = only.map { $0.map(Int.init).filter { $0 < count } } ?? Array(0..<count)
        return indices.map { i in
            let start = payload.startIndex + i * chunk
            let end = min(start + chunk, payload.endIndex)
            let header = UDPVideoWire.Header(flags: flags, frameId: frameId,
                                             fragIndex: UInt16(i), fragCount: UInt16(count))
            return UDPVideoWire.encodeVideo(header, fragment: payload.subdata(in: start..<end))
        }
    }
}

// MARK: - Receiver side

/// Reassembles frames, delivers them strictly in order (each P-frame needs
/// the one before it), asks for missing pieces, and after a real loss skips
/// to the next keyframe. Not thread-safe: use from the receiver's queue.
final class UDPVideoReassembler {
    /// Ask for a frame's missing pieces once a newer frame shows up, or after
    /// this much silence on the frame itself (catches a lost tail).
    var nackDelay: TimeInterval = 0.004
    /// Re-ask at most this often per frame.
    var nackInterval: TimeInterval = 0.015
    /// Give up on the head frame after this long: skip to the next keyframe.
    var giveUp: TimeInterval = 0.150

    struct Stats {
        var datagrams = 0
        var duplicates = 0
        var framesDelivered = 0
        var framesLost = 0        // given up on (resends did not arrive in time)
        var framesSkipped = 0     // complete but undecodable (waiting for a keyframe)
        var nacksSent = 0
    }
    private(set) var stats = Stats()

    private struct Partial {
        var frags: [Data?]
        var received = 0
        var keyframe: Bool
        var firstAt: TimeInterval
        var lastAt: TimeInterval
        var lastNackAt: TimeInterval = -1
        var complete: Bool { received == frags.count }
    }

    private var partials: [UInt32: Partial] = [:]
    /// Frames we know exist (a newer one arrived) but of which nothing came.
    private var gaps: [UInt32: (firstAt: TimeInterval, lastNackAt: TimeInterval)] = [:]
    private var next: UInt32?
    private var highest: UInt32?
    private var awaitingKeyframe = true
    private var headSince: TimeInterval?

    func reset() {
        partials.removeAll()
        gaps.removeAll()
        next = nil
        highest = nil
        awaitingKeyframe = true
        headSince = nil
    }

    /// Feed one datagram. Returns frames that became deliverable, in order.
    /// Probes return nothing (the caller answers them on the control channel).
    func ingest(_ datagram: Data, now: TimeInterval) -> [Data] {
        guard let (h, range) = UDPVideoWire.parseVideo(datagram),
              !h.flags.contains(.probe), !h.flags.contains(.heartbeat), h.fragCount > 0, h.fragIndex < h.fragCount else { return [] }
        stats.datagrams += 1
        if let n = next, h.frameId != n, !UDPVideoWire.isNewer(h.frameId, than: n) {
            stats.duplicates += 1   // already delivered or skipped
            return []
        }
        if highest == nil || UDPVideoWire.isNewer(h.frameId, than: highest!) {
            if let hi = highest, let n = next {
                // Every id between the old highest and this one is now known to exist.
                var id = hi &+ 1
                var steps = 0
                while id != h.frameId && steps < 256 {
                    if partials[id] == nil, UDPVideoWire.isNewer(id, than: n) || id == n {
                        gaps[id] = gaps[id] ?? (now, -1)
                    }
                    id &+= 1; steps += 1
                }
            }
            highest = h.frameId
        }
        gaps[h.frameId] = nil
        var p = partials[h.frameId] ?? Partial(frags: Array(repeating: nil, count: Int(h.fragCount)),
                                               keyframe: h.flags.contains(.keyframe),
                                               firstAt: now, lastAt: now)
        guard p.frags.count == Int(h.fragCount) else { return [] }
        if p.frags[Int(h.fragIndex)] == nil {
            p.frags[Int(h.fragIndex)] = datagram.subdata(in: range)
            p.received += 1
        } else {
            stats.duplicates += 1
        }
        p.lastAt = now
        partials[h.frameId] = p
        if next == nil, p.keyframe {
            next = h.frameId   // start at the first keyframe we see
            dropOlder(than: h.frameId)
        }
        return drain(now: now)
    }

    /// A heartbeat names the newest frame the sender has sent. Frames past
    /// our newest that never showed up become known gaps (NACKed by tick),
    /// so a lost last frame before a static screen does not go unnoticed.
    func noteHeartbeat(lastFrameId: UInt32, now: TimeInterval) {
        guard let n = next, let hi = highest, UDPVideoWire.isNewer(lastFrameId, than: hi) else { return }
        var id = hi &+ 1
        var steps = 0
        while steps < 256 {
            if partials[id] == nil, id == n || UDPVideoWire.isNewer(id, than: n) {
                gaps[id] = gaps[id] ?? (now, -1)
            }
            if id == lastFrameId { break }
            id &+= 1; steps += 1
        }
        highest = lastFrameId
        _ = drain(now: now)   // nothing new can complete; this only arms the head timer
    }

    /// Run every few ms. Returns NACK datagrams to send, and whether the
    /// sender should be asked for a keyframe (a frame was given up on).
    func tick(now: TimeInterval) -> (nacks: [Data], needKeyframe: Bool) {
        guard let n = next, let hi = highest else {
            // Joined mid-stream: frames arrive but no keyframe yet. Ask for
            // one (the caller rate-limits) and keep memory bounded.
            guard !partials.isEmpty else { return ([], false) }
            if partials.count > 64 { partials.removeAll(); gaps.removeAll(); highest = nil }
            return ([], true)
        }
        var nacks: [Data] = []
        var id = n
        var steps = 0
        while (id == hi || UDPVideoWire.isNewer(hi, than: id)) && steps < 128 {
            if var p = partials[id] {
                let newerSeen = UDPVideoWire.isNewer(hi, than: id)
                if !p.complete, newerSeen || now - p.lastAt >= nackDelay,
                   now - p.lastNackAt >= nackInterval {
                    let missing = p.frags.indices.filter { p.frags[$0] == nil }.map { UInt16($0) }
                    nacks.append(UDPVideoWire.encodeNack(frameId: id, missing: missing))
                    p.lastNackAt = now
                    partials[id] = p
                }
            } else if var g = gaps[id], now - g.lastNackAt >= nackInterval {
                nacks.append(UDPVideoWire.encodeNack(frameId: id, missing: []))
                g.lastNackAt = now
                gaps[id] = g
            }
            id &+= 1; steps += 1
        }
        stats.nacksSent += nacks.count

        // Head stuck too long → it is lost; skip ahead and wait for a keyframe.
        var needKeyframe = false
        if let since = headSince, now - since > giveUp, let head = next {
            stats.framesLost += 1
            partials[head] = nil
            gaps[head] = nil
            next = head &+ 1
            awaitingKeyframe = true
            headSince = nil
            needKeyframe = true
            _ = drain(now: now)   // frames behind it are undecodable; drain skips them
        }
        // Safety valve against unbounded growth (e.g. a very long outage).
        if partials.count > 512 || gaps.count > 512 {
            reset()
            needKeyframe = true
        }
        return (nacks, needKeyframe)
    }

    private func drain(now: TimeInterval) -> [Data] {
        var out: [Data] = []
        while let n = next {
            if let p = partials[n], p.complete {
                partials[n] = nil
                next = n &+ 1
                headSince = nil
                if awaitingKeyframe && !p.keyframe {
                    stats.framesSkipped += 1
                    continue
                }
                awaitingKeyframe = false
                var frame = Data(capacity: p.frags.reduce(0) { $0 + ($1?.count ?? 0) })
                for f in p.frags { frame.append(f!) }
                stats.framesDelivered += 1
                out.append(frame)
                continue
            }
            // Head incomplete. A complete keyframe further on makes it moot.
            if let k = partials.filter({ $0.value.complete && $0.value.keyframe
                                         && UDPVideoWire.isNewer($0.key, than: n) })
                               .keys.min(by: { UDPVideoWire.isNewer($1, than: $0) }) {
                stats.framesLost += 1
                dropOlder(than: k)
                next = k
                headSince = nil
                continue
            }
            // Nothing newer known yet means nothing is missing yet.
            if let hi = highest, UDPVideoWire.isNewer(hi, than: n) || partials[n] != nil {
                if headSince == nil { headSince = partials[n]?.firstAt ?? gaps[n]?.firstAt ?? now }
            }
            break
        }
        return out
    }

    private func dropOlder(than id: UInt32) {
        partials = partials.filter { !UDPVideoWire.isNewer(id, than: $0.key) }
        gaps = gaps.filter { !UDPVideoWire.isNewer(id, than: $0.key) }
    }
}
