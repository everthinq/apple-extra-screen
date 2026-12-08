# Read first: this is the "Apple extra screen app" fork

This repo is a **personal, private fork** of OpenDisplay
(github.com/everthinq/apple-extra-screen, branch `extra-screen`). The goal:
iPhone / iPad / any Mac as a second screen for a MacBook Air M1, over cable
**and** wireless (router Wi-Fi or AWDL, the link AirDrop uses), with automatic
switching. The upstream rules below still apply to code quality, but this fork
is not shipped to anyone.

**State (2026-12-08):** first build + code-review fixes done, all three apps
compile, UDP tests pass. **Not yet tested on hardware.** Next: the owner tests
on an iPhone 11 Pro Max (iOS 27.2) first, then maybe an iPhone 17 (iOS 27.2);
sender is always the MacBook Air M1 (macOS 27.2); iPad Air 1 (iOS 12) after.

**Read before working:** `extra-screen/PLAN.md` (plan, measured facts, phases),
`extra-screen/TESTING.md` (test order, setup, checklist, results tables),
`extra-screen/HANDOFF.md` (history, iMac buying notes, nxnative idea). The
owner's working copies live in `~/Projects/imac-display/` (one level above this
repo) and are the newest; the `extra-screen/` copies are snapshots — keep both
in sync when you change them.

## Git
- `origin` = github.com/everthinq/apple-extra-screen (private). Push only there,
  and only when the owner asks.
- `upstream` = github.com/peetzweg/opendisplay. Never push or open PRs there.
  Pull upstream updates with `git fetch upstream && git merge upstream/main`.
- Commit messages end with a `Co-Authored-By:` trailer; work on `extra-screen`.

## What the fork adds (where the code is)
| Piece | Where | Notes |
|---|---|---|
| UDP video wire format, packetizer, reassembler | `Shared/UDPVideo.swift` | header 12 B, datagrams ≤ 1200 B, NACK resends, heartbeat + report, probe with nonce |
| Sender side | `Mac/MacSender.swift` (search `videoUDP`, `openVideoChannel`, `videoUDPHeartbeat`) | opens UDP only on a **wireless** `.tcp` session when hello offers `videoPort`; falls back to TCP on failure or 1.5 s without reports |
| Receiver side | `Shared/StreamReceiver.swift` (search `videoListener`, `handleVideoDatagram`, `handleTCPPayload`) | listener on port+2 with `includePeerToPeer`; decoder path switches on keyframes |
| AWDL discovery | `includePeerToPeer` on the receiver TCP listener, the Mac's `NWBrowser`, and `connectTCP` | devices found with no shared Wi-Fi |
| Hello field | `Mac/PhoneInfo.swift` → `videoPort` | additive: old receivers (incl. the iOS 12 client) simply stay on TCP |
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
- Off switch for A/B tests: `defaults write local.extrascreen.mac.debug udpVideoDisabled -bool YES`.

## Build and test (Xcode 27.2 on macOS 27)
```bash
./generate.sh            # XcodeGen; reads DEVELOPMENT_TEAM from .env (gitignored)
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
- No signing identity on the dev Mac until the owner adds an Apple ID; build
  with `CODE_SIGNING_ALLOWED=NO` to check compilation.
- Logs on the Mac: `~/Library/Logs/Extra Screen Dev/opendisplay.log` (grep `video channel`).

## iPad Air 1 (iOS 12) — separate client
- Lives in `../ios12-client` (github.com/cuongpham1/ipad-iphone-second-monitor-ios12-free, MIT).
- Xcode 27 can't target iOS 12; build it with Xcode 16 on GitHub Actions
  (`macos-15` runner, its `build-ipa.yml`). No async/await in that target.
- It works with this sender over TCP today. Porting the UDP path + AWDL to it
  is the next build step after the iPhone results.

## Not built yet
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
