// StreamReceiver — the listening half of OpenDisplay: receive video over
// TCP and display it. Compiled into BOTH targets (see project.yml): it is
// the iOS app's core, and the Mac app's receiver mode (issue #82) reuses it
// unchanged to turn a spare Mac into a display.
//
// Pipeline:  TCP socket -> deframe -> Annex B parse -> CMSampleBuffer
//            -> AVSampleBufferDisplayLayer (decodes + renders)
//
// The receiver LISTENS; the sending Mac connects (required for usbmux/USB).
// Wire protocol: [4-byte big-endian length][Annex B payload].
//
// Keep this file UIKit/AppKit-free — platform specifics (device kind,
// default names, cursor drawing, orientation) are injected by the app layer.

import Foundation
import Network
import AVFoundation
import CoreMedia
import VideoToolbox
import QuartzCore
import ImageIO

/// One-second window of pipeline health, plus per-frame timing samples for
/// the performance overlay graph.
struct PerfStats: Equatable {
    var fps = 0
    var mbps = 0.0
    var avgFrameMs = 0.0
    var maxFrameMs = 0.0
    var stalls = 0               // frames that arrived >50ms late (this window)
    var decodeFlushes = 0        // display layer failures since connect
    var samples: [Double] = []   // last ~120 inter-frame intervals, ms
    // True end-to-end latency (Mac capture → phone display handoff), using
    // the clock offset estimated from timestamped ping/pong.
    var e2eP50 = 0.0
    var e2eP95 = 0.0
    var encodeP50 = 0.0          // Mac-side capture→socket (encode + queue)
    var rttMs = 0.0              // control-channel round trip
    var e2eSamples: [Double] = []  // last ~120 per-frame e2e latencies, ms
    var transport = "—"          // USB (loopback via usbmux), Cable (direct link) or WiFi
    var codec = ""               // "H.264" or "HEVC" once a stream is known
    var hitches = 0              // gaps over 1.5x the median interval (last ~120 frames)
    var cursorPerSec = 0         // cursor position updates applied (this window)
    var cursorLost = 0           // UDP cursor datagrams missing or reordered (this window)
    var macDrops = 0             // enc + net drops (legacy total)
    var macEncDrops = 0          // Mac skipped capture: encoder busy
    var macNetDrops = 0          // Mac skipped capture: TCP queue full
    var macPending = 0           // Mac send queue depth right now
    var inputP50 = 0.0           // touch sent → CGEvent injected on the Mac, ms
    var inputP95 = 0.0
    var capFps = 0               // frames ScreenCaptureKit delivered on the Mac
    // Metal renderer path only:
    var decodeP50 = 0.0          // VTDecompressionSession decode, ms
    var photonP50 = 0.0          // Mac capture → frame actually on glass, ms
    var photonP95 = 0.0
    // Audio, measured on the same clock as e2eP50 above (Mac capture →
    // arrival here, via the ping/pong offset), so the two are comparable.
    var audioE2eP50 = 0.0
    // Audio latency minus video latency. Positive = audio is behind the
    // picture, negative = ahead. This is the number that says whether the two
    // are in sync; the individual latencies only say how far behind live
    // everything is.
    var avSkewMs = 0.0
    var audioDepth = 0           // jitter buffer occupancy, packets
    var audioTarget = 0          // pre-roll depth; grows if the link underruns
    var audioUnderruns = 0       // buffer ran dry (this report)
    var audioDrops = 0           // packets dropped at capacity (this report)
}

// MARK: - Peer-driven update signals (issue #132)

/// What the connected (sending) Mac tells us about compatibility. The iOS app
/// feeds this into its VersionGate; the Mac receiver panel shows it inline.
enum PeerUpdateSignal: Equatable {
    case updateReceiver(message: String, storeURL: URL)  // Mac sent `updateRequired`
    case updateMac(message: String)                      // sender's pv is below our floor
}

final class StreamReceiver: ObservableObject {

    @Published var status = "Starting…"
    @Published var fps = 0
    @Published var connected = false
    @Published var videoSize = CGSize.zero   // for touch coordinate mapping
    @Published var perf = PerfStats()
    // Compatibility signal from the connected Mac (issue #132). Nil = no signal.
    // Merged into the update gate by ReceiverScreen.
    @Published var peerSignal: PeerUpdateSignal?
    /// Mac protocol version from the most recent `welcome` message.
    @Published private(set) var macProtocolVersion = WireProtocol.assumedWhenAbsent

    /// True when the connected Mac understands pencil/proximity wire messages.
    var macSupportsPencilWire: Bool { macProtocolVersion >= WireProtocol.pencilWireVersion }

    private var listener: NWListener?
    private var listenerHealthy = false
    private var connection: NWConnection?
    /// Whether this connection's sender tags its frames (protocol 4+).
    ///
    /// Per-connection, and false until `welcome` says otherwise: our own
    /// `hello` goes out before we know what the sender speaks, and its
    /// `welcome` arrives as a legacy frame for the same reason. Reset when a
    /// connection is adopted, so a session inherits nothing from the last one.
    private var senderSpeaksTaggedFrames = false
    /// Log-once guards: an unreadable frame kind repeats at frame rate, and a
    /// per-frame log would bury the rest of the session's diagnostics.
    private var loggedUnknownFrameType = false
    private var loggedAudioFormat = false
    private var loggedAudioMalformed = false
    /// Audio arrival counters, reported alongside the video stats so the
    /// audio path is visible in the same place as the rest of the pipeline.
    private var audioPacketsThisWindow = 0
    private var audioBytesThisWindow = 0
    /// Per-packet audio latencies, same units and clock as `e2eWindow`.
    private var audioE2eWindow: [Double] = []
    /// Decode and playback for the audio channel. Created eagerly but idle
    /// until packets arrive, so a session that never carries audio pays only
    /// the allocation.
    private let audioPlayer = AudioPlayer()

    /// Silence audio without interrupting the stream. Published so the UI can
    /// bind a toggle to it.
    @Published var audioMuted = false {
        didSet { audioPlayer.isMuted = audioMuted }
    }
    // Cursor side channel: UDP on port+1. Cursor positions ride TCP behind
    // multi-hundred-KB video frames, so over WiFi one late frame stalls the
    // cursor with it (head-of-line blocking). UDP datagrams skip that queue.
    // Optional end to end: advertised in hello only once the listener is
    // ready, and the sender keeps using TCP when it is absent.
    private var cursorListener: NWListener?
    private var cursorListenerReady = false
    private var cursorConnection: NWConnection?
    private var cursorPortAnnounced = false
    // UDP video channel (Apple extra screen app fork, Shared/UDPVideo.swift):
    // port+2, offered in hello as videoPort. The sender uses it on wireless
    // links only (Wi-Fi or AWDL); a cable keeps TCP, which measured best.
    // Which path the decoder follows switches on keyframes: a UDP keyframe
    // moves it to UDP, a TCP keyframe (sender fell back) moves it back, and
    // non-key frames from the other path are dropped (they belong to a
    // reference chain the decoder no longer follows).
    private var videoListener: NWListener?
    private var videoListenerReady = false
    private var videoConnection: NWConnection?
    private var videoPortAnnounced = false
    private var lastAckedProbeNonce: UInt32?
    private var lastVideoDatagramAt = Date.distantPast
    private var lastUDPFrameAt = Date.distantPast
    private let reassembler = UDPVideoReassembler()
    private var videoTickTimer: DispatchSourceTimer?
    private var lastFastKeyframeRequest = Date.distantPast
    private var videoOverUDP = false
    private var udpLostThisWindow = 0
    private var udpNacksThisWindow = 0
    private var lastUDPStats = UDPVideoReassembler.Stats()
    private var videoPort: UInt16 { port &+ 2 }
    // Newcomer connections still proving themselves against a live session
    // (see the listener). Tracked so stop() and adoption can cancel them —
    // an untracked silent socket would sit parked forever and could even
    // adopt into a receiver that was stopped in the meantime.
    private var pendingConnections: [NWConnection] = []
    // What the last hello advertised, to notice a cable appearing
    // mid-session: plugging one creates new interfaces, and a sender can
    // only probe addresses it has been told about.
    private var lastAdvertisedAddrs: [String] = []
    private var addrWatchTimer: DispatchSourceTimer?
    // The cable upgrade (PROTOCOL.md 6.4) is Mac-to-Mac: only Mac
    // receivers put addrs in their hello — see sendHello for why phones
    // must not.
    private var advertisesAddresses: Bool { deviceKind == "Mac" }
    /// Power actions this platform can carry out (PROTOCOL.md 6.6); empty
    /// on platforms that cannot power off (iOS). Set before start(). Offered
    /// in hello, and obeyed, only on a direct-cable session until pairing
    /// exists: anything on the LAN can reach the listener, the cable cannot
    /// be faked from the far end.
    var powerActions: [PowerAction] = []
    /// Called on the main thread once a power action passed the gate.
    var onPowerAction: ((PowerAction) -> Void)?
    private var lastCursorSeq: UInt64 = 0
    // Cursor channel health for the HUD/stats: how many positions landed and
    // how many datagrams never did (sequence gaps + reordered drops). A
    // stuttering pointer with a healthy count means the drawing side; a low
    // count or high loss means the network.
    private var cursorUpdatesThisWindow = 0
    private var cursorLostThisWindow = 0
    private var cursorPort: UInt16 { port &+ 1 }
    private let queue = DispatchQueue(label: "receiver.video")
    private var buffer = Data()
    private var formatDesc: CMVideoFormatDescription?
    #if DEBUG
    private let idleFrameDumper = IdleFrameDumper.makeIfEnabled()
    #endif
    private var streamCodec = "h264"
    private var vps: Data?
    private var sps: Data?
    private var pps: Data?

    // Liveness: the Mac streams video and pings every 2s; if nothing arrives
    // for 5s the connection is half-open (Mac killed, tunnel died) — drop it
    // so the listener can accept a fresh one.
    private var lastDataReceived = Date()
    private var port: UInt16 = 9000
    // Liveness monitors: cancel-and-replace timers (not self-rescheduling
    // asyncAfter chains) so stop() can actually silence them — see #75.
    private var pingTimer: DispatchSourceTimer?
    private var watchdogTimer: DispatchSourceTimer?

    private var framesThisWindow = 0
    private var fpsWindowStart = Date()
    private var bytesThisWindow = 0
    private var stallsThisWindow = 0
    private var decodeFlushes = 0
    private var lastFrameAt: Date?
    private var frameIntervals: [Double] = []   // ring buffer, ms
    private let maxSamples = 120

    // Clock sync (NTP-style): offset = macClock − phoneClock, taken from the
    // ping/pong sample with the lowest RTT (least asymmetric).
    private var offsetSamples: [(rtt: Double, offset: Double)] = []
    private var clockOffsetMs: Double?
    private var lastRttMs = 0.0
    private var e2eWindow: [Double] = []        // capture→display, ms
    private var encodeWindow: [Double] = []     // capture→socket on the Mac, ms
    private var e2eRing: [Double] = []          // per-frame, for the overlay graph
    private var statsReportCounter = 0
    // Totals over the 5 s report (the Mac's auto TCP/UDP policy reads these;
    // the per-second values above feed only the overlay).
    private var reportFrames = 0
    private var reportElapsed = 0.0
    private var reportStalls = 0
    private var reportUDPLost = 0
    private var reportUDPNacks = 0
    private var transport = "—"
    private var macDrops = 0
    private var macEncDrops = 0
    private var macNetDrops = 0
    private var macPending = 0
    private var macInputP50 = 0.0
    private var macInputP95 = 0.0
    private var macCapFps = 0

    private var nowMs: Double { Date().timeIntervalSince1970 * 1000 }

    // Local cursor echo (both called on the main thread): position is
    // normalized [0,1] in video space; the sprite arrives as a PNG with its
    // hotspot anchor and size normalized against the Mac display. The anchor
    // and normalized coordinates use a TOP-LEFT origin (video space).
    var onCursor: ((_ x: Double, _ y: Double, _ visible: Bool) -> Void)?
    var onCursorImage: ((_ image: CGImage, _ anchor: CGPoint, _ normSize: CGSize) -> Void)?
    // The video view attaches only once frames are on screen — usually AFTER
    // the connect-time sprite already arrived (the sender re-sends it only
    // when the cursor changes shape, so a plain arrow would stay invisible
    // forever). Keep the latest of each so a late-attaching view replays
    // them. Main-thread, like the callbacks.
    private(set) var cursorState: (x: Double, y: Double, visible: Bool) = (0.5, 0.5, false)
    private(set) var cursorSprite: (image: CGImage, anchor: CGPoint, normSize: CGSize)?

    // Metal renderer path (experimental, "metalRenderer" setting): we decode
    // explicitly and hand BGRA buffers out; called on the receiver queue.
    var onDecodedFrame: ((_ pixelBuffer: CVPixelBuffer, _ captureMs: Double?) -> Void)?
    private var decompressionSession: VTDecompressionSession?
    private var decodeWindow: [Double] = []
    private var photonWindow: [Double] = []
    private var loggedDisplayPath = false
    private var decodeErrorCount = 0
    // Default OFF: A/B measurement showed the system video layer reaches
    // glass faster than our CAMetalLayer path (iOS gives AVSBDL a dedicated
    // compositor plane). Kept as an experimental toggle + for its metrics.
    private var useMetalPath: Bool { UserDefaults.standard.bool(forKey: "metalRenderer") }

    /// Called by the renderer's presented handler: maps the CACurrentMediaTime-
    /// based glass timestamp into wall-clock ms and computes true photon e2e.
    func recordPresented(presentedTime: CFTimeInterval, captureMs: Double?) {
        guard let captureMs, presentedTime > 0 else { return }
        let presentedWallMs = nowMs - (CACurrentMediaTime() - presentedTime) * 1000
        queue.async {
            guard let offset = self.clockOffsetMs else { return }
            let photon = (presentedWallMs + offset) - captureMs
            if photon > -50, photon < 5000 {
                self.photonWindow.append(max(photon, 0))
            }
        }
    }

    let displayLayer: AVSampleBufferDisplayLayer

    /// Panel size in pixels + scale, announced to the Mac in a "hello"
    /// message so it can size the virtual display. Follows the window: a
    /// rotation, a fold or a multitasking resize re-announces it and the Mac
    /// rebuilds the virtual display to match.
    private(set) var devicePixelsWide = 0
    private(set) var devicePixelsHigh = 0
    var deviceScale: Double = 2
    /// `hello.panel` (PROTOCOL.md 6.7): physical pixels, real scale and, on a
    /// Mac, its own desktop size, in the current orientation. nil derives it
    /// from the legacy fields above, which are the panel's facts on iOS.
    private var panelOverride: PanelAnnouncement?
    private var displayMaxFrameRate = 60
    // Name advertised over Bonjour for the Mac's WiFi picker. iOS 16+ returns
    // a generic "iPhone" from UIDevice.current.name (the user-assigned name
    // needs an entitlement Apple gates behind approval and personal teams
    // can't get), so this is user-editable in Settings. The USB picker gets
    // the real name host-side via lockdownd regardless.
    var serviceName = "OpenDisplay"

    // Platform identity, injected at init so this file stays UI-framework-free.
    /// "iPhone" / "iPad" / "Mac" — announced in the hello (the sender names
    /// the virtual display after it) and used in peer-update copy.
    private let deviceKind: String
    // Decode ceiling advertised in hello (PROTOCOL.md 6.5): the largest
    // stream this machine can actually sustain, which a big panel says
    // nothing about. nil = advertise nothing (sender streams full size).
    /// HEVC decode offer (PROTOCOL.md 6.6); nil advertises H.264 only. The
    /// platform app decides, from its hardware decoder and tested limits.
    /// In the current orientation (PROTOCOL.md 6.5): a rotating receiver
    /// swaps them through `setDecodeLimits`.
    private var hevcCapability: VideoCapability?
    private var maxEncodeWide: Int?
    private var maxEncodeHigh: Int?
    /// Decoder throughput ceiling advertised in `hello.videoCaps`
    /// (PROTOCOL.md 6.5). The sender keeps the raster and lowers the frame
    /// rate to stay under it. nil = advertise none.
    private var maxPixelsPerSecond: Int?
    /// What to advertise when the user-set service name is empty.
    private let fallbackServiceName: String

    // Stable per-install identity, advertised in the Bonjour TXT record and
    // sent in every hello. The Mac uses it to recognize "same device, other
    // transport" — the service name can't serve that role since it's
    // user-editable, and iOS offers no public API for the hardware UDID
    // that usbmuxd reports.
    static let installID: String = {
        if let existing = UserDefaults.standard.string(forKey: "installID") {
            return existing
        }
        let fresh = UUID().uuidString
        UserDefaults.standard.set(fresh, forKey: "installID")
        return fresh
    }()

    private var advertisedService: NWListener.Service {
        var txt = NWTXTRecord()
        txt["id"] = Self.installID
        txt["pv"] = String(WireProtocol.version)   // issue #132
        return NWListener.Service(name: serviceName, type: "_opensidecar._tcp",
                                  domain: nil, txtRecord: txt)
    }

    /// Update the advertised name and re-publish if already listening.
    func setServiceName(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = trimmed.isEmpty ? fallbackServiceName : trimmed
        queue.async {
            guard resolved != self.serviceName else { return }
            self.serviceName = resolved
            if self.listener != nil {
                self.listener?.service = self.advertisedService
                Log.info("re-advertising as \"\(resolved)\"")
            }
        }
    }

    /// Announce the panel this receiver renders onto. Called before start()
    /// and again whenever it changes (iOS window resizes, macOS
    /// display-mode changes) — a live connection re-sends hello so the sender
    /// rebuilds the virtual display for the new dimensions.
    /// `panel` is announced as `hello.panel` when the legacy fields are not
    /// the panel's facts (a Mac receiver); a change of any value re-sends.
    /// `limitsChanged` re-sends even when the panel did not change (see
    /// `setDecodeLimits`). `displayMaxFrameRate` rides in the same hello, so
    /// moving to a screen with another refresh rate (an iPhone Duo fold)
    /// does not make the sender rebuild twice.
    func setPanel(pixelsWide w: Int, pixelsHigh h: Int, scale: Double,
                  panel: PanelAnnouncement? = nil, displayMaxFrameRate rate: Int? = nil,
                  limitsChanged: Bool = false) {
        let rate = rate.map { max(1, $0) } ?? displayMaxFrameRate
        guard w > 0, h > 0,
              w != devicePixelsWide || h != devicePixelsHigh || scale != deviceScale
                || panel != panelOverride || rate != displayMaxFrameRate || limitsChanged
        else { return }
        devicePixelsWide = w
        devicePixelsHigh = h
        deviceScale = scale
        panelOverride = panel
        displayMaxFrameRate = rate
        Log.info("panel changed -> \(w)x\(h) @\(scale)x \(rate) fps"
            + (panel.map { " (panel \($0))" } ?? ""))
        if let connection { sendHello(on: connection) }
    }

    /// Decode limits in the current orientation (PROTOCOL.md 6.5). Does not
    /// send: a rotation changes the limits and the panel together, so the
    /// caller passes the result to `setPanel`, which sends one consistent
    /// hello. Returns whether anything changed.
    @discardableResult
    func setDecodeLimits(maxEncodeWide wide: Int?, maxEncodeHigh high: Int?,
                         hevc: VideoCapability?) -> Bool {
        guard wide != maxEncodeWide || high != maxEncodeHigh || hevc != hevcCapability
        else { return false }
        maxEncodeWide = wide
        maxEncodeHigh = high
        hevcCapability = hevc
        return true
    }

    /// Hardware decode budget in encoded pixels per second, for silicon that
    /// cannot sustain its own panel at 60 fps. Re-sends hello if connected.
    func setDecodeBudget(maxPixelsPerSecond pixelsPerSecond: Int?) {
        let value = pixelsPerSecond.map { max(4, $0) }
        guard value != maxPixelsPerSecond else { return }
        maxPixelsPerSecond = value
        if let connection { sendHello(on: connection) }
    }

    /// Physical presentation ceiling, separate from decoder capability.
    func setDisplayMaxFrameRate(_ framesPerSecond: Int) {
        let value = max(1, framesPerSecond)
        guard value != displayMaxFrameRate else { return }
        displayMaxFrameRate = value
        if let connection { sendHello(on: connection) }
    }

    init(displayLayer: AVSampleBufferDisplayLayer, deviceKind: String,
         fallbackServiceName: String,
         maxEncodeWide: Int? = nil, maxEncodeHigh: Int? = nil,
         hevcCapability: VideoCapability? = nil) {
        self.displayLayer = displayLayer
        self.hevcCapability = hevcCapability
        self.deviceKind = deviceKind
        self.fallbackServiceName = fallbackServiceName
        self.maxEncodeWide = maxEncodeWide
        self.maxEncodeHigh = maxEncodeHigh
        displayLayer.videoGravity = .resizeAspect
    }

    func start(port: UInt16 = 9000) {
        self.port = port
        queue.async {
            self.startPathMonitor()
            self.startListener()
            self.armLivenessTimers()
        }
    }

    /// Leave receiver duty for good: announce "closing" to a live sender (so
    /// it ends the session instead of waiting for a wake), drop the
    /// connection and the listener, and silence the liveness timers. The Mac
    /// app calls this when the user leaves receiver mode or quits; the
    /// instance is discarded afterwards (start() re-arms if it isn't).
    func stop(completion: (() -> Void)? = nil) {
        queue.async {
            self.pingTimer?.cancel(); self.pingTimer = nil
            self.watchdogTimer?.cancel(); self.watchdogTimer = nil
            self.addrWatchTimer?.cancel(); self.addrWatchTimer = nil
            self.pathMonitor?.cancel(); self.pathMonitor = nil
            self.pendingConnections.forEach { $0.cancel() }
            self.pendingConnections.removeAll()
        }
        closeSession(announcing: WireMessage.closing, status: "Stopped",
                     completion: completion)
    }

    /// Recreate the listener if it isn't healthy — called when the app
    /// returns to the foreground (iOS may have torn it down while suspended,
    /// or enterSleep deliberately took it down on lock).
    func ensureListening() {
        queue.async {
            // A sleep/stop close still waiting for its goodbye send would
            // tear the fresh listener down right after: re-arm after it.
            if self.closing { self.rearmAfterClose = true; return }
            // A TCP-only restart in flight brings the listener back itself;
            // a full restart now would cut live UDP flows.
            guard !self.listenerHealthy, !self.readvertiseInFlight else { return }
            Log.info("listener not healthy — restarting")
            self.restartListener()
        }
    }

    // Set while the app lingers in the background with the session alive
    // (brief app switch): decoding is pointless and hardware decode sessions
    // fail off-screen, so frames are dropped before the sample stage.
    private var renderingPaused = false

    /// Pause/resume the video sink around a background linger. Resuming
    /// flushes the layer and asks the Mac for a keyframe so the picture
    /// re-syncs immediately (the Mac replays a static screen as IDR too).
    func setRenderingPaused(_ paused: Bool) {
        queue.async {
            guard paused != self.renderingPaused else { return }
            self.renderingPaused = paused
            Log.info(paused ? "rendering paused (backgrounded)" : "rendering resumed")
            // Audio follows video: this build claims no background audio mode,
            // so continuing to play while backgrounded is not available to us
            // anyway. Flushing on resume drops what buffered while hidden
            // rather than replaying it late against a fresh picture.
            if paused {
                self.audioPlayer.stop()
            } else {
                self.audioPlayer.flush()
                self.audioPlayer.start()
            }
            if !paused {
                self.displayLayer.flush()
                if self.connection?.state == .ready {
                    self.sendControl(["type": "kf"])
                }
            }
        }
    }

    /// The device locked — nobody can see the stream, so tell the Mac and go
    /// silent. Sends "sleeping" (the Mac drops its virtual display so the
    /// cursor isn't stranded on an invisible screen and arms a reconnect),
    /// then closes the connection AND the listener: while asleep we must not
    /// accept connections, or the Mac's wake retries would rebuild the
    /// display before anyone can see it. ensureListening() re-arms
    /// everything when the scene becomes active again.
    func enterSleep(completion: (() -> Void)? = nil) {
        closeSession(announcing: WireMessage.sleeping,
                     status: "Asleep — resumes on wake", completion: completion)
    }

    /// The app is being terminated (user swiped it away). Same close, but
    /// announced as "closing": quitting the app is deliberate, so the Mac
    /// ends the session without waiting around for a wake.
    func shutDown(completion: (() -> Void)? = nil) {
        closeSession(announcing: WireMessage.closing,
                     status: "Closed", completion: completion)
    }

    /// closeSession is waiting for its goodbye send (up to 1 s).
    private var closing = false
    /// ensureListening arrived during that wait.
    private var rearmAfterClose = false

    private func closeSession(announcing type: String, status: String,
                              completion: (() -> Void)?) {
        queue.async {
            self.closing = true
            self.rearmAfterClose = false
            var finished = false
            let finish = { [weak self] in
                guard let self, !finished else { return }
                finished = true
                self.connection?.cancel()
                self.connection = nil
                self.listening = false
                self.readvertiseToken &+= 1     // a pending swap must not restart
                self.readvertiseInFlight = false
                self.listener?.cancel()
                self.listener = nil
                self.listenerHealthy = false
                self.stopCursorListener()
                self.stopVideoListener()
                self.audioPlayer.stop()
                self.setConnected(false)
                self.setStatus(status)
                self.closing = false
                if self.rearmAfterClose {
                    // The app came back while the goodbye was in flight.
                    self.rearmAfterClose = false
                    Log.info("re-activated during close — listening again")
                    self.restartListener()
                }
                completion?()
            }
            guard let conn = self.connection, conn.state == .ready else {
                Log.info("closing session (\(type)) — no live connection")
                finish()
                return
            }
            Log.info("closing session — announcing \(type) to the Mac")
            self.sendControl(["type": type], on: conn) {
                self.queue.async { finish() }
            }
            // The send completion may never fire on a dying link — don't
            // let that keep us accepting connections after going dark.
            self.queue.asyncAfter(deadline: .now() + 1) { finish() }
        }
    }

    private func restartListener() {
        listener?.cancel()
        listener = nil
        listenerHealthy = false
        startListener()
    }

    /// The UDP cursor listener follows the TCP listener's lifecycle: created
    /// right after it, torn down with it. Losing it is never fatal; the
    /// sender falls back to TCP when hello carries no cursorPort.
    private func startCursorListener() {
        stopCursorListener()
        let params = NWParameters.udp
        params.allowLocalEndpointReuse = true
        params.includePeerToPeer = peerToPeerWanted
        params.serviceClass = .responsiveData
        let udp: NWListener
        do {
            udp = try NWListener(using: params, on: NWEndpoint.Port(rawValue: cursorPort)!)
        } catch {
            Log.info("cursor listener failed on udp :\(cursorPort): \(error) (cursor stays on TCP)")
            return
        }
        cursorListener = udp
        udp.newConnectionHandler = { [weak self] conn in
            guard let self, self.cursorListener === udp else { conn.cancel(); return }
            // A UDP "connection" is one remote host:port flow. The newest
            // one is the live sender (a rebuilt sender socket gets a fresh
            // ephemeral port) and starts its sequence over.
            self.cursorConnection?.cancel()
            self.cursorConnection = conn
            self.lastCursorSeq = 0
            conn.stateUpdateHandler = { [weak self] state in
                guard let self, self.cursorConnection === conn else { return }
                if case .failed(let error) = state {
                    Log.info("cursor channel failed: \(error)")
                    self.cursorConnection = nil
                }
            }
            conn.start(queue: self.queue)
            self.receiveCursorDatagrams(on: conn)
        }
        udp.stateUpdateHandler = { [weak self] state in
            guard let self, self.cursorListener === udp else { return }
            switch state {
            case .ready:
                self.cursorListenerReady = true
                Log.info("cursor listener ready on udp :\(self.cursorPort)")
                // hello may already be out without the port (the sender
                // connected before UDP bound); re-send so it can switch.
                if let connection, connection.state == .ready, !self.cursorPortAnnounced {
                    self.sendHello(on: connection)
                }
            case .failed(let error):
                Log.info("cursor listener failed: \(error) (cursor stays on TCP)")
                let wasAnnounced = self.cursorPortAnnounced
                self.stopCursorListener()
                // Withdraw the offer: a hello without cursorPort makes the
                // sender close its channel and return to TCP.
                if wasAnnounced, let connection = self.connection, connection.state == .ready {
                    self.sendHello(on: connection)
                }
            case .cancelled:
                self.cursorListenerReady = false
            default: break
            }
        }
        udp.start(queue: queue)
    }

    private func stopCursorListener() {
        cursorConnection?.cancel()
        cursorConnection = nil
        cursorListener?.cancel()
        cursorListener = nil
        cursorListenerReady = false
        cursorPortAnnounced = false
    }

    private func receiveCursorDatagrams(on conn: NWConnection) {
        conn.receiveMessage { [weak self] data, _, _, error in
            guard let self, self.cursorConnection === conn else { return }
            if let error {
                Log.info("cursor channel receive error: \(error)")
                return
            }
            if let data, !data.isEmpty { self.handleCursorDatagram(data) }
            self.receiveCursorDatagrams(on: conn)
        }
    }

    /// One datagram = one cursor JSON plus `s`, a per-flow sequence. UDP can
    /// reorder, and a stale position after a fresh one reads as jitter, so
    /// anything at or below the last seen sequence is dropped.
    private func handleCursorDatagram(_ data: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              obj["type"] as? String == "cursor",
              let seq = (obj["s"] as? NSNumber)?.uint64Value else { return }
        // Loss accounting only; the floor itself is enforced in applyCursor,
        // shared with TCP. Counts run slightly hot during the brief window
        // where the sender still mirrors to TCP (duplicates read as drops).
        guard seq > lastCursorSeq else { cursorLostThisWindow += 1; return }
        if lastCursorSeq == 0 {
            // First datagram of this flow: tell the sender the channel truly
            // delivers (UDP .ready proves only a local route — a firewalled
            // port would otherwise eat the cursor forever, PROTOCOL.md 6.3).
            Log.info("cursor channel: receiving datagrams")
            sendControl(["type": "cursorAck"])
        } else {
            cursorLostThisWindow += Int(seq - lastCursorSeq - 1)
        }
        applyCursor(obj)
    }

    // MARK: - AWDL only when there is no Wi-Fi network

    /// Measured 2026-12-08 (iPhone 11 Pro Max, router Wi-Fi): while this app
    /// advertised over AWDL, the radio kept leaving the router's channel and
    /// the worst 5% of frames took ~100 ms; without AWDL ~47 ms. So AWDL is
    /// used only when the device has no Wi-Fi network at all (train, phone
    /// hotspot off) — the case test C covers. Client-isolated café Wi-Fi is
    /// deliberately not handled (the owner uses the cable there; the extra
    /// machinery kept producing edge cases, dropped 2026-12-09).
    /// Listeners are recreated with a new choice only when no session can be
    /// cut. Queue-confined.
    private var peerToPeerWanted = true
    /// What the running listeners were created with.
    private var listenerPeerToPeer = true
    private var pathMonitor: NWPathMonitor?
    private var peerToPeerLoopGeneration = 0
    /// True while this receiver is meant to accept connections: set by
    /// startListener, cleared when closeSession takes the listeners down
    /// (sleep, stop). Nothing may bring a listener back while it's false —
    /// a locked device must not accept the Mac's wake retries.
    private var listening = false
    /// A TCP-only listener restart (after a listener failure under a
    /// session) waiting for the old listener's .cancelled.
    private var readvertiseToken = 0
    private var readvertiseInFlight = false
    /// When the current connection stopped being .ready (nil while ready).
    private var connectionNotReadySince: Date?
    /// A connection stuck non-ready this long (phone left the Wi-Fi) no
    /// longer counts as a session: nothing live is left to protect.
    private static let deadSessionAfter: TimeInterval = 5

    private func startPathMonitor() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            // Any Wi-Fi interface up, not just the primary route.
            let onWiFi = path.status == .satisfied
                && path.availableInterfaces.contains { $0.type == .wifi }
            let wanted = !onWiFi
            guard wanted != self.peerToPeerWanted else { return }
            self.peerToPeerWanted = wanted
            Log.info("AWDL \(wanted ? "on (no Wi-Fi network)" : "off (on a Wi-Fi network)")")
            self.applyPeerToPeerWhenIdle()
        }
        monitor.start(queue: queue)
        pathMonitor = monitor
        // One loop per start() retries a pending change until no session can
        // be cut; stop() ends it (pathMonitor == nil), a later start()
        // supersedes a leftover by generation.
        peerToPeerLoopGeneration &+= 1
        let generation = peerToPeerLoopGeneration
        let q = queue   // captured alone: the loop must not keep self alive
        func tick() {
            q.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self, self.pathMonitor != nil,
                      self.peerToPeerLoopGeneration == generation else { return }
                self.applyPeerToPeerWhenIdle()
                tick()
            }
        }
        tick()
    }

    private var sessionLive: Bool {
        guard let conn = connection else { return false }
        return conn.state == .ready
    }

    /// A session exists, even if momentarily .waiting/.preparing (Wi-Fi
    /// roam): its UDP flows must survive — unless it has been non-ready for
    /// `deadSessionAfter` (the network it rode is gone).
    private var hasSession: Bool {
        guard let conn = connection else { return false }
        if case .cancelled = conn.state { return false }
        if Self.isFailed(conn.state) { return false }
        if conn.state == .ready { connectionNotReadySince = nil; return true }
        let since = connectionNotReadySince ?? Date()
        connectionNotReadySince = since
        return Date().timeIntervalSince(since) < Self.deadSessionAfter
    }

    /// Recreate the listeners with the new AWDL choice once nothing can be
    /// cut (no session, no handshake in progress); the 1 s loop retries.
    private func applyPeerToPeerWhenIdle() {
        guard pathMonitor != nil, listening, !readvertiseInFlight,
              listenerPeerToPeer != peerToPeerWanted,
              !hasSession, pendingConnections.isEmpty else { return }
        restartListener()
    }

    /// Replace only the TCP listener, once the old one has let go of the
    /// port (starting at once fails with EADDRINUSE, seen 2026-12-09).
    private func readvertiseTCPListener() {
        guard listening, !readvertiseInFlight else { return }
        let old = listener
        listener = nil
        listenerHealthy = false
        guard let old else { startListener(udpToo: false); return }
        readvertiseInFlight = true
        readvertiseToken &+= 1
        let token = readvertiseToken
        old.stateUpdateHandler = { [weak self] state in
            guard let self, case .cancelled = state, token == self.readvertiseToken else { return }
            self.readvertiseInFlight = false
            // Closed/asleep meanwhile, or someone else already restarted.
            guard self.listening, self.listener == nil else { return }
            self.startListener(udpToo: false)
        }
        old.cancel()
    }

    // MARK: - UDP video channel

    private func startVideoListener() {
        stopVideoListener()
        let params = NWParameters.udp
        params.allowLocalEndpointReuse = true
        params.includePeerToPeer = peerToPeerWanted   // AWDL: works with no shared Wi-Fi network
        params.serviceClass = .interactiveVideo
        let udp: NWListener
        do {
            udp = try NWListener(using: params, on: NWEndpoint.Port(rawValue: videoPort)!)
        } catch {
            Log.info("video listener failed on udp :\(videoPort): \(error) (video stays on TCP)")
            return
        }
        videoListener = udp
        udp.newConnectionHandler = { [weak self] conn in
            guard let self, self.videoListener === udp else { conn.cancel(); return }
            // Newest flow = the live sender (a rebuilt sender socket gets a
            // fresh ephemeral port and restarts its frame ids).
            self.closeVideoFlow()
            self.videoConnection = conn
            self.lastVideoDatagramAt = Date()   // the idle check starts from now
            conn.stateUpdateHandler = { [weak self] state in
                guard let self, self.videoConnection === conn else { return }
                if case .failed(let error) = state {
                    Log.info("video channel failed: \(error)")
                    self.closeVideoFlow()
                }
            }
            conn.start(queue: self.queue)
            self.receiveVideoDatagrams(on: conn)
            self.startVideoTick()
        }
        udp.stateUpdateHandler = { [weak self] state in
            guard let self, self.videoListener === udp else { return }
            switch state {
            case .ready:
                self.videoListenerReady = true
                Log.info("video listener ready on udp :\(self.videoPort)")
                if let connection = self.connection, connection.state == .ready, !self.videoPortAnnounced {
                    self.sendHello(on: connection)
                }
            case .failed(let error):
                Log.info("video listener failed: \(error) (video stays on TCP)")
                let wasAnnounced = self.videoPortAnnounced
                self.stopVideoListener()
                if wasAnnounced, let connection = self.connection, connection.state == .ready {
                    self.sendHello(on: connection)
                }
            case .cancelled:
                self.videoListenerReady = false
            default: break
            }
        }
        udp.start(queue: queue)
    }

    private func stopVideoListener() {
        closeVideoFlow()
        videoListener?.cancel()
        videoListener = nil
        videoListenerReady = false
        videoPortAnnounced = false
    }

    private func closeVideoFlow() {
        videoConnection?.cancel()
        videoConnection = nil
        videoTickTimer?.cancel()
        videoTickTimer = nil
        lastAckedProbeNonce = nil
        videoOverUDP = false
        reassembler.reset()
    }

    private func startVideoTick() {
        videoTickTimer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + .milliseconds(4), repeating: .milliseconds(4), leeway: .milliseconds(1))
        t.setEventHandler { [weak self] in
            guard let self, let conn = self.videoConnection else { return }
            // The sender heartbeats every 100 ms while it streams over UDP.
            // Silence = it closed its flow (fallback, probe timeout): stop
            // ticking (battery) and stop asking for keyframes.
            if Date().timeIntervalSince(self.lastVideoDatagramAt) > 2 {
                Log.info("video channel idle for 2s — closing the UDP flow")
                self.closeVideoFlow()
                return
            }
            let (nacks, needKeyframe) = self.reassembler.tick(now: ProcessInfo.processInfo.systemUptime)
            if !nacks.isEmpty {
                conn.batch {
                    for n in nacks { conn.send(content: n, completion: .idempotent) }
                }
            }
            if needKeyframe { self.requestKeyframeFast() }
        }
        videoTickTimer = t
        t.resume()
    }

    /// Loss recovery cannot wait for the 1 s limit of requestKeyframeIfNeeded:
    /// until the keyframe lands the picture is frozen.
    private func requestKeyframeFast() {
        guard Date().timeIntervalSince(lastFastKeyframeRequest) > 0.25 else { return }
        lastFastKeyframeRequest = Date()
        Log.info("requesting keyframe (UDP frame lost)")
        sendControl(["type": "kf"])
    }

    private func receiveVideoDatagrams(on conn: NWConnection) {
        conn.receiveMessage { [weak self] data, _, _, error in
            guard let self, self.videoConnection === conn else { return }
            if let error {
                Log.info("video channel receive error: \(error)")
                return
            }
            if let data, !data.isEmpty { self.handleVideoDatagram(data) }
            self.receiveVideoDatagrams(on: conn)
        }
    }

    private func handleVideoDatagram(_ data: Data) {
        lastDataReceived = Date()
        lastVideoDatagramAt = Date()
        bytesThisWindow += data.count
        if let (h, _) = UDPVideoWire.parseVideo(data) {
            if h.flags.contains(.probe) {
                // UDP .ready on the sender proves only a local route; this ack
                // over TCP proves datagrams of THIS flow arrive (the nonce
                // ties the ack to the probe, so a late ack can't confirm a
                // newer flow).
                if lastAckedProbeNonce != h.frameId {
                    lastAckedProbeNonce = h.frameId
                    Log.info("video channel: receiving datagrams")
                    sendControl(["type": "videoAck", "nonce": Int(h.frameId)])
                }
                return
            }
            if h.flags.contains(.heartbeat) {
                reassembler.noteHeartbeat(lastFrameId: h.frameId, now: ProcessInfo.processInfo.systemUptime)
                videoConnection?.send(content: UDPVideoWire.report(), completion: .idempotent)
                return
            }
        }
        for frame in reassembler.ingest(data, now: ProcessInfo.processInfo.systemUptime) {
            lastUDPFrameAt = Date()
            if UDPVideoWire.isKeyframe(frame), !videoOverUDP {
                videoOverUDP = true
                Log.info("video now follows the UDP path")
            }
            if videoOverUDP {
                handleAnnexB(frame)
            } else {
                // A UDP frame we can't use (decoder follows TCP): ask for a
                // keyframe so the paths line up again instead of freezing.
                requestKeyframeFast()
            }
        }
    }

    /// Every TCP payload passes here: control JSON always goes through;
    /// video only while the decoder follows the TCP path (see videoOverUDP).
    private func handleTCPPayload(_ data: Data) {
        if videoOverUDP, data.contains(0x00) {
            // While UDP frames keep coming, any TCP video is backlog from
            // before the switch — even a keyframe (following it would drop
            // the live UDP chain). Only a quiet UDP path means the sender
            // really fell back to TCP.
            guard Date().timeIntervalSince(lastUDPFrameAt) > 0.3 else { return }
            guard UDPVideoWire.isKeyframe(data) else {
                requestKeyframeFast()   // fell back mid-GOP: get a TCP keyframe
                return
            }
            videoOverUDP = false
            Log.info("video back on the TCP path (sender fell back)")
        }
        handleAnnexB(data)
    }

    private func startListener(udpToo: Bool = true) {
        listening = true
        listenerPeerToPeer = peerToPeerWanted
        do {
            // noDelay matters most in THIS direction: touch events are tiny
            // packets, and Nagle would hold each one until the previous is
            // ACKed — batched, late drags read as input lag.
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            let params = NWParameters(tls: nil, tcp: tcp)
            params.allowLocalEndpointReuse = true
            params.serviceClass = .interactiveVideo
            // AWDL (Apple extra screen app fork): advertise and accept over the
            // peer-to-peer link too, so the Mac finds this device with no
            // shared Wi-Fi network (café, train) — the link AirDrop uses.
            params.includePeerToPeer = peerToPeerWanted
            listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
        } catch {
            setStatus("Listener failed: \(error.localizedDescription)")
            return
        }
        // Advertise on the local network so the Mac can discover us for WiFi
        // mode (USB/usbmux connects straight to the port and ignores this).
        listener?.service = advertisedService
        listener?.newConnectionHandler = { [weak self] conn in
            guard let self else { return }
            Log.info("new connection from \(String(describing: conn.endpoint))")
            // usbmux-forwarded (cable) connections arrive from loopback;
            // anything else came over the network.
            let peer = String(describing: conn.endpoint)
            self.transport = (peer.hasPrefix("127.0.0.1") || peer.hasPrefix("::1")
                              || peer.hasPrefix("localhost")) ? "USB" : "WiFi"
            // A Bonjour dial races IPv6 and IPv4 and both handshakes can
            // complete; the sender cancels its loser within milliseconds.
            // Adopting every newcomer at once evicted the winner for a
            // connection that was already dying (seen in the field as a
            // reset-by-peer storm). With a connection in hand, a newcomer
            // has to stay alive for a moment before it replaces it.
            // A closed socket still reads as .ready until a receive hits
            // EOF, so the proof is bytes: greet the newcomer and adopt it
            // the moment it streams something back; a socket that closes
            // or errors first is discarded and the session stays put.
            if let current = self.connection, current.state != .cancelled,
               !Self.isFailed(current.state) {
                self.pendingConnections.append(conn)
                conn.stateUpdateHandler = { [weak self] state in
                    guard let self, case .ready = state else { return }
                    // This socket has not won the session yet. Keep cursor UDP
                    // out of its provisional hello: otherwise its flow could
                    // arrive before adopt(), then be indistinguishable from
                    // the old session's flow that adopt must retire.
                    self.sendHello(on: conn, includeCursorPort: false)
                    conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 18) {
                        [weak self] data, _, isComplete, error in
                        guard let self else { return }
                        // Only a still-tracked candidate may adopt: adoption
                        // of a rival and stop() both clear the list, so a
                        // late callback can't evict a session or resurrect a
                        // stopped receiver.
                        guard self.pendingConnections.contains(where: { $0 === conn }) else {
                            conn.cancel()
                            return
                        }
                        self.pendingConnections.removeAll { $0 === conn }
                        if let data, !data.isEmpty {
                            self.adopt(conn, greeted: true, initialData: data)
                        } else {
                            Log.info("ignored a twin connection that closed at once"
                                     + (error.map { " (\($0))" } ?? ""))
                            conn.cancel()
                        }
                        _ = isComplete
                    }
                }
                conn.start(queue: self.queue)
            } else {
                self.adopt(conn)
            }
        }
        let created = listener
        listener?.stateUpdateHandler = { [weak self, weak created] state in
            guard let self, let created, self.listener === created else { return }
            switch state {
            case .ready:
                self.listenerHealthy = true
                if !self.sessionLive { self.setStatus("Ready to connect") }
            case .failed(let error):
                Log.info("listener failed: \(error) — restarting in 1s")
                self.listenerHealthy = false
                if !self.sessionLive { self.setStatus("Listener failed — restarting…") }
                self.queue.asyncAfter(deadline: .now() + 1) { [weak self, weak created] in
                    // Only if this failed listener is still the current one:
                    // a replacement that came up meanwhile must be left alone.
                    guard let self, let created, self.listener === created, self.listening else { return }
                    // Under a session only the TCP listener: the UDP
                    // listeners own the live cursor/video flows.
                    if self.hasSession {
                        self.readvertiseTCPListener()   // cancels, then restarts
                    } else {
                        self.restartListener()
                    }
                }
            case .cancelled:
                self.listenerHealthy = false
            default: break
            }
        }
        listener?.start(queue: queue)
        guard udpToo else { return }
        startCursorListener()
        startVideoListener()
    }

    /// Make `conn` the session: replace any existing connection and reset
    /// decoder state. `greeted` marks a newcomer that got a provisional hello
    /// without the cursor port while it proved itself (see the listener), with
    /// the bytes it sent back in `initialData`. Once adopted, the full hello
    /// opens a cursor flow that unambiguously belongs to this session.
    private func adopt(_ conn: NWConnection, greeted: Bool = false, initialData: Data? = nil) {
        if greeted { Log.info("newcomer proved itself — adopting it as the session") }
        connection?.cancel()
        connection = conn
        // The race is decided: rival candidates die here.
        for pending in pendingConnections where pending !== conn { pending.cancel() }
        pendingConnections.removeAll()
        // UDP cursor flows are scoped to the TCP session that negotiated
        // them. Retire the old flow before rewinding the sequence floor so an
        // in-flight datagram from the previous sender cannot establish a high
        // floor on this fresh session. The listener remains up for the new
        // sender to open its own flow after hello.
        cursorConnection?.cancel()
        cursorConnection = nil
        resetStreamState()
        lastCursorSeq = 0   // the sender restarts its cursor sequence per session
        cursorPortAnnounced = false
        // Same for the UDP video flow: the new sender opens its own.
        closeVideoFlow()
        videoPortAnnounced = false
        // Assume legacy framing until this session's sender identifies itself;
        // a new session may be a different, older Mac than the last one.
        senderSpeaksTaggedFrames = false
        loggedUnknownFrameType = false
        loggedAudioFormat = false
        loggedAudioMalformed = false
        audioPacketsThisWindow = 0
        audioBytesThisWindow = 0
        // Any audio still buffered belongs to the previous sender; playing it
        // would be an audible blip of the old session over the new one. A new
        // peer also gets a fresh buffer target — it may be on a different
        // network than the one the last target was grown for.
        audioPlayer.startNewSession()
        // Hide the previous sender's cursor: replayed into a fresh video view
        // it would ghost over a new sender that never sends one (mirror mode
        // hides no local cursor and streams no sprite).
        DispatchQueue.main.async {
            self.cursorState = (0.5, 0.5, false)
            self.cursorSprite = nil
            self.onCursor?(0.5, 0.5, false)
        }
        let onReady: () -> Void = { [weak self] in
            guard let self else { return }
            self.lastDataReceived = Date()
            // Non-loopback is WiFi only if the path says so: a Mac receiver on
            // a Thunderbolt Bridge or USB-C peer link is a cable too.
            if self.transport != "USB", let path = conn.currentPath {
                self.transport = path.usesInterfaceType(.wifi) ? "WiFi" : "Cable"
            }
            self.setConnected(true)
            self.sendHello(on: conn)
        }
        conn.stateUpdateHandler = { [weak self] state in
            guard let self, conn === self.connection else { return }   // replaced: stay quiet
            switch state {
            case .ready: onReady()
            case .failed, .cancelled: self.setConnected(false)
            default: break
            }
        }
        if conn.state == .ready {
            onReady()   // already up: the handler will not fire again
        } else {
            conn.start(queue: queue)
        }
        if let initialData, !initialData.isEmpty {
            bytesThisWindow += initialData.count
            buffer.append(initialData)
            drainFrames()
        }
        receive(on: conn)
    }

    private static func isFailed(_ state: NWConnection.State) -> Bool {
        if case .failed = state { return true }
        return false
    }

    // MARK: - Liveness (ping + watchdog)

    /// Arm (or re-arm) the ping and watchdog timers on the receiver queue.
    private func armLivenessTimers() {
        pingTimer?.cancel()
        let ping = DispatchSource.makeTimerSource(queue: queue)
        ping.schedule(deadline: .now() + 2.0, repeating: 2.0)
        ping.setEventHandler { [weak self] in
            guard let self, self.connection?.state == .ready else { return }
            self.sendControl(["type": "ping", "t": self.nowMs])
        }
        ping.resume()
        pingTimer = ping

        addrWatchTimer?.cancel()
        if advertisesAddresses {
            let addrWatch = DispatchSource.makeTimerSource(queue: queue)
            addrWatch.schedule(deadline: .now() + 5.0, repeating: 5.0)
            addrWatch.setEventHandler { [weak self] in
                guard let self, let conn = self.connection, conn.state == .ready else { return }
                let now = Self.reachableAddresses()
                guard now != self.lastAdvertisedAddrs else { return }
                // A cable was plugged (or pulled) mid-session: tell the sender,
                // it re-probes on the fresh list (PROTOCOL.md 6.4).
                Log.info("reachable addresses changed — re-sending hello")
                self.sendHello(on: conn)
            }
            addrWatch.resume()
            addrWatchTimer = addrWatch
        }

        watchdogTimer?.cancel()
        let watchdog = DispatchSource.makeTimerSource(queue: queue)
        watchdog.schedule(deadline: .now() + 2.0, repeating: 2.0)
        watchdog.setEventHandler { [weak self] in
            guard let self, let conn = self.connection, conn.state == .ready,
                  Date().timeIntervalSince(self.lastDataReceived) > 5 else { return }
            Log.info("watchdog: nothing from the Mac for >5s — dropping connection")
            conn.cancel()
            self.connection = nil
            self.setConnected(false)
        }
        watchdog.resume()
        watchdogTimer = watchdog
    }

    /// JSON on the video channel (pong, ping liveness) — payloads starting '{'.
    private func handleVideoChannelJSON(_ data: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else { return }
        switch type {
        case "pong":
            guard let t1 = obj["t"] as? Double, let mt = obj["mt"] as? Double else { return }
            let t2 = nowMs
            let rtt = t2 - t1
            guard rtt >= 0, rtt < 2000 else { return }
            let offset = mt - (t1 + t2) / 2
            offsetSamples.append((rtt, offset))
            if offsetSamples.count > 15 { offsetSamples.removeFirst() }
            if let best = offsetSamples.min(by: { $0.rtt < $1.rtt }) {
                clockOffsetMs = best.offset
            }
            lastRttMs = rtt
        case "ping":
            // The Mac piggybacks its send-side health on liveness pings.
            if let enc = obj["encDrops"] as? Int {
                macEncDrops = enc
            } else if let drops = obj["drops"] as? Int {
                macEncDrops = drops
            }
            if let net = obj["netDrops"] as? Int {
                macNetDrops = net
            }
            macDrops = macEncDrops + macNetDrops
            macPending = obj["pending"] as? Int ?? macPending
            macInputP50 = obj["inp50"] as? Double ?? macInputP50
            macInputP95 = obj["inp95"] as? Double ?? macInputP95
            macCapFps = obj["capFps"] as? Int ?? macCapFps
        case "cursor":
            applyCursor(obj)
        case "cursorImg":
            guard let b64 = obj["png"] as? String,
                  let png = Data(base64Encoded: b64),
                  let source = CGImageSourceCreateWithData(png as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  let nw = obj["nw"] as? Double, let nh = obj["nh"] as? Double else { return }
            let anchor = CGPoint(x: obj["ax"] as? Double ?? 0, y: obj["ay"] as? Double ?? 0)
            let normSize = CGSize(width: nw, height: nh)
            DispatchQueue.main.async {
                self.cursorSprite = (image, anchor, normSize)
                self.onCursorImage?(image, anchor, normSize)
            }
        case WireMessage.welcome:
            // The Mac identified itself (issue #132). If it speaks a protocol
            // older than we support, it's the Mac that needs updating — and an
            // old Mac can't diagnose that itself, so we surface it here.
            let macPV = obj["pv"] as? Int ?? WireProtocol.assumedWhenAbsent
            DispatchQueue.main.async {
                self.macProtocolVersion = macPV
            }
            // This message itself arrived untagged — the sender could not know
            // what we speak until it read our `hello`. Every frame after it may
            // be tagged, so the switch happens here, on the connection's queue,
            // before the next frame is drained.
            let tagged = macPV >= WireProtocol.taggedFrameVersion
            if tagged != senderSpeaksTaggedFrames {
                senderSpeaksTaggedFrames = tagged
                Log.info("framing: \(tagged ? "tagged" : "legacy") (sender pv \(macPV))")
            }
            if macPV < WireProtocol.minSupportedPeer {
                let msg = "OpenDisplay on the connecting computer is too old for this \(deviceKind) app. Update it there to reconnect."
                DispatchQueue.main.async { self.peerSignal = .updateMac(message: msg) }
            }
        case WireMessage.streamConfig:
            // H.264 remains implicit for old senders. New senders announce the
            // codec before the first binary frame.
            let codec = (obj["codec"] as? String)?.lowercased() ?? "h264"
            guard codec == "h264" || (codec == "hevc" && hevcCapability != nil) else {
                Log.info("unsupported stream codec selected: \(codec)")
                return
            }
            if streamCodec != codec {
                streamCodec = codec
                vps = nil
                sps = nil
                pps = nil
                formatDesc = nil
                displayLayer.flushAndRemoveImage()
            }
            let width = obj["width"] as? Int ?? 0
            let height = obj["height"] as? Int ?? 0
            let fps = obj["framesPerSecond"] as? Int ?? 0
            Log.info("stream configuration: \(codec.uppercased()) \(width)x\(height) @\(fps)fps")
        case WireMessage.power:
            let action = (obj["action"] as? String).flatMap(PowerAction.init(rawValue:))
            guard let action, powerActions.contains(action),
                  let conn = connection, acceptsPowerActions(on: conn) else {
                Log.info("ignored power \(obj["action"] ?? "?"): not offered on this session")
                return
            }
            Log.info("power \(action.rawValue) requested by the sender")
            DispatchQueue.main.async { self.onPowerAction?(action) }
        case WireMessage.updateRequired:
            // The Mac refuses this pairing until we update from the App Store.
            let message = obj["message"] as? String
                ?? "Update OpenDisplay from the App Store to keep using your second display."
            let store = (obj["store"] as? String).flatMap { URL(string: $0) } ?? AppStore.updateURL
            DispatchQueue.main.async { self.peerSignal = .updateReceiver(message: message, storeURL: store) }
        default:
            break
        }
    }

    /// Shared by the TCP control path and the UDP side channel so both feed
    /// the same cursorState buffering and onCursor callback. The sequence
    /// floor lives here so the two paths can't reorder each other: around a
    /// channel switch a TCP frame queued behind video would otherwise land
    /// after (and override) a newer UDP position. Old senders put no `s` on
    /// TCP frames; those apply unconditionally, as before.
    private func applyCursor(_ obj: [String: Any]) {
        if let seq = (obj["s"] as? NSNumber)?.uint64Value {
            guard seq > lastCursorSeq else { return }
            lastCursorSeq = seq
        }
        let visible = (obj["v"] as? Int ?? 0) == 1
        let x = obj["x"] as? Double ?? 0
        let y = obj["y"] as? Double ?? 0
        cursorUpdatesThisWindow += 1
        DispatchQueue.main.async {
            self.cursorState = (x, y, visible)
            self.onCursor?(x, y, visible)
        }
    }

    private func resetStreamState() {
        statsReportCounter = 0
        reportFrames = 0; reportElapsed = 0; reportStalls = 0
        reportUDPLost = 0; reportUDPNacks = 0
        buffer.removeAll(keepingCapacity: true)
        formatDesc = nil
        streamCodec = "h264"
        vps = nil
        sps = nil
        pps = nil
        lastFrameAt = nil
        frameIntervals.removeAll()
        decodeFlushes = 0
        // The normal AVSampleBufferDisplayLayer path must never inherit the
        // previous session's last frame. The cursor is a separate channel, so
        // retaining that image can otherwise look like a live desktop even
        // when video setup failed.
        displayLayer.flushAndRemoveImage()
        if let session = decompressionSession {
            VTDecompressionSessionInvalidate(session)
            decompressionSession = nil
        }
        decodeWindow.removeAll(keepingCapacity: true)
        photonWindow.removeAll(keepingCapacity: true)
    }

    // MARK: - Control messages (phone -> Mac)

    private func sendHello(on conn: NWConnection, includeCursorPort: Bool = true) {
        var hello: [String: Any] = [
            "type": "hello",
            "pixelsWide": devicePixelsWide,
            "pixelsHigh": devicePixelsHigh,
            "scale": deviceScale,
            "device": deviceKind,
            "id": Self.installID,
            "pv": WireProtocol.version,   // issue #132 — absent on old receivers
            "displayMaxFrameRate": displayMaxFrameRate,
        ]
        let panel = panelOverride ?? PanelAnnouncement(
            pixelsWide: devicePixelsWide, pixelsHigh: devicePixelsHigh, scale: deviceScale)
        hello["panel"] = panel.json
        // Additive joint capability. The legacy rectangle below stays on the
        // wire while independently updated senders remain in the field.
        var h264: [String: Any] = ["codec": "h264", "maxFrameRate": 60]
        if let maxEncodeWide, let maxEncodeHigh {
            h264["maxWidth"] = maxEncodeWide
            h264["maxHeight"] = maxEncodeHigh
        }
        if let maxPixelsPerSecond { h264["maxPixelsPerSecond"] = maxPixelsPerSecond }
        var videoCaps = [h264]
        if let hevc = hevcCapability {
            var entry: [String: Any] = ["codec": "hevc"]
            if let v = hevc.maxWidth { entry["maxWidth"] = v }
            if let v = hevc.maxHeight { entry["maxHeight"] = v }
            if let v = hevc.maxFrameRate { entry["maxFrameRate"] = v }
            // The decode budget describes the device's decoder, not a codec.
            if let v = hevc.maxPixelsPerSecond ?? maxPixelsPerSecond { entry["maxPixelsPerSecond"] = v }
            videoCaps.append(entry)
        }
        hello["videoCaps"] = videoCaps
        // Additive capability: only offered while the UDP listener is bound,
        // so a sender never dials a port nobody answers on.
        let announcesCursorPort = includeCursorPort && cursorListenerReady
        if announcesCursorPort { hello["cursorPort"] = Int(cursorPort) }
        let announcesVideoPort = includeCursorPort && videoListenerReady
        if announcesVideoPort { hello["videoPort"] = Int(videoPort) }
        // Additive: decode ceiling (PROTOCOL.md 6.5) — ask for the full
        // desktop but a stream no larger than this machine can decode.
        if let maxEncodeWide, let maxEncodeHigh {
            hello["maxEncodeWide"] = maxEncodeWide
            hello["maxEncodeHigh"] = maxEncodeHigh
        }
        // Additive: the addresses this receiver can be reached on, so the
        // sender can probe for a better (cabled) path and migrate a WiFi
        // session onto it — mDNS resolution under an interface-restricted
        // dial stalls, a literal address does not (PROTOCOL.md 6.4).
        // Mac receivers only: a cabled phone reaches the sender over
        // usbmuxd, and advertising a phone's WiFi fe80 would invite a
        // false "upgrade" onto a bridged-LAN path that still crosses the
        // phone's radio — and then have the session classified as a cable
        // whose loss must end it instead of reconnecting.
        if acceptsPowerActions(on: conn) { hello["power"] = powerActions.map(\.rawValue) }
        let addrs = advertisesAddresses ? Self.reachableAddresses() : []
        if !addrs.isEmpty { hello["addrs"] = addrs }
        lastAdvertisedAddrs = addrs
        // A provisional hello goes to a candidate while the old connection is
        // still active; it must not change bookkeeping for that live session.
        if connection === conn {
            cursorPortAnnounced = announcesCursorPort
            videoPortAnnounced = announcesVideoPort
        }
        sendControl(hello, on: conn)
        let power = hello["power"] as? [String] ?? []
        Log.info("hello sent\(announcesCursorPort ? " (cursorPort \(cursorPort))" : "")"
                 + (power.isEmpty ? "" : " power \(power.joined(separator: ","))"))
    }

    /// The power gate (PROTOCOL.md 6.6): the session rides the direct
    /// cable, judged from this side of the connection. A session that falls
    /// back to WiFi is a new connection with a fresh hello, so the offer
    /// follows the live path.
    private func acceptsPowerActions(on conn: NWConnection) -> Bool {
        !powerActions.isEmpty && DirectCable.carries(conn)
    }

    /// Every IP address of an up, non-loopback interface, for hello.addrs.
    /// Link-local IPv6 is sent bare (no scope): the zone id only means
    /// something on the machine holding the interface, so the sender scopes
    /// it to each of its own candidate interfaces when probing. Virtual and
    /// peer-to-peer interfaces (awdl/llw/utun) never carry this traffic and
    /// are skipped.
    private static func reachableAddresses() -> [String] {
        var result: [String] = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return result }
        defer { freeifaddrs(list) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = ptr.pointee
            let flags = Int32(ifa.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0,
                  let sa = ifa.ifa_addr else { continue }
            let name = String(cString: ifa.ifa_name)
            // anpi* is Apple's internal peripheral/debug interface: TCP
            // handshakes complete over it but it cannot carry the stream —
            // a session migrated onto it stalls within seconds (field log
            // 18:59). The user-facing USB-C host-to-host link is a plain en.
            if name.hasPrefix("awdl") || name.hasPrefix("llw") || name.hasPrefix("utun")
                || name.hasPrefix("pdp_ip") || name.hasPrefix("anpi") { continue }
            let family = sa.pointee.sa_family
            guard family == UInt8(AF_INET) || family == UInt8(AF_INET6) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let len = family == UInt8(AF_INET)
                ? socklen_t(MemoryLayout<sockaddr_in>.size)
                : socklen_t(MemoryLayout<sockaddr_in6>.size)
            guard getnameinfo(sa, len, &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            var addr = String(cString: host)
            // getnameinfo appends %scope to link-local IPv6 — strip it, the
            // receiver-side zone id is meaningless to the sender.
            if let percent = addr.firstIndex(of: "%") { addr = String(addr[..<percent]) }
            if !result.contains(addr) { result.append(addr) }
            if result.count >= 12 { break }
        }
        return result
    }

    /// Touch events: x/y normalized [0,1] in video space, origin top-left.
    /// Stamped in *Mac* clock time (our clock + sync offset) so the Mac can
    /// measure touch→injection latency without doing its own clock sync.
    func sendTouch(phase: String, x: Double, y: Double) {
        var msg: [String: Any] = ["type": "touch", "phase": phase, "x": x, "y": y]
        if let offset = clockOffsetMs { msg["t"] = nowMs + offset }
        sendControl(msg)
    }

    /// Two-finger scroll: dx/dy in video pixels (natural-scrolling sign).
    func sendScroll(dx: Double, dy: Double) {
        sendControl(["type": "scroll", "dx": dx, "dy": dy])
    }

    /// Apple Pencil stroke/hover. azimuth and altitude are radians.
    /// rotation is always 0 until Apple Pencil Pro barrel roll is wired up.
    func sendPencil(phase: String, x: Double, y: Double,
                    pressure: Double, azimuth: Double, altitude: Double) {
        var msg: [String: Any] = [
            "type": "pencil",
            "phase": phase,
            "x": x, "y": y,
            "pressure": pressure,
            "azimuth": azimuth,
            "altitude": altitude,
            "rotation": 0,   // TODO: UIKit rollAngle once Pencil Pro is available
        ]
        if let offset = clockOffsetMs { msg["t"] = nowMs + offset }
        sendControl(msg)
    }

    func sendProximity(entering: Bool, x: Double, y: Double) {
        sendControl(["type": "proximity", "entering": entering, "x": x, "y": y])
    }

    private func sendControl(_ message: [String: Any], on conn: NWConnection? = nil,
                             completion: (() -> Void)? = nil) {
        guard let conn = conn ?? connection,
              let payload = try? JSONSerialization.data(withJSONObject: message) else {
            completion?()
            return
        }
        // Deliberately untagged, at every protocol version: receiver-to-sender
        // frames are all JSON control messages (PROTOCOL.md 4 — "the sender
        // needs no demux"), so there is nothing for a type byte to
        // disambiguate. Tagging this direction would be a wire change with no
        // reader, and would break every sender below pv 4.
        let frame = FrameCodec.encode(payload, type: .json, tagged: false)
        conn.send(content: frame, completion: .contentProcessed { error in
            if let error { Log.info("control send error: \(error)") }
            completion?()
        })
    }

    // MARK: - Socket read + length-prefixed deframing

    private func receive(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 18) {
            [weak self] data, _, isComplete, error in
            // A replaced connection's last callback must not touch the
            // session (its EOF used to flip `connected` off for the new one).
            guard let self, conn === self.connection else { return }
            if let data, !data.isEmpty {
                self.lastDataReceived = Date()
                self.bytesThisWindow += data.count
                self.buffer.append(data)
                self.drainFrames()
            }
            if let error {
                Log.info("receive error: \(error)")
                return
            }
            if isComplete {
                Log.info("peer closed connection")
                self.setConnected(false)
                return
            }
            self.receive(on: conn)
        }
    }

    private func drainFrames() {
        // Cursor-based drain so we only compact the buffer once per batch.
        var cursor = buffer.startIndex
        while buffer.distance(from: cursor, to: buffer.endIndex) >= 4 {
            let len = buffer[cursor..<buffer.index(cursor, offsetBy: 4)]
                .withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self))) }
            guard buffer.distance(from: cursor, to: buffer.endIndex) >= 4 + len else { break }
            let start = buffer.index(cursor, offsetBy: 4)
            let end = buffer.index(start, offsetBy: len)
            route(body: Data(buffer[start..<end]))
            cursor = end
        }
        buffer.removeSubrange(buffer.startIndex..<cursor)
    }

    /// Send one deframed body to whatever handles its kind.
    ///
    /// How the kind is determined depends on the sender: a protocol-4 sender
    /// tags it explicitly, an older one leaves it to be inferred. Which of the
    /// two applies is `senderSpeaksTaggedFrames`, latched from `welcome` — it
    /// is never guessed from the bytes, because the whole reason for the tag
    /// is that guessing stops working once audio shares the wire.
    private func route(body: Data) {
        guard let frame = FrameCodec.decode(body: body, tagged: senderSpeaksTaggedFrames) else {
            Log.info("dropping malformed empty tagged frame")
            return
        }
        switch frame.type {
        case .json:
            handleVideoChannelJSON(frame.payload)
        case .video:
            // Fork: TCP video passes the UDP-path gate first (handleTCPPayload).
            handleTCPPayload(frame.payload)
        case .audio:
            handleAudioPacket(frame.payload)
        case nil:
            // A type this build does not know: skip it. This is what makes a
            // future frame type additive rather than a breaking change.
            if !loggedUnknownFrameType {
                loggedUnknownFrameType = true
                Log.info("ignoring frame of unknown type (sender speaks a newer protocol)")
            }
        }
    }

    // MARK: - Audio

    /// Parse an audio packet and account for it.
    ///
    /// Phase 2 verifies the whole path — capture, encode, frame, deframe,
    /// parse — with nothing audible to get wrong; phase 3 adds the decoder and
    /// playback. Counting packets and logging the format once is what makes
    /// the path observable in the meantime.
    private func handleAudioPacket(_ data: Data) {
        guard let packet = AudioPacket.decode(data) else {
            if !loggedAudioMalformed {
                loggedAudioMalformed = true
                Log.info("audio: undecodable packet (\(data.count) bytes) — ignoring")
            }
            return
        }
        audioPacketsThisWindow += 1
        audioBytesThisWindow += packet.payload.count

        // Audio's own end-to-end latency, computed exactly as video's is
        // (StreamReceiver.enqueueFrame) so the two are directly comparable:
        // the packet's sender-clock capture time against our clock, mapped
        // through the ping/pong offset. Comparing them is what turns two
        // latencies into an A/V sync measurement.
        if let offset = clockOffsetMs {
            let e2e = (nowMs + offset) - packet.ptsMs
            // Same sanity window as the video path: a wild value means the
            // offset is not settled yet, not that audio is 4 seconds late.
            if e2e > -50, e2e < 5000 {
                audioE2eWindow.append(e2e)
                if audioE2eWindow.count > maxSamples { audioE2eWindow.removeFirst() }
            }
        }
        if !loggedAudioFormat {
            loggedAudioFormat = true
            Log.info("audio: receiving \(packet.sampleRate)Hz \(packet.channels)ch, "
                     + "\(packet.payload.count)B packets")
        }
        audioPlayer.enqueue(packet)
    }

    // MARK: - Annex B -> CMSampleBuffer

    private func handleAnnexB(_ data: Data) {
        // Split on 4-byte start codes (our sender only emits 00 00 00 01).
        // Bytes before the FIRST start code are the telemetry prefix
        // ({"cap":…,"snd":…} stamped by the Mac).
        var nalus: [Data] = []
        var metaPrefix: Data?
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            var naluStart: Int? = nil
            var firstSC: Int? = nil
            var i = 0
            while i + 4 <= bytes.count {
                if bytes[i] == 0, bytes[i+1] == 0, bytes[i+2] == 0, bytes[i+3] == 1 {
                    if firstSC == nil { firstSC = i }
                    if let s = naluStart, s < i { nalus.append(Data(bytes[s..<i])) }
                    naluStart = i + 4
                    i += 4
                } else {
                    i += 1
                }
            }
            if let s = naluStart, s < bytes.count { nalus.append(Data(bytes[s...])) }
            if let f = firstSC, f > 0 { metaPrefix = Data(bytes[0..<f]) }
        }

        var captureMs: Double?
        var sendMs: Double?
        if let metaPrefix,
           let meta = try? JSONSerialization.jsonObject(with: metaPrefix) as? [String: Any] {
            captureMs = meta["cap"] as? Double
            sendMs = meta["snd"] as? Double
        }

        var vclNALUs: [Data] = []
        for nalu in nalus {
            guard let first = nalu.first else { continue }
            if streamCodec == "hevc" {
                guard nalu.count >= 2 else { continue }
                switch (first >> 1) & 0x3F {
                case 32:  // VPS
                    if vps != nalu { vps = nalu; formatDesc = nil }
                case 33:  // SPS
                    if sps != nalu { sps = nalu; formatDesc = nil }
                case 34:  // PPS
                    if pps != nalu { pps = nalu; formatDesc = nil }
                case 0...31: vclNALUs.append(nalu)
                default: break  // AUD, SEI, and other non-picture NALUs
                }
            } else {
                switch first & 0x1F {
                case 7:                                  // SPS (stream may change
                    if sps != nalu {                     //  size on rotation)
                        sps = nalu
                        formatDesc = nil
                    }
                case 8:                                  // PPS
                    if pps != nalu {
                        pps = nalu
                        formatDesc = nil
                    }
                case 6: break                            // SEI — skip
                default: vclNALUs.append(nalu)           // slice data
                }
            }
        }
        if formatDesc == nil, let sps, let pps, streamCodec != "hevc" || vps != nil {
            displayLayer.flushAndRemoveImage()   // drop the previous format's last image
            if streamCodec == "hevc", let vps {
                buildHEVCFormatDescription(vps: vps, sps: sps, pps: pps)
            } else if streamCodec == "h264" {
                buildFormatDescription(sps: sps, pps: pps)
            }
        }
        guard !vclNALUs.isEmpty else { return }
        // All slices of one wire frame go into ONE sample buffer.
        enqueueFrame(vclNALUs, captureMs: captureMs, sendMs: sendMs)
    }

    private func buildFormatDescription(sps: Data, pps: Data) {
        sps.withUnsafeBytes { spsBuf in
            pps.withUnsafeBytes { ppsBuf in
                let ptrs: [UnsafePointer<UInt8>] = [
                    spsBuf.bindMemory(to: UInt8.self).baseAddress!,
                    ppsBuf.bindMemory(to: UInt8.self).baseAddress!
                ]
                let sizes = [sps.count, pps.count]
                let status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: ptrs,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &formatDesc
                )
                if status == noErr, let formatDesc {
                    let dims = CMVideoFormatDescriptionGetDimensions(formatDesc)
                    // Colour tags come from the SPS VUI. A BT.709 transfer tag on
                    // desktop content makes the display lift shadows (#322).
                    func tag(_ key: CFString) -> String {
                        (CMFormatDescriptionGetExtension(formatDesc, extensionKey: key) as? String) ?? "-"
                    }
                    Log.info("format description built: \(dims.width)x\(dims.height) "
                        + "primaries=\(tag(kCMFormatDescriptionExtension_ColorPrimaries)) "
                        + "transfer=\(tag(kCMFormatDescriptionExtension_TransferFunction)) "
                        + "matrix=\(tag(kCMFormatDescriptionExtension_YCbCrMatrix))")
                    DispatchQueue.main.async {
                        self.videoSize = CGSize(width: Int(dims.width), height: Int(dims.height))
                    }
                    setStatus("Receiving \(dims.width)×\(dims.height)")
                } else {
                    Log.info("format description FAILED: \(status)")
                }
            }
        }
    }

    private func buildHEVCFormatDescription(vps: Data, sps: Data, pps: Data) {
        vps.withUnsafeBytes { vpsBuf in
            sps.withUnsafeBytes { spsBuf in
                pps.withUnsafeBytes { ppsBuf in
                    let ptrs: [UnsafePointer<UInt8>] = [
                        vpsBuf.bindMemory(to: UInt8.self).baseAddress!,
                        spsBuf.bindMemory(to: UInt8.self).baseAddress!,
                        ppsBuf.bindMemory(to: UInt8.self).baseAddress!,
                    ]
                    let sizes = [vps.count, sps.count, pps.count]
                    let status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: 3,
                        parameterSetPointers: ptrs,
                        parameterSetSizes: sizes,
                        nalUnitHeaderLength: 4,
                        extensions: nil,
                        formatDescriptionOut: &formatDesc)
                    if status != noErr { Log.info("HEVC format description FAILED: \(status)") }
                }
            }
        }
        if let formatDesc {
            let dims = CMVideoFormatDescriptionGetDimensions(formatDesc)
            Log.info("HEVC format description built: \(dims.width)x\(dims.height)")
            DispatchQueue.main.async {
                self.videoSize = CGSize(width: Int(dims.width), height: Int(dims.height))
            }
            setStatus("Receiving \(dims.width)×\(dims.height)")
        }
    }

    private func enqueueFrame(_ nalus: [Data], captureMs: Double? = nil, sendMs: Double? = nil) {
        guard let formatDesc else { return }
        // Backgrounded linger: hardware decode is off-limits there, so drop
        // frames at the door instead of feeding a failing display layer at
        // frame rate. setRenderingPaused(false) re-syncs with a keyframe.
        if renderingPaused { return }

        // Build one AVCC buffer: each NALU prefixed with 4-byte big-endian length.
        var avcc = Data(capacity: nalus.reduce(0) { $0 + $1.count + 4 })
        for nalu in nalus {
            var len = UInt32(nalu.count).bigEndian
            avcc.append(Data(bytes: &len, count: 4))
            avcc.append(nalu)
        }

        // Allocate a block buffer that OWNS its memory and copy the bytes in —
        // referencing a transient Swift buffer here is a use-after-free.
        var blockBuffer: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,                   // let CoreMedia allocate
                blockLength: avcc.count,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil, offsetToData: 0,
                dataLength: avcc.count, flags: 0,
                blockBufferOut: &blockBuffer) == noErr,
              let blockBuffer else { return }
        let copyStatus = avcc.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(
                with: raw.baseAddress!, blockBuffer: blockBuffer,
                offsetIntoDestination: 0, dataLength: avcc.count)
        }
        guard copyStatus == noErr else { return }

        var sample: CMSampleBuffer?
        var sizeArr = [avcc.count]
        CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDesc,
            sampleCount: 1,
            sampleTimingEntryCount: 0, sampleTimingArray: nil,
            sampleSizeEntryCount: 1, sampleSizeArray: &sizeArr,
            sampleBufferOut: &sample)

        guard let sample else { return }
        #if DEBUG
        idleFrameDumper?.push(sample)
        #endif

        if loggedDisplayPath != (useMetalPath && onDecodedFrame != nil) {
            loggedDisplayPath = useMetalPath && onDecodedFrame != nil
            Log.info("display path: metal=\(useMetalPath) sink=\(onDecodedFrame != nil)")
        }
        if useMetalPath, onDecodedFrame != nil {
            decodeAndRender(sample, captureMs: captureMs)
        } else {
            // Display immediately: low latency, no PTS scheduling.
            if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
               CFArrayGetCount(attachments) > 0 {
                let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
                CFDictionarySetValue(dict,
                    Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                    Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }

            if displayLayer.status == .failed {
                Log.info("display layer failed (\(String(describing: displayLayer.error))) — flushing")
                decodeFlushes += 1
                displayLayer.flush()
            }
            displayLayer.enqueue(sample)
        }

        // Per-frame timing for the performance overlay.
        let now = Date()
        if let last = lastFrameAt {
            let ms = now.timeIntervalSince(last) * 1000
            frameIntervals.append(ms)
            if frameIntervals.count > maxSamples { frameIntervals.removeFirst() }
            if ms > 50 { stallsThisWindow += 1 }
        }
        lastFrameAt = now

        // True end-to-end latency: Mac capture timestamp vs our clock mapped
        // onto the Mac's via the ping/pong offset.
        if let captureMs, let sendMs {
            encodeWindow.append(sendMs - captureMs)
            if let offset = clockOffsetMs {
                let e2e = (nowMs + offset) - captureMs
                if e2e > -50, e2e < 5000 {
                    e2eWindow.append(e2e)
                    e2eRing.append(max(e2e, 0))
                    if e2eRing.count > maxSamples { e2eRing.removeFirst() }
                }
            }
        }

        framesThisWindow += 1
        let elapsed = now.timeIntervalSince(fpsWindowStart)
        if elapsed >= 1.0 {
            let fps = Int(Double(framesThisWindow) / elapsed)
            var stats = PerfStats()
            stats.fps = fps
            stats.mbps = Double(bytesThisWindow) * 8 / elapsed / 1_000_000
            stats.samples = frameIntervals
            if !frameIntervals.isEmpty {
                stats.avgFrameMs = frameIntervals.reduce(0, +) / Double(frameIntervals.count)
                stats.maxFrameMs = frameIntervals.max() ?? 0
            }
            stats.stalls = stallsThisWindow
            stats.cursorPerSec = Int(Double(cursorUpdatesThisWindow) / elapsed)
            stats.cursorLost = cursorLostThisWindow
            stats.decodeFlushes = decodeFlushes
            stats.e2eP50 = percentile(e2eWindow, 0.5)
            stats.e2eP95 = percentile(e2eWindow, 0.95)
            stats.encodeP50 = percentile(encodeWindow, 0.5)
            stats.rttMs = lastRttMs
            stats.e2eSamples = e2eRing
            stats.transport = videoOverUDP ? transport + "·UDP" : transport
            let udp = reassembler.stats
            udpLostThisWindow = udp.framesLost - lastUDPStats.framesLost
            udpNacksThisWindow = udp.nacksSent - lastUDPStats.nacksSent
            lastUDPStats = udp
            reportFrames += framesThisWindow
            reportElapsed += elapsed
            reportStalls += stallsThisWindow
            reportUDPLost += udpLostThisWindow
            reportUDPNacks += udpNacksThisWindow
            stats.codec = streamCodec == "hevc" ? "HEVC" : "H.264"
            let medianInterval = percentile(frameIntervals, 0.5)
            stats.hitches = frameIntervals.filter { $0 > medianInterval * 1.5 }.count
            stats.macDrops = macDrops
            stats.macEncDrops = macEncDrops
            stats.macNetDrops = macNetDrops
            stats.macPending = macPending
            stats.inputP50 = macInputP50
            stats.inputP95 = macInputP95
            stats.capFps = macCapFps
            stats.decodeP50 = percentile(decodeWindow, 0.5)
            stats.photonP50 = percentile(photonWindow, 0.5)
            stats.photonP95 = percentile(photonWindow, 0.95)
            stats.audioE2eP50 = percentile(audioE2eWindow, 0.5)
            // Peek, not drain: the 5s wire report owns the consuming read.
            let audioLive = audioPlayer.peekStats()
            stats.audioDepth = audioLive.depth
            stats.audioTarget = audioLive.target
            stats.audioUnderruns = audioLive.underruns
            stats.audioDrops = audioLive.dropped
            // Skew only means something when both halves were actually
            // measured; with no audio (or before the clock offset settles) a
            // difference against zero would read as a huge false skew.
            stats.avSkewMs = (stats.audioE2eP50 > 0 && stats.e2eP50 > 0)
                ? stats.audioE2eP50 - stats.e2eP50
                : 0
            framesThisWindow = 0
            bytesThisWindow = 0
            stallsThisWindow = 0
            cursorUpdatesThisWindow = 0
            cursorLostThisWindow = 0
            fpsWindowStart = now

            // Every 5s, report the aggregate to the Mac so its log holds the
            // full pipeline picture for offline analysis.
            statsReportCounter += 1
            if statsReportCounter >= 5 {
                statsReportCounter = 0
                let reportFps = reportElapsed > 0 ? Int(Double(reportFrames) / reportElapsed) : fps
                // Safe from this queue: the player serialises on its own
                // ("receiver.audio"), so this is a hop, not reentrancy.
                let audioStats = audioPlayer.drainStats()
                sendControl([
                    "type": "stats",
                    "transport": transport,
                    // fps, stalls, udpLost, udpNacks: the whole 5 s report
                    // (like e2e95), not just its last second.
                    "fps": reportFps,
                    "mbps": (stats.mbps * 10).rounded() / 10,
                    "e2e50": stats.e2eP50.rounded(),
                    "e2e95": stats.e2eP95.rounded(),
                    "enc50": stats.encodeP50.rounded(),
                    "rtt": lastRttMs.rounded(),
                    "stalls": reportStalls,
                    "cur": stats.cursorPerSec,
                    "curLost": stats.cursorLost,
                    "inp50": macInputP50.rounded(),
                    "capFps": macCapFps,
                    "dec50": stats.decodeP50.rounded(),
                    "ph50": stats.photonP50.rounded(),
                    "ph95": stats.photonP95.rounded(),
                    "offsetKnown": clockOffsetMs != nil,
                    // Frame pacing over the last ~120 frames: a "hitch" is a gap
                    // over 1.5x the median, i.e. at least one frame missing from
                    // an otherwise steady cadence (what reads as stutter).
                    "int50": percentile(frameIntervals, 0.5).rounded(),
                    "int95": percentile(frameIntervals, 0.95).rounded(),
                    "hitch": stats.hitches,
                    "codec": stats.codec,
                    "udp": videoOverUDP,
                    "udpLost": reportUDPLost,
                    "udpNacks": reportUDPNacks,
                    // Audio arrivals over the same 5s the rest of this report
                    // covers, so a silent channel is visible in the Mac's log
                    // as a zero rather than as an absent field.
                    "aPkt": audioPacketsThisWindow,
                    "aKB": audioBytesThisWindow / 1024,
                    // Buffer health: packets arriving is not the same as
                    // packets heard, and these are what tell the two apart.
                    "aDepth": audioStats.depth,
                    "aUnder": audioStats.underruns,
                    "aDrop": audioStats.dropped,
                    "aReord": audioStats.reordered,
                    // Target and adaptation count together say whether the
                    // starting guess of 3 packets was right for this link.
                    "aTgt": audioStats.target,
                    "aAdapt": audioStats.adaptations,
                    // The sync measurement itself: audio latency, and how far
                    // it sits from video's. Both on the Mac's clock.
                    "aE2e50": stats.audioE2eP50.rounded(),
                    "avSkew": stats.avSkewMs.rounded(),
                ])
                reportFrames = 0; reportElapsed = 0; reportStalls = 0
                reportUDPLost = 0; reportUDPNacks = 0
                audioE2eWindow.removeAll(keepingCapacity: true)
                audioPacketsThisWindow = 0
                audioBytesThisWindow = 0
                e2eWindow.removeAll(keepingCapacity: true)
                encodeWindow.removeAll(keepingCapacity: true)
                decodeWindow.removeAll(keepingCapacity: true)
                photonWindow.removeAll(keepingCapacity: true)
            }

            DispatchQueue.main.async {
                self.fps = fps
                self.perf = stats
            }
        }
    }

    // MARK: - Explicit decode (Metal renderer path)

    private func ensureDecompressionSession() {
        guard let formatDesc else { return }
        if let session = decompressionSession {
            if VTDecompressionSessionCanAcceptFormatDescription(session, formatDescription: formatDesc) {
                return
            }
            VTDecompressionSessionInvalidate(session)
            decompressionSession = nil
        }
        // NV12: the decoder's native output — BGRA would add a conversion
        // pass inside VideoToolbox (measured ~7ms); the YUV→RGB happens in
        // the renderer's fragment shader instead (~free).
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: nil, formatDescription: formatDesc, decoderSpecification: nil,
            imageBufferAttributes: attrs as CFDictionary, outputCallback: nil,
            decompressionSessionOut: &session)
        if status != noErr { Log.info("VTDecompressionSessionCreate failed: \(status)") }
        decompressionSession = session
    }

    /// Synchronous hardware decode — the handler runs before this returns,
    /// so blocking in the renderer (nextDrawable) is our frame pacing.
    private func decodeAndRender(_ sample: CMSampleBuffer, captureMs: Double?) {
        ensureDecompressionSession()
        guard let session = decompressionSession else { return }
        let t0 = nowMs
        let status = VTDecompressionSessionDecodeFrame(
            session, sampleBuffer: sample, flags: [], infoFlagsOut: nil
        ) { [weak self] status, _, imageBuffer, _, _ in
            guard let self else { return }
            if status == noErr, let imageBuffer {
                self.decodeWindow.append(self.nowMs - t0)
                self.onDecodedFrame?(imageBuffer, captureMs)
            } else {
                if self.decodeErrorCount % 60 == 0 {
                    Log.info("decode output error: \(status) imageBuffer=\(imageBuffer != nil)")
                }
                self.decodeErrorCount += 1
                // Joined mid-GOP (e.g. the renderer attached after the
                // connect-time IDR, and periodic keyframes are off) — ask
                // the Mac for a fresh sync point.
                self.requestKeyframeIfNeeded()
            }
        }
        if status != noErr {
            decodeFlushes += 1
            decodeErrorCount += 1
            if decodeErrorCount % 60 == 1 {
                Log.info("decode call error: \(status) (\(decodeErrorCount) total)")
            }
            requestKeyframeIfNeeded()
        }
    }

    private var lastKeyframeRequest = Date.distantPast
    private func requestKeyframeIfNeeded() {
        guard Date().timeIntervalSince(lastKeyframeRequest) > 1 else { return }
        lastKeyframeRequest = Date()
        Log.info("requesting keyframe (decoder needs sync)")
        sendControl(["type": "kf"])
    }

    private func percentile(_ values: [Double], _ p: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let idx = min(sorted.count - 1, Int(Double(sorted.count) * p))
        return sorted[idx]
    }

    // MARK: - Helpers

    private func setStatus(_ text: String) {
        Log.info("status: \(text)")
        DispatchQueue.main.async { self.status = text }
    }

    private func setConnected(_ value: Bool) {
        DispatchQueue.main.async {
            self.connected = value
            if !value {
                self.macProtocolVersion = WireProtocol.assumedWhenAbsent
            }
        }
        if !value { setStatus("Ready to connect") }
        else {
            setStatus("Connected")
            // Remember the first ever successful connection to a Mac so the
            // first-run onboarding hint never reappears (issue #49).
            if !UserDefaults.standard.bool(forKey: "hasConnectedBefore") {
                UserDefaults.standard.set(true, forKey: "hasConnectedBefore")
            }
        }
    }
}

/// `hello.panel` (PROTOCOL.md 6.7): facts about the panel in its current
/// orientation. The sender decides the desktop from them.
struct PanelAnnouncement: Equatable, CustomStringConvertible {
    /// Physical pixels shown 1:1 (minus any strip never shown, like a notch).
    let pixelsWide: Int
    let pixelsHigh: Int
    /// Real backing scale; may be fractional.
    let scale: Double
    /// The desktop size a Mac receiver currently runs; nil elsewhere.
    var pointsWide: Int? = nil
    var pointsHigh: Int? = nil

    var json: [String: Any] {
        var panel: [String: Any] = ["pixelsWide": pixelsWide, "pixelsHigh": pixelsHigh,
                                    "scale": scale]
        if let pointsWide, let pointsHigh {
            panel["pointsWide"] = pointsWide
            panel["pointsHigh"] = pointsHigh
        }
        return panel
    }

    var description: String {
        "\(pixelsWide)x\(pixelsHigh) @\(scale)"
            + (pointsWide.map { " points \($0)x\(pointsHigh ?? 0)" } ?? "")
    }
}
