# Build plan — "Apple extra screen app": iPhone / iPad / any Mac as second screen (cable + wireless)

Goal: use the iPhone 11 Pro Max, iPad Air 1 or an iMac (or any other Mac) as the MacBook Air M1's second screen, as efficiently as possible; any language/tech allowed. Context and history: HANDOFF.md.

Written 2026-12-08 from 3 research tracks; **re-reviewed 2026-12-08 against OpenDisplay's source and its own measurements** (`research/hevc-m5-2026-09-29`, `research/transport-2026-09-30`) and the iOS 12 client's CI. Sources at the bottom.
Status (2026-12-15: **iPhone dropped** — owner uses only the iPad; iPhone resign job disabled. Earlier, 2026-12-09): **iPhone 11 Pro Max fully tested (A–F)** — cable 59 fps / p95 ~20 ms; router Wi-Fi 57–60 fps / p95 25–32 ms at Best; AWDL (no shared Wi-Fi) over TCP; cable switching ~0.1 s; touch OK. Added after tests: AWDL only where needed, 2 encodes in flight, capture rounding fix, **adaptive TCP/UDP on Wi-Fi** (Mac/TransportPolicy.swift; flood tests 140–209 → ~30–50 ms, no false switches); two code-review rounds fixed (19 findings + 4 found live, incl. an upstream lock bug on iOS 27), lock/unlock (incl. quick unlock) verified; café/client-isolated Wi-Fi support dropped (owner uses the cable there). Code: `opendisplay/` = github.com/everthinq/apple-extra-screen (public), branch `extra-screen`; agent guide: its AGENTS.md. Upstream PR peetzweg/opendisplay#562 (iOS 27 lock bounce) open, same code in the fork. Free Apple ID: Developer Mode stays on; `resign.sh` + daily launchd job re-sign the 7-day signature automatically. **iPad Air 1 Phase 0 done 2026-12-09:** prebuilt iOS 12 IPA (Xcode 27 can't build/see iOS 12) installed with Impactor + free Apple ID, works over USB and router Wi-Fi (H.264 2048×1536@60 Best, TCP; feels smooth); Impactor Auto Refresh + login LaunchAgent re-sign it (cable needed: Finder's Wi-Fi sync toggle hangs on macOS 27). **Sound (2026-12-09, commits a78ae76 + f7d9cb0):** upstream audio PR #274 merged into the fork + own "Sound plays on: Mac / Both / Device" picker (Core Audio process tap, `Mac/SystemAudioTap.swift`; Device mutes the Mac; live switch, no restart). iPhone tested: Both ✅, Device (Mac silent) ✅, back to Mac ✅, lock → Mac sound back ≤2 s ✅; ~47 pkt/s, sound ~20 ms ahead of the picture, works on USB, Wi-Fi and UDP. ⏰ TODO: in Both the Mac and iPhone are NOT in sync (iPhone lags by its jitter buffer + network ≈ 0.1–0.2 s) — fix idea: in Both, mute the Mac too and play the tapped audio locally delayed by the receiver's reported audio latency. iPad Air 1 too: iOS 12 app 0.2.0 (`ios12-client/` in the repo, built by GitHub Actions with Xcode 16, installed with Impactor) speaks pv 4 and plays the sound — user: works. iPad lock in Device: Mac sound back after ~5–7 s (liveness timeout; the old app sends no `sleeping`, on purpose — it would tear the display down). Review fixes (14504b7, iPad app 0.2.1) and Dock rescue (`killall Dock` after a display is added or removed, Mac/DockRescue.swift; 'added' since b02b451; twice, +1.5 s and +6 s, since f9127ca) done 2026-12-09. **Both-mode sync: no zero-delay fix exists (device always lags: encode + network + jitter buffer; best case ~30–50 ms = still an audible echo). Only real fix = delay the Mac to match (mute Mac, play tapped audio locally delayed by the receiver's aE2e50) → both ~0.1–0.2 s late, Mac sound trails its screen. PARKED 2026-12-09: user said don't build; build only if asked.** **Next:** iPad measurements, then port UDP + AWDL + adaptive to the iOS 12 client, iPhone 17 (maybe). Low priority: UDP over AWDL. Details: TESTING.md.

## Open questions — answered by the review
| Question | Answer | Source / confidence |
|---|---|---|
| iPad Air 1 decode 2048×1536@60? | **Still unknown.** Works at some rate today (iOS 12 client runs on an A1475 iPad Air). Measure in Phase 0/1. | Apple rates A7 at 1080p60 → expect 30–60 |
| M1 encode 3 streams at once? | **Not at 60 fps each.** One shared encode engine with a pixel-rate ceiling (M5 Pro: ~400–500 Mpx/s; M1 Pro: ~23 fps at 5K ≈ 340 Mpx/s; M1 assumed the same — measure). Budget below. | OpenDisplay measurements; M1 = estimate |
| 5K iMac decode 5K60? | **Yes, easily.** 2017 iMac decodes HEVC 5120×2880 at 135–151 fps, ~1% CPU. Not a risk. | OpenDisplay decbench, measured |
| **5K60 1:1 to the iMac from the M1?** | **Impossible.** 5K60 needs ~885 Mpx/s, ~2.6× the M1's encoder. M1 at 5K 1:1 ≈ 20–23 fps. Realistic: 5K 1:1 for text at ~20 fps, 1600×900 HiDPI (3200×1800) at ~30–40 fps, or 2560×1440 scaled at 60. | OpenDisplay: "encoder-bound"; TargetBridge's 48/60 = faster chips |
| How much lag does wireless add? | Router Wi-Fi, AirDrop quiet: **median ~6 ms, p99 ~18 ms, worst ~30–58 ms** (5K). AirDrop "Everyone": ~75 ms stalls twice a second. **AWDL itself = unmeasured**; it's the same radio hop that causes those stalls → may be worse than router Wi-Fi. Measure in Phase 1. | OpenDisplay transport study (M5 ↔ 2017 iMac) |
| Can Xcode 16 build for iOS 12? | **Yes, proven.** The iOS 12 client's IPA is built by GitHub Actions on `macos-15` with Xcode 16.x and runs on iPad Air iOS 12.5.8. Xcode 26+ can't (iOS 15+ only); Xcode 16 won't launch on macOS 27 → use CI. | cuongpham1 README + `build-ipa.yml` |

## Devices
| Role | Device | Limits that matter |
|---|---|---|
| Sender | MacBook Air M1, macOS 27.2, Xcode 27.2 | one encode engine, ~340 Mpx/s (estimate) shared by all receivers; CGVirtualDisplay width cap 6144 px |
| Receiver | iPhone 11 Pro Max (A13, Lightning, Wi-Fi 6) | none (HEVC ok) |
| Receiver | iPad Air 1 MD788KN/B (A7, iOS 12.5.x, 2048×1536, 1 GB, Lightning USB 2.0, Wi-Fi 4 802.11n 2×2) | H.264 only (no HEVC HW decode before A9); 60 fps at full res unmeasured; Wi-Fi ~120–180 Mb/s real |
| Candidate (asked 2026-12-10, NOT started) | iPad mini 1 A1432 (A5, 32-bit, iOS 9.3.x max, 1024×768) | needs the iOS 9/10 port below |
| Candidate (asked 2026-12-10, NOT started) | iPad 4 A1459 (A6X, 32-bit, iOS 10.3.3 max, 2048×1536) | same port; full-res 60 fps over the A6X decoder rating (1080p) → maybe ~30 fps or 1024×768 HiDPI @60 |
| Receiver | iMac 27" 5K 2017 (not bought yet), macOS 13 max | decode is fine; the **M1's encoder** limits it (see above) |

**Encoder budget (M1 ≈ 340 Mpx/s, confirm in Phase 1):** iPad 2048×1536@60 = 189 · iPhone 2688×1242@60 = 200 · iMac 3200×1800@60 = 346 · iMac 5K@60 = 885 Mpx/s. → One receiver at 60 fps at a time is safe; two at once = one of them at 30 or scaled down; three = ~30 fps each or lower. Idle screens cost ~0 (frames are encoded only on change).

**32-bit iPads port (answered 2026-12-10, NOT started — build only if asked):** iPad mini 1 (A1432, iOS 9) and iPad 4 (A1459, iOS 10.3.3) = possible, ~1 day, one build (deployment target iOS 9) covers both; the Mac app doesn't change. Needs: Xcode 13.2.1 (last with armv7 + iOS 9 target) in a macOS 12 VM on the M1 (UTM), because Xcode 13 doesn't run on macOS 27 and GitHub runners dropped it; no Metal on A5/A6X → draw with AVSampleBufferDisplayLayer/OpenGL ES; Network.framework (iOS 12+) → sockets/NSStream if ios12-client uses it (unchecked). Works already: VideoToolbox H.264 (iOS 8+), Bonjour, TCP. Impactor on iOS 9/10 untested.

Neither iOS device can ever use Sidecar (Air 1: never supported; iPhone: iPad-only) → building is justified.

## Key finding: don't start from zero — most of it already exists
- **OpenDisplay** (github.com/peetzweg/opendisplay, GPL-3, 6.8k★, active daily). Already has:
  - Mac sender (macOS 14+): CGVirtualDisplay → ScreenCaptureKit → VideoToolbox H.264/HEVC, real-time mode, no B-frames, frame-drop backpressure.
  - iPhone/iPad app (iOS 15+, **on the App Store**) and **Mac receiver (macOS 12+, fits the Ventura iMac)**, signed + notarized releases.
  - **Touch + two-finger scroll input**, performance overlay, several receivers at once, portrait.
  - Cable: usbmuxd (Lightning/USB), Thunderbolt Bridge, Ethernet. Wi-Fi via Bonjour (router). **Prefers cable, falls back to Wi-Fi when the cable is pulled.**
  - Test tools: `tools/transport` (nettest + probe.py: replays real frame traces over TCP/UDP/QUIC with clock sync) and `tools/quality` (decbench, motion, sharpness scoring). **Reuse these for Phase 1 instead of writing our own.**
  - A Rust portable core (`linux/` crates, sans-I/O, tested) — the Swift apps don't use it.
  - Limits: TCP only; **skips AWDL on purpose** (filters `awdl*` interfaces); fixed bitrate per preset (Best = 18 Mb/s — enough: HEVC 5K needs 6–18).
- **cuongpham1/ipad-iphone-second-monitor-ios12-free** (MIT): iOS 12 client of OpenDisplay's protocol, **running on an iPad Air 1 (A1475, iOS 12.5.8)** — same A7 as the user's. Video, touch, scroll, cursor work; missing: keyboard, auto-rotate, latency measurement. Mac side = unmodified OpenDisplay. Prebuilt unsigned .ipa from CI.
- Borrow: TargetBridge (TB tuning), Sharp (lossless text tiles), waps2k/imac-display (2017 5K iMac + Ventura reference), seyhmusnas-cmd/ipad-monitor (idle sharp keyframe).
- **Nobody streams a display over AWDL.** That's our only truly new part.
- OpenDisplay ≠ the repo the user sent (that was TargetBridge → borrow-only).
- GPL-3 is fine for personal use (only matters if distributed).

## Build per OS, not per device
- 2 targets, not 4 devices: **macOS receiver** (one universal Intel+ARM app, min macOS 12 → any iMac/MacBook/Mac mini) and **iOS receiver** (one universal app → any iPhone/iPad). Per device only settings change: resolution, codec, bitrate, fps.
- One exception: the iPad Air 1 is stuck on iOS 12 → the separate iOS 12 client (same protocol), built in CI with Xcode 16, H.264 only.

## Apple's own features (checked 2026-12-08)
- **No official Apple iOS app to view/control a Mac.** iPhone Mirroring goes the other way. Third-party: Astropad Workbench (iOS 26+), ReMac, etc.
- **Sidecar:** iPad only, not the Air 1, never iPhone.
- **AirPlay to Mac (macOS 12+): Mac → Mac extended display, wired or wireless, zero code.** Receiver must be MacBook Air/Pro 2018+, **iMac 2019+**, iMac Pro, Mac mini 2020+. **2017 iMac NOT supported.** The same M1 encoder limit applies.
- Screen Sharing.app (VNC, Mac↔Mac only) — not a display.

## Architecture (changed after review: keep what's proven, add only the wireless path)
```
Mac sender (fork of OpenDisplay, Swift)
  CGVirtualDisplay per receiver → ScreenCaptureKit → VideoToolbox (one encode in flight)
  ├─ cable:    existing TCP path (usbmux for iOS, TB Bridge for Mac)   ← unchanged, measured best
  └─ wireless: NEW UDP video path with NACK resends + delay-based bitrate, over
               router Wi-Fi OR AWDL (includePeerToPeer) — whichever measures better
  TCP control connection (hello, touch, scroll) stays as-is on every link
Receivers: OpenDisplay iOS (iPhone) · iOS 12 client (iPad) · OpenDisplay Mac receiver (iMac / any Mac)
  → same UDP receive code in each: reassembly, NACK, keyframe request, ~1-frame jitter buffer
```
- **Why not raw UDP + FEC everywhere (old plan):** OpenDisplay measured it.
  - Cable: TCP wins (0.6 ms median, 3 ms worst). Raw UDP *lost frames even on the cable* (a 600 KB keyframe = ~500 datagrams at once overflows socket buffers). usbmuxd only tunnels TCP anyway.
  - Wi-Fi: **UDP with resend requests ("udpnack")** was the only mode that beat TCP: worst frame ~58 → ~30 ms at 5K, ~44 → ~16 ms at 1440p60, and no 150–350 ms tails under interference. Pacing didn't help. QUIC had 100–580 ms stalls.
  - FEC = optional later, only if AWDL shows real loss (the study saw stalls, not loss).
- **Why not a new C core (old plan):** the hot path is hardware encode/decode; the new code is one transport module. Write it in Swift (all 3 apps are Swift; works with Xcode 16 for iOS 12). No async/await in the iOS 12 target.
- **Bitrate:** fixed 18 Mb/s is fine on cable. On wireless add delay-based adaptation (WebRTC GCC-style): the study showed every transport queues when the network is busy.

## Cable + wireless with automatic switching
- **Cable** — iOS: usbmuxd (Mac dials the app's TCP port over Lightning, works on iOS 12). Mac: Thunderbolt Bridge. Already works, already preferred.
- **Wireless — two options, pick by measurement (Phase 1):**
  - Router Wi-Fi: already works in OpenDisplay; numbers above.
  - **AWDL** (no router): Network.framework `includePeerToPeer = true` on listener/browser/connection (iOS 12+/macOS 10.14+), Bonjour. Upside: works anywhere (café, train). Risk: if a device is also on router Wi-Fi on another channel, the radio hops → the same ~75 ms stall pattern as AirDrop "Everyone". Mitigation: router on 5 GHz channel 149 or 44 (AWDL's social channels), or receiver not joined to Wi-Fi.
  - Likely result: router Wi-Fi at home, AWDL when there's no shared network. Keep both; prefer the one with the lower measured p99.
- **Switching** — OpenDisplay already moves to cable and back to Wi-Fi with a reconnect. **Measure that first** (Phase 0). Improve only if the gap is visible: keep the wireless link warm; cable appears → move; cable lost or 50–100 ms silence → wireless immediately + keyframe request; dedup by frame id.
- Always: AirDrop on the Air → Contacts Only / No One (removes almost all Wi-Fi hitches; the app can read `com.apple.sharingd DiscoverableMode` and warn). Prefer cable for games.

## Toolchain
- iPhone + Mac apps: Xcode 27 on this Mac.
- iPad app (iOS 12): **GitHub Actions `macos-15` runner, Xcode 16.x** — the iOS 12 client's existing workflow (`build-ipa.yml`, unsigned IPA). No old Mac, no VM needed. Backup: macOS 15 Sequoia VM in UTM with Xcode 16.4 (no USB passthrough → install the IPA from the host; copy the repo onto the VM's own disk). Later the iMac (Ventura) can host an old Xcode too.
- Install on iPad: **Impactor** (used 2026-12-09, MIT, `brew install --cask impactor`; Auto Refresh re-signs) — or Sideloadly / `ideviceinstaller` (signed IPA only). If `LOCKDOWN_E_INVALID_HOST_ID`: iPad → Reset Location & Privacy, re-trust.
- Signing: free Apple ID = re-install every 7 days; $99/yr = 1 year. AltStore/SideStore/TestFlight don't work on the iPad.

## Phases
Done targets (glass-to-glass): cable ≤ 50 ms; wireless ≤ 80 ms median, no stall > 200 ms; 60 fps iPhone, ≥ 30 fps iPad (60 if the A7 allows), iMac ≥ 30 fps at a HiDPI size the M1 can carry.

0. **Smoke test now (≈1 evening, no code, no iMac):** OpenDisplay release on the Air + OpenDisplay from the App Store on the iPhone; prebuilt iOS 12 IPA on the iPad via Sideloadly. Over Lightning and Wi-Fi check: fps (overlay), sharpness, touch, and **what happens when you pull/plug the cable**. AirDrop → Contacts Only.
1. **Measurements (≈1–2 days), with OpenDisplay's own tools:**
   - A7 decode: 2048×1536 @60 vs @30 vs 1536×1152@60 (decbench-style on the iPad).
   - M1 encoder pixel rate: one stream at 5K, 3200×1800, 2048×1536; then iPad + iPhone at once → confirms the budget table.
   - Wireless: `tools/transport` nettest + probe over router Wi-Fi vs AWDL (Mac↔iPhone, Mac↔iPad), receiver on/off router Wi-Fi, router on channel 149 vs another. **This decides whether AWDL is the default or the fallback.**
2. ✅ (2026-12-08, partly) **Fork:** local clones in `opendisplay/` (branch `extra-screen`) and `ios12-client/`. Add p50/p99 latency and link type to the overlay; add latency display to the iOS 12 client.
3. ✅ (2026-12-08, built, untested on devices; delay-based bitrate still to do) **Wireless UDP path:** udpnack (reassembly; NACK after a newer frame or 4 ms silence; re-ask ≤ every 15 ms; keyframe on real loss), rate limit + delay-based bitrate. Router Wi-Fi first (easy A/B against TCP), then AWDL via `includePeerToPeer` + Bonjour (drop OpenDisplay's `awdl*` skip for this path only).
4. **Switching:** only if Phase 0 showed a visible gap — warm standby, keyframe on switch; plug/unplug 50× without a freeze > 200 ms.
5. **Per-device quality:** iPad H.264 low-latency at the rate Phase 1 found; iPhone HEVC; idle sharp keyframe; Sharp-style lossless text tiles if text looks soft. Keyboard for the iOS 12 client if wanted.
6. **Mac receiver** — testable now on any spare Mac. **iMac (when bought):** OpenDisplay Mac receiver on Ventura over TB Bridge; pick the size the M1 carries (5K 1:1 ~20 fps for text, 3200×1800 for ~30–40 fps, 2560×1440 for 60); then wireless.
7. **Later:** nxnative split-screen (HANDOFF §4) on top.

## Top risks
| Risk | Plan B |
|---|---|
| AWDL worse than router Wi-Fi | router Wi-Fi as default, AWDL only without a shared network; cable for games |
| A7 can't decode 2048×1536@60 | 30 fps or 1536×1152@60 upscaled |
| M1 encoder too slow for several receivers | one active receiver at 60, others at 30 / scaled; idle screens cost nothing |
| iMac 5K60 not reachable from the M1 | expected (encoder); use 3200×1800 HiDPI or 2560×1440; a faster sender Mac later lifts it |
| GitHub `macos-15` runner drops Xcode 16 | Sequoia VM in UTM with Xcode 16.4; keep the last good IPA |
| OpenDisplay upstream churn / protocol bump (`updateRequired`) | pin commits; our code lives in one transport module |
| CGVirtualDisplay is a private API → a macOS update can break it | hold macOS updates on the Air while it works; DeskPad / BetterDisplay as reference |
| 7-day re-sign on a free Apple ID | $99/yr account once in daily use |

## Sources
OpenDisplay github.com/peetzweg/opendisplay (README, PROTOCOL.md, research/hevc-m5-2026-09-29, research/transport-2026-09-30, research/portable-core.md, Shared/StreamReceiver.swift, Mac/MacSender.swift) · iOS 12 client github.com/cuongpham1/ipad-iphone-second-monitor-ios12-free (README, .github/workflows/build-ipa.yml) · TargetBridge github.com/swellweb/targetBridge · Sharp github.com/amineross/sharp · github.com/waps2k/imac-display · github.com/seyhmusnas-cmd/ipad-monitor · DeskPad github.com/Stengo/DeskPad · peertalk github.com/rsms/peertalk · moonlight-ios · Apple: includePeerToPeer docs; forums 819926, 751839, 119781, 750541, 787701, 820791, 853218, 831532; developer.apple.com/support/xcode; WWDC21 10158; support.apple.com/112020; adamlovattdevops.github.io/awdl-latency-killer; astropad.com/latency-comparison.
