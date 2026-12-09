# Read first: this is the "Apple extra screen app" fork

This repo is a **personal fork** of OpenDisplay (public since 2026-12-09, GPL-3.0 like upstream)
(github.com/everthinq/apple-extra-screen, branch `extra-screen`). The goal:
iPhone / iPad / any Mac as a second screen for a MacBook Air M1, over cable
**and** wireless (router Wi-Fi or AWDL, the link AirDrop uses), with automatic
switching. The upstream rules below still apply to code quality, but this fork
is not shipped to anyone.

**Sound (2026-12-09 night):** "Sound plays on: Mac / Both / Device" works on the iPhone and the iPad Air 1 (iOS 12 app 0.2.1 in `ios12-client/`); Both-mode sync PARKED (no zero-delay fix exists; only option = delay the Mac to match the device; build only if asked). Stuck Dock is auto-fixed (`Mac/DockRescue.swift`, after a display is added or removed).

**State (2026-12-09):** **works on an iPhone 11 Pro Max (iOS 27.2)** from the
MacBook Air M1 — cable 59 fps / p95 18–20 ms; router Wi-Fi 57–60 fps / p95
25–32 ms (Quality Balanced); test C (no shared Wi-Fi, AWDL) passes over TCP.
Fixes from the first device test are in (see invariants). iPhone tests A–F all done
(2026-12-09); adaptive TCP/UDP on Wi-Fi added. Open: UDP over AWDL (replies
lost; low priority), rare keyframe-loss storm after USB→Wi-Fi (owner doesn't
care; UDP pacing was tried and made it worse — reverted), iPhone 17 (maybe),
iPad Air 1 (iOS 12 client: port UDP + AWDL + adaptive).

**Read before working:** `extra-screen/PLAN.md` (plan, measured facts, phases),
`extra-screen/TESTING.md` (test order, setup, checklist, results tables),
`extra-screen/HANDOFF.md` (history, iMac buying notes, nxnative idea). The
owner's working copies live in `~/Projects/imac-display/` (one level above this
repo) and are the newest; the `extra-screen/` copies are snapshots — keep both
in sync when you change them.

## Git
- `origin` = github.com/everthinq/apple-extra-screen (public — never commit personal data: names, emails, device ids, team id, IPs). Commits use the GitHub noreply identity (repo-local git config). Push only there,
  and only when the owner asks.
- `upstream` = github.com/peetzweg/opendisplay. Never push or open PRs there.
  Pull upstream updates with `git fetch upstream && git merge upstream/main`.
- Commit messages end with a `Co-Authored-By:` trailer; work on `extra-screen`.

## What the fork adds (where the code is)
| Piece | Where | Notes |
|---|---|---|
| UDP video wire format, packetizer, reassembler | `Shared/UDPVideo.swift` | header 12 B, datagrams ≤ 1200 B, NACK resends, heartbeat + report, probe with nonce |
| Sender side | `Mac/MacSender.swift` (search `videoUDP`, `openVideoChannel`, `videoUDPHeartbeat`, `applyTransportPolicy`) | UDP only on a **wireless** `.tcp` session when hello offers `videoPort` and the policy wants it; falls back to TCP on failure or 1.5 s without reports |
| Auto TCP/UDP | `Mac/TransportPolicy.swift` (+ `MacTests/TransportPolicyTests.swift`) | fed by the phone's 5 s stats; see invariants |
| Receiver side | `Shared/StreamReceiver.swift` (search `videoListener`, `handleVideoDatagram`, `handleTCPPayload`) | listener on port+2 with `includePeerToPeer`; decoder path switches on keyframes |
| AWDL policy | receiver: `StreamReceiver` `peerToPeerWanted` (NWPathMonitor); Mac: `OpenSidecarMacApp` `browser` (never AWDL) + `awdlBrowser` (`awdlWanted`) | see invariants |
| Encoder slots | `MacSender.maxPendingEncodes` = 2 | M1 HEVC encodes take 10–15 ms |
| Capture check | `Mac/CaptureSourceCheck.swift` `same(_:_:)` | rects equal within 0.5 pt |
| Hello field | `Mac/PhoneInfo.swift` → `videoPort` | additive: old receivers (incl. the iOS 12 client) simply stay on TCP |
| Sound: Mac / Both / Device | `Mac/SystemAudioTap.swift` (Core Audio process tap, macOS 14.2+) + MacSender `applyAudioRouting`, `handleTapPCM`, `sendAudio`; picker `SenderController.audioOutput` | upstream audio PR #274 underneath (typed frames pv 4, `Shared/FrameCodec.swift`, `AudioPlayer`); tap only while a pv-4 receiver is connected, stops 1.5 s after it's gone (never leaves the Mac muted); audio frames always tagged, sent on `queue`; SCK audio only as a < 14.2 fallback |
| Tests | `MacTests/UDPVideoTests.swift` (14) | incl. an 8%-loss reorder simulation with heartbeats |

Ports: 9000 TCP (video + control), 9001 UDP (cursor, upstream), **9002 UDP (video, fork)**.

## Invariants — don't break these
- **Cable stays TCP.** OpenDisplay measured TCP best on cables, and usbmuxd
  carries no UDP. UDP is for wireless links only.
- **Protocol changes stay additive.** Every new field is optional, so upstream
  apps and the iOS 12 client keep working with this sender.
- The receiver follows one path at a time: a UDP keyframe moves it to UDP; TCP
  video is ignored while UDP frames arrive (< 0.3 s ago); a TCP keyframe after
  UDP went quiet moves it back. Unusable frames request a keyframe
  (`requestKeyframeFast`, ≤ 4/s) instead of being dropped silently.
- The M1 has one hardware encoder (~340 Mpx/s, estimate): 5K60 is impossible,
  one receiver at 60 fps is safe (PLAN.md, encoder budget).
- **AWDL only where needed** (measured 2026-12-08: AWDL activity on either
  device pulls the radio off the router channel → worst 5% of frames ~100 ms
  instead of ~25 ms). Receiver advertises over AWDL only when it has no Wi-Fi
  interface; listeners are recreated with a new choice only when no session or
  handshake can be cut (a connection non-ready > 5 s counts as dead). Mac: an
  AWDL browser runs while idle, when the Mac has no Wi-Fi interface, or while a
  session rides AWDL. `discovered` = router list + devices only AWDL found
  (never the AWDL list alone); a Wi-Fi dial may use AWDL (`dialPeerToPeer`)
  only for a device the router list lacks. AWDL detection = peer scoped
  `%awdl*` (`MacSender.isAWDL`). **Client-isolated café Wi-Fi is deliberately
  not supported** (owner uses the cable there): idle AWDL advertising, a
  router-dial → AWDL fallback and AWDL → router migration were built and
  removed 2026-12-09 after two review rounds of edge cases — don't re-add.
  Receiver: `listening` gates every listener restart (false while
  asleep/stopped: a locked phone must never accept the Mac's wake retries);
  an activation during a sleep close re-arms after it. iOS 27 bounces the
  scene to active ~0.1 s after a lock: scenePhase activations within 1.5 s are
  ignored, re-checked when the window ends (quick real unlock). `iOS/LockBounce.swift`
  (monotonic `systemUptime` clock); activations while protected data is gone are
  ignored too; an unlock notification ends the lock. Same code as upstream PR #562.
- **No UDP video over AWDL**: the receiver gets the datagrams but its replies
  (reports, NACKs) never reach the Mac (not the firewall). TCP there, as upstream.
- **Adaptive TCP/UDP on Wi-Fi (the owner wants it adaptive — don't hard-wire a mode).**
  `Mac/TransportPolicy.swift`, fed by the phone's 5 s report (fps, stalls,
  udpLost, udpNacks are 5 s totals; e2e95 over the same window). Each session
  starts on TCP with a fresh policy; its first 2 windows (startup) are ignored.
  Two bad windows in a row (e2e95 > 60 ms, ≥ 5 net drops, or ≥ 8 stalls *with*
  e2e95 > 40) → UDP; 60 s of clean UDP (0 lost, e2e95 < 40) → TCP; ≥ 30 s
  between switches; fps < 10 windows ignored. Stalls alone are content (0–9 per
  5 s on clean Wi-Fi). A UDP flow that fails on its own backs off 30 s → 60 →
  … → 10 min (reset when UDP works). Verified 2026-12-09 with `networkQuality`
  flooding Wi-Fi: TCP p95 140–209 ms → UDP ~30–50 ms → back to TCP after 60 s;
  no false switch on clean Wi-Fi. Cable and AWDL stay TCP.
- **2 encodes in flight** on the M1 (1 slot skipped 4–31 frames per 5 s; 2 → 0, p95 +2 ms).
- "Dock won't pop up" / Dock clicks don't raise apps: macOS Dock stuck after a virtual screen
  comes or goes. **Handled automatically** by `Mac/DockRescue.swift` (`killall Dock` twice, 1.5 s and 6 s after
  any display is added OR removed, debounced, and 2 s
  after quitting with devices connected; off: `dockRescueDisabled -bool YES`). Check the
  arrangement too (device below the Mac = no bottom edge).
- Debug knobs (`defaults write local.extrascreen.mac.debug …`, for A/B tests only — leave unset):
  `videoTransport udp|tcp|auto` (default auto), `udpVideoDisabled -bool YES` (= tcp),
  `peerToPeerDisabled -bool YES`, `dockRescueDisabled -bool YES`, `maxPendingEncodes -int N`, `testPattern -bool true`
  (steady 60 fps source — use it to measure smoothness; Chrome/YouTube can drop frames itself).

## Build and test (Xcode 27.2 on macOS 27)
```bash
./generate.sh            # XcodeGen; reads DEVELOPMENT_TEAM from .env (gitignored)
# ⚠️ NEVER build unsigned (CODE_SIGNING_ALLOWED=NO) or run tests without -derivedDataPath ../build/dd:
# the default DerivedData holds the user's signed "Extra Screen Dev.app"; an unsigned copy there
# makes macOS drop its Screen Recording + Accessibility permissions (happened 2026-12-09).
xcodebuild -project OpenSidecar.xcodeproj -scheme OpenSidecarMac -destination 'platform=macOS' -derivedDataPath ../build/dd CODE_SIGNING_ALLOWED=NO build
xcodebuild -project OpenSidecar.xcodeproj -scheme OpenSidecariOS -destination 'generic/platform=iOS' -derivedDataPath ../build/dd CODE_SIGNING_ALLOWED=NO build
xcodebuild -project OpenSidecar.xcodeproj -scheme OpenSidecarMacReceiver -destination 'platform=macOS' -derivedDataPath ../build/dd CODE_SIGNING_ALLOWED=NO build
xcodebuild -project OpenSidecar.xcodeproj -scheme OpenSidecarMac -destination 'platform=macOS' -derivedDataPath ../build/dd CODE_SIGNING_ALLOWED=NO test -only-testing:OpenSidecarMacTests/UDPVideoTests
```
- Full suite: 3 encoder tests fail **on unmodified upstream too** with this
  macOS/Xcode (`VideoEncoderTests.testASubmitVideoToolboxRefusesIsAnsweredByItsReturnValue`,
  `VideoEncoderTests.testFailureLogIsThrottledAndItsRemainderReportedOnInvalidate`,
  `MacSenderEncoderTests.testAnHEVCEncoderFailingThirtyFramesInARowIsGivenUp`).
  Any other failure is ours.
- The owner's free Personal Team is in `.env`; signed builds go to the default
  DerivedData and are what the owner runs (permissions are tied to that
  signature). Install on the iPhone: `xcrun devicectl device install app --device <UDID> <DerivedData>/Debug-iphoneos/OpenSidecariOS.app`.
- Free team = the iPhone app's signature lasts 7 days (Developer Mode stays on).
  `./resign.sh` rebuilds into `../build/dd-ios`, re-signs, installs and launches;
  a launchd job (`local.extrascreen.resign`, 10:00 + 18:00, `--auto`) renews
  it when the phone's signature has < 3 days left (state in
  `../build/dd-ios/installed-*`, written only after a successful install;
  log: `~/Library/Logs/Extra Screen Dev/resign.log`).
- Logs on the Mac: `~/Library/Logs/Extra Screen Dev/opendisplay.log` (grep `video channel`).

## iPad Air 1 (iOS 12) — separate client
- Lives in **`ios12-client/`** in this repo (from github.com/cuongpham1/ipad-iphone-second-monitor-ios12-free v0.1.1, MIT; `../ios12-client` is the old clone). 0.2.0 adds sound (pv 4; audio files are copies of `Shared/` — keep in sync). Built by `.github/workflows/build-ios12-ipa.yml` (Xcode 16, artifact `LegacyPadDisplay-ipa`); install with Impactor. Regenerate its project with `env -u DEVELOPMENT_TEAM xcodegen generate`.
- Xcode 27 can't target iOS 12; build it with Xcode 16 on GitHub Actions
  (`macos-15` runner, its `build-ipa.yml`). No async/await in that target.
- It works with this sender over TCP today. Porting the UDP path + AWDL to it
  is the next build step after the iPhone results.

## Not built yet
- PARKED (build only if asked): sound in sync between Mac and device in "Both". No zero-delay fix exists; the only option is delaying the Mac's sound by the device's reported latency (aE2e50), so both play ~0.1–0.2 s late.
- Delay-based bitrate adaptation / pacing on Wi-Fi (the UDP path sends at the
  fixed preset bitrate and has no congestion back-off).
- UDP + AWDL in the iOS 12 client. Hardware-measured numbers for anything.

# Upstream: production quality bar

OpenDisplay is a production app used daily by thousands of people, and most of
them update automatically. Every change follows [CONTRIBUTING.md](CONTRIBUTING.md).
For agents in particular:

- Before writing code, look for overlapping work: `gh pr list --state open` and
  `gh issue list` for the files and feature you touch. Read overlapping PRs and
  say in your PR how your change relates to them.
- List every platform and peer version your change reaches (CONTRIBUTING.md,
  "Every platform the change touches") and cover each one, or state plainly
  which you did not check and why.
- A build is not verification. Run the unit tests, verify runtime behaviour on
  hardware or with a loopback or fake receiver, and report the numbers. Say
  which parts you only reasoned through.
- Keep diffs in shared, busy files (`Mac/MacSender.swift`, `Shared/`) small and
  mechanical.

# Local macOS development

Keep the development app identities stable. macOS TCC associates Screen
Recording and Accessibility grants with the bundle identifier and signing
requirement; changing either creates stale or duplicate permission entries.

- Sender Debug bundle ID: `local.extrascreen.mac.debug` (fork; upstream used `com.peetzweg.opensidecar.mac.debug`)
- Receiver Debug bundle ID: `local.extrascreen.mac.receiver.debug` (fork)
- Keep Debug builds separate from the release bundle IDs.
- Build the sender into `build/Build/Products/Debug/Extra Screen Dev.app` and
  launch it with `./run.sh`. The script normalizes an ad hoc build's designated
  requirement before launch. Do not rebuild or re-sign it after granting Screen
  Recording during a test session.
- If the Debug sender's permission row is stale, quit it, run
  `tccutil reset ScreenCapture local.extrascreen.mac.debug`, launch the
  unchanged app, use its Grant button, and restart it once.

The Intel receiver test host is available as `ssh imac`. Deploy the x86_64
Debug receiver to `~/Applications/OpenDisplay Receiver Dev.app`; do not replace
the release receiver app. A windowed receiver is sufficient for protocol,
encode, and decode validation. Use its fullscreen video window for end-to-end
latency, presentation, scaling, and visual-quality measurements.

# Linux development (`linux/` workspace)

The Rust workspace builds natively per architecture; see `linux/README.md`.

- Omarchy build/runtime packages: `pkgconf gst-libav gst-plugins-good
  gst-plugins-bad gst-plugin-va gst-plugin-pipewire libva-utils` (headers ship
  with the main `gstreamer`/`gst-plugins-base-libs` packages). Without
  `pkgconf`, build with `--no-default-features` and use `--sink none`.
- Protocol-only loop, no display needed:
  `od-receiver --listen 127.0.0.1:9100 --sink none` and
  `od-fake-sender --connect 127.0.0.1:9100 --clip linux/testdata/clip-320x180-30.h264 --fps 60`.
- Hyprland >= 0.55 is Lua-configured: `hyprctl keyword` is rejected; use
  `hyprctl eval 'hl.monitor({...})'` and verify with `hyprctl monitors -j`.
- The dev VM is behind QEMU user-mode NAT (`10.0.2.x`): a Mac sender on the LAN
  needs a UTM port forward to guest 9000 plus the sender's `-host`/`-port`
  manual endpoint, or the VM switched to bridged networking for Bonjour.

# Release PRs

Before merging a release-please PR, post the filled-in "Release impact
record" from RELEASING.md as a comment on that PR. release-please rewrites the
PR body whenever `main` changes, so the record lives in a comment. Build each
row from `git diff vX.Y.Z origin/main` (the last tag), not from the changelog
alone: a peer whose code did not change can still be affected through the
sender or the protocol. Name the devices and version pairings that were
tested, say plainly which were only reasoned through, and state whether the
App Store build is required, recommended or not required. Example: the 1.30.0
record on https://github.com/peetzweg/opendisplay/pull/439.
