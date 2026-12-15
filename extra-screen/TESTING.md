# Testing guide — "Apple extra screen app"

Built 2026-12-08. Repo (public since 2026-12-09, GPL-3.0 like upstream): github.com/everthinq/apple-extra-screen, branch `extra-screen`. Code: `~/Projects/imac-display/opendisplay` (fork of OpenDisplay, local branch `extra-screen`, commits `a98a42b` + `b508e96` (review fixes)). Plan: PLAN.md.

## Test order (decided by the user, 2026-12-08)
| # | Receiver | OS | Status |
|---|---|---|---|
| **1** | **iPhone 11 Pro Max** | **iOS 27.2** | **← test first (main focus)** |
| 2 | iPhone 17 (maybe) | iOS 27.2 | optional, after #1 |
| 3 | iPad Air 1 (MD788KN/B) | iOS 12.5.x | ✅ works over USB + router Wi-Fi 2026-12-09 (H.264 2048×1536@60 Best, smooth); ⏰ measure fps/latency |

⏰ **Reminder: the sender in every test is the MacBook Air M1** (macOS 27.2). All Mac-side steps below run on it.

## What's new in this build (what you're testing)
- **Wireless video over UDP with resend requests.** On Wi-Fi the overlay's link label shows **`WiFi·UDP`**. If UDP fails, it falls back to TCP on its own (label `WiFi`).
- **AWDL:** the iPhone is found even when it's not on the same Wi-Fi as the Mac (the link AirDrop uses).
- **Cable is unchanged** (label `USB`): TCP over the Lightning/USB cable, which measured best.
- The apps are named **"Extra Screen"**, so they install next to the App Store "OpenDisplay" without clashing.

## One-time setup (≈15 min)

> **2026-12-15: iPhone dropped, resign job disabled (see HANDOFF).** Free Apple ID: the phone app's signature lasts 7 days and needs Developer Mode on. `./resign.sh` (in `opendisplay/`) rebuilds, re-signs and reinstalls it; a launchd job (`./resign.sh --install-schedule`, 10:00 + 18:00) does it automatically when the phone's signature has < 3 days left.
1. **Apple ID in Xcode** (on the MacBook Air M1): Xcode → Settings → Accounts → **+** → Apple ID. A free account works: the iPhone app then expires every 7 days (reinstall = press Run again).
2. **Team ID:** in Xcode → Settings → Accounts, select your team. Then:
   ```bash
   cd ~/Projects/imac-display/opendisplay
   echo "DEVELOPMENT_TEAM=<your team id>" > .env
   ./generate.sh
   open OpenSidecar.xcodeproj
   ```
   (If you can't find the ID, skip `.env`: in Xcode pick the team under each target → Signing & Capabilities. Running `./generate.sh` again resets that choice.)
3. **Mac sender:** in Xcode select scheme **OpenSidecarMac** → My Mac → **Run** (⌘R). The app is called "Extra Screen Dev" and lives in the menu bar.
   - Grant **Screen Recording** and **Accessibility** (System Settings → Privacy & Security), then **quit it fully (⌘Q) and run it again**. Flipping the switch isn't enough.
4. **iPhone app:** plug in the iPhone, select scheme **OpenSidecariOS** → your iPhone → **Run**.
   - First time on the iPhone: Settings → Privacy & Security → **Developer Mode** → on (it restarts). Then Settings → General → VPN & Device Management → trust your Apple ID.
   - Allow **Local Network** when the app asks (needed for Wi-Fi and AWDL).
5. **On the Mac:** Control Center → AirDrop → **Contacts Only** (or No One). With "Everyone", Wi-Fi pauses ~75 ms twice a second and the picture hitches.
6. On the iPhone: Extra Screen → Settings & Help (or shake the phone) → turn on **Performance overlay**.

## Test checklist (do it for each receiver)
Open a text document and a video side by side on the new screen. For each test, write down from the overlay: **fps, e2e p50/p95 (latency), hitches, link label**.

| Test | How | Expect |
|---|---|---|
| **A. Cable** | iPhone on the Lightning cable (iPhone 17: USB-C) | label `USB`; smoothest, lowest latency |
| **B. Router Wi-Fi** | unplug; Mac and iPhone on the same Wi-Fi | label **`WiFi·UDP`**; small extra latency, no long freezes |
| **C. AWDL** | iPhone: Settings → Wi-Fi → forget/leave the home network but **keep Wi-Fi on**, Bluetooth on. Mac stays as is. | still connects (via AWDL); label `WiFi·UDP` |
| **D. Cable switching** | while streaming, plug in and pull the cable 10× | moves to `USB` and back to `WiFi·UDP`; note how long the picture freezes |
| **E. UDP vs old TCP** | run test B again with UDP off: `defaults write local.extrascreen.mac.debug udpVideoDisabled -bool YES`, restart the Mac app (turn it back on: `defaults delete local.extrascreen.mac.debug udpVideoDisabled`) | label `WiFi`; compare the worst hitches with B |
| **F. Touch** | tap, drag, two-finger scroll on the iPhone | the Mac reacts |

If something looks wrong, send me the Mac log: `~/Library/Logs/Extra Screen Dev/opendisplay.log` (look for lines starting with `video channel`).

## Results — iPhone 11 Pro Max, iOS 27.2 (fill in)
| Test | fps | e2e p50 / p95 (ms) | hitches | label | notes |
|---|---|---|---|---|---|
| A cable | 40 (mac cap 52, mostly static screen) | 16 / 18 | 31 (cumulative) | USB | 0 stalls, rtt 7 ms, encode 12 ms, 2 Mbit/s, 1240×2688 HEVC; landscape works (Orientation Lock was on) |
| B Wi-Fi UDP | ~27 (YouTube is ~30 fps) | 25 / **47** (was ~100 before fix) | ~20–28 per 5 s | WiFi·UDP HEVC | 0 loss. FIX: phone advertised over AWDL → radio hopped off the router channel → p95 ~100 ms. Now AWDL only when the phone has no Wi-Fi network (StreamReceiver path monitor). Router: 5 GHz ax ch52, 960 Mbit/s |
| C AWDL | — | — | — | WiFi (TCP) | ✅ PASSED 2026-12-08: iPhone with no Wi-Fi network connects over awdl0. UDP over AWDL: phone receives datagrams but its replies never reach the Mac (not the firewall — app is permitted) → UDP now skipped on AWDL (TCP, as upstream); root cause open |
| D switching | — | — | — | USB ↔ WiFi·UDP | ✅ PASSED 2026-12-09: 10× each way, switch ~0.1 s, freezes mostly <1 s; once ~5 s (keyframe loss storm after USB→Wi-Fi, open) |
| E Wi-Fi TCP | 56–60 (TCP) vs 55–60 (UDP) | TCP ~23 / 25–29 vs UDP 24 / 27–32 | TCP 3–15 vs UDP 5–29 per 5 s | WiFi vs WiFi·UDP | ✅ 2026-12-09, Best, 60 fps video, clean 5 GHz Wi-Fi: both 0 stalls, 0 loss; TCP slightly smoother (fewer hitches). UDP's edge only shows on lossy/contended Wi-Fi (upstream research). Left udpVideoDisabled=YES (TCP) on the user's Mac. |
| F touch | — | — | — | — | ✅ PASSED 2026-12-09: tap, drag, two-finger scroll work |

## Results — iPhone 17, iOS 27.2 (optional)
Same table as above.

## iPad Air 1 (iOS 12) — ⏰ don't forget
- It works **today over TCP** (cable and Wi-Fi) with this Mac build: the iOS 12 client speaks the same protocol, and the new parts are optional add-ons it simply doesn't ask for.
- Install (done 2026-12-09): `LegacyPadDisplay.ipa` v0.1.1 (copy in `../build/ipad/`) → **Impactor** signed in with a free Apple ID (any Apple ID; the iPad's own iCloud account/password is not needed) → tick only **Auto Refresh** → Settings → General → Profiles & Device Management → Trust. Impactor re-signs automatically when < 3 days left and the iPad is connected; LaunchAgent `local.impactor.tray` starts it hidden at login. Xcode 27 can't see iOS 12 devices, so `resign.sh` can't do the iPad. Source is in `~/Projects/imac-display/ios12-client`.
- Wi-Fi (tested 2026-12-09): unplug, keep iPad + Mac on the same router Wi-Fi, relaunch the app → Mac finds it via Bonjour and extends (TCP). Finder's "Show this iPad when on Wi-Fi" hangs on "Loading…" (macOS 27 vs iOS 12), so Impactor re-signs only on the cable: plug in once in the last 3 days before expiry (or when the app stops opening).
- **Not yet in the iPad app:** the UDP path and AWDL. That's the next build step after the iPhone results (built in GitHub Actions with Xcode 16, since this Mac's Xcode 27 can't target iOS 12).
- Also measure: does it reach 60 fps at 2048×1536, or only ~30? (Overlay isn't in the iOS 12 client; watch for smoothness and note it.)

## Known limits of this build
- Delay-based bitrate adaptation on Wi-Fi isn't in yet (fixed bitrate, as upstream). Planned after the test results.
- The Mac receiver (another Mac / the future iMac as a screen) has the same UDP + AWDL code, untested until there's a second Mac.
- One encoder on the M1: several screens at 60 fps at once won't work (PLAN.md, encoder budget).
- Free Apple ID: the iPhone app expires after 7 days. Press Run in Xcode again.

## Setup gotchas found on the first real install (2026-12-08, iPhone 11 Pro Max)
- Xcode 27 shows **Sign In…** (not +) when no account exists.
- Team ID can be read without clicking: `defaults read com.apple.dt.Xcode IDEProvisioningTeamByIdentifier` → put it in `.env` → `./generate.sh`.
- Keychain prompt "codesign wants to access key" = Mac login password → **Always Allow**.
- Device "unavailable" = no USB data link (replug / data cable), then Developer Mode.
- Xcode stuck on "Debugging…" with nothing on the phone = Apple ID not trusted on the iPhone (Settings → General → VPN & Device Management → Trust). Install without Xcode: `xcrun devicectl device install app --device <UDID> <DerivedData>/Debug-iphoneos/OpenSidecariOS.app`.
- Running another scheme in Xcode stops the Mac app; start it with `open <DerivedData>/Debug/"Extra Screen Dev.app"`.
- ✅ First picture on the iPhone over USB: 2026-12-08 19:55.

- ⏱ 2026-12-08 20:25:29 — user switched Quality Best → **Balanced** (A/B for encoder drops while scrolling). Compare PHONE-STATS before/after this time in the Mac log.

## Fixes from the first iPhone test (2026-12-08, not committed yet)
| Problem | Cause (measured) | Fix | Result |
|---|---|---|---|
| Wi-Fi: p95 ~100 ms, ~4 stalls / 5 s | AWDL advertising/browsing (phone **and** Mac) pulls the radio off the router channel | AWDL only when that device has no Wi-Fi network (`StreamReceiver` + Mac browser path monitors) | p95 19–25 ms, 0 stalls (= cable) |
| Choppy motion, even on test pattern | M1 HEVC encode 10–15 ms with 1 frame in flight → 4–31 skipped frames / 5 s | `maxPendingEncodes` default 2 | 59 fps, 0 skips, 0 hitches, p95 +2 ms |
| Capture | — | — | 59–60 fps (fine) |
Debug knobs: `peerToPeerDisabled` (Mac), `maxPendingEncodes N`, `testPattern -bool true` (all `local.extrascreen.mac.debug`).

## ⏰ Remaining iPhone 11 Pro Max tests (as of 2026-12-08)
- [x] **C. No shared Wi-Fi (AWDL)** — PASSED (over TCP; UDP-over-AWDL bug open) — most important: AWDL is now used only when a device has no Wi-Fi network, so verify it still connects (iPhone: forget the network, keep Wi-Fi on).
- [x] **D. Cable switching** — PASSED (one ~5 s freeze, keyframe-storm bug open)
- [x] **E. UDP vs TCP** — done: TCP ≥ UDP on clean Wi-Fi
- [x] **F. Touch** — PASSED
Then: iPhone 17 (optional) and ⏰ iPad Air 1.

## ⏰ Next (2026-12-08 late): Wi-Fi burst test — after the cable fix
Wi-Fi is clean, then 20–30 s bursts of p95 ~100 ms (radio hopping, app's AWDL already off). Test with: Mac AirDrop **No One** + Handoff off + AirPlay Receiver off; iPhone AirDrop **Receiving Off** + Handoff off → 1 min 60 fps video → compare.

- ✅ 2026-12-08 23:39 cable re-test (60 fps video, Balanced): 59 fps, e2e p50 17 / p95 18–20 ms, 0 stalls, 0 encoder skips, hitches 2–4 per 5 s. Cable needed a firm replug (no USB data before).

## Wi-Fi burst test result (2026-12-09 00:18)
- AirDrop/Handoff/AirPlay off: **no help** (Best, 10–17 Mbit/s video: p95 ~110 ms, 5–8 stalls / 5 s, 0 loss).
- Balanced (10 Mbit/s cap): p95 21–28 ms, 0 stalls, 57–60 fps (one 130 ms blip). But this run's bitrate was low (0.7–1.7 Mbit/s), so not a clean A/B.
- Hypothesis: big frame bursts at high bitrate queue on Wi-Fi. ⏰ NEXT: clean A/B at equal content, then pacing (spread a frame's datagrams) + delay-based adaptive bitrate (PLAN.md).
- Uncommitted: test-C discovery fix (two browsers) + TCP on AWDL.

- 🔧 2026-12-09 00:24 FIX (commit d4da4f9): capture re-attached 3× (3 freezes) after every display start/rotation/quality change — SCK height 620.0000000000001 vs 620.0 compared exactly (CaptureSourceCheck, upstream #391). Now ±0.5 pt; verified 0 re-attaches after restart. Other occasional freezes: cause not found yet (no log events on Mac or phone; network fine at those moments).

- ✅ 2026-12-09 00:44 Wi-Fi, Safari 60 fps video, Balanced: **59–60 fps steady, 0–1 hitches, 0 stalls, e2e p50 25 / p95 28–32 ms, 0 skips**. The 45–55 fps before was Chrome dropping frames itself (Stats for nerds "Dropped frames" rose on the MacBook screen too). Use Safari for video.

- ⚠️ Gotcha (2026-12-09): Dock stopped popping up at the bottom after ~130 virtual-display add/removes in one day (Dock process 3 days old) — macOS kept it on a vanished screen. Fix: `killall Dock` (relaunches at once). Not an app bug; if it recurs after few display changes, investigate. Similar-looking but normal: with the device screen placed BELOW the Mac, the cursor slides onto it instead of hitting the bottom edge.
- ⚠️ Gotcha: `xcodebuild test ... CODE_SIGNING_ALLOWED=NO` with the default DerivedData overwrites the signed "Extra Screen Dev.app" with an ad-hoc copy → macOS drops Screen Recording/Accessibility. Run tests ONLY with `-derivedDataPath ../build/dd` (or rebuild signed afterwards).

## Test D — cable switching (2026-12-09 01:16–01:20)
- 10× plug/unplug: switch itself ~0.1 s each way; user: "mostly under 1 s, very smooth"; once ~5 s freeze (USB→Wi-Fi).
- Cause found: after switching to Wi-Fi, a keyframe at Best (~250 datagrams in one burst) lost packets → phone asked again → storm (24–29 lost, ~400 NACKs, 54–72 Mbit/s spikes). Also a stray old UDP flow asked for keyframes 4×/s for 2 s after switching to USB.
- ❌ Tried (01:25) and REVERTED (01:33): Mac UDP pacing (24 datagrams/ms) + phone keyframe guards. Loss stayed (~316 NACKs / 24 lost per switch) and the user saw 10 s and ~60 s freezes (Mac log silent 01:28:38–01:29:41). Back to commit 26dcca5 behaviour.
- Next idea (unverified): loss on big keyframes may be the iPhone not draining its UDP socket fast enough (receive on the same queue as decoding) — measure before fixing. Simplest mitigation: Quality Balanced (smaller keyframes).

## Auto TCP/UDP (2026-12-09 01:52, commit 51ecf9e)
- `Mac/TransportPolicy.swift`: Wi-Fi starts on TCP; 2 bad 5 s windows (e2e95 > 60 ms, ≥3 stalls or ≥5 net drops) → UDP; 60 s clean UDP (0 lost, 0 stalls, e2e95 < 40) → TCP; ≥30 s between switches; static windows (fps < 10) ignored. Override: `defaults write local.extrascreen.mac.debug videoTransport udp|tcp|auto`.
- Live test with `networkQuality` flooding Wi-Fi (01:52:16–48): TCP e2e95 43 → 62 → **209 ms** → switched to UDP at 01:52:29 → UDP 48/41 ms during the flood, 27–31 after → back to TCP at 01:53:45. ✅

## Review fixes (2026-12-09 02:00-02:28, commit 6f584e5)
- 10 review findings fixed (5 s stats totals, discovery union, AWDL advertise while idle + TCP-only re-advertise, AWDL detection by %awdl scope, receiver stop/retry loop, UDP back-off, per-session policy, Ethernet+Wi-Fi Mac, doc comment, launch restart).
- Recalibrated from live data: stalls per 5 s are 0-9 on clean Wi-Fi (content) → stalls count only with e2e95 > 40; first 2 windows of a session ignored (startup e2e95 70-90 caused a false switch).
- Live: re-advertise keeps the session (p95 26-28 ms on TCP); flood 02:26:38 → UDP at 02:26:52 (TCP p95 140) → UDP 30-50 ms → back to TCP 02:28:08. ✅
- Not tested live: client-isolated / different-network Wi-Fi discovery (needs a second network).

## Review #2 fixes (2026-12-09 02:30-02:47, commit 5a6128e)
- 9 findings fixed (receiver `listening` gate for sleep/stop, roam keeps session, swap/retry races, tick retain, stats reset; Mac leaveAWDL, AWDL fallback after a failed router dial, queue-confined dialPeerToPeer).
- Live lock test found an UPSTREAM bug: iOS 27 reports the scene active 0.14 s after locking → listener re-armed → Mac reconnected to a locked phone. Fixed (ignore activations within 1.5 s of the lock signal).
- Live: p95 27 ms on router Wi-Fi; lock → Mac display down, stayed dark 80 s; unlock → reconnected in 2 s. After an app restart the Mac fell back to AWDL (router dial failed), landed on awdl0, and moved to en0 4 s later. ✅

## Review #3 (2026-12-09 ~03:00)
- Café / client-isolated Wi-Fi support DROPPED (owner uses the cable there): no idle AWDL advertising, no router→AWDL dial fallback, no AWDL→router migration. Back to: phone AWDL only with no Wi-Fi interface (test C).
- Fixed: quick unlock within 1.5 s (unlock notification bypasses the bounce filter; scenePhase bounce re-checked when the window ends); a connection non-ready > 5 s no longer counts as a session; activation during a sleep close re-arms after it; ensureListening skips during a TCP-only restart; superseded dial states ignored; pathUsesAWDL cleared on reconnect.
- Live: Wi-Fi p95 29-31 ms; lock 21 s → reconnect 3 s after unlock; quick lock 2.2 s → reconnect 3 s after unlock. ✅

## Upstream PR work (paused 2026-12-09 ~03:50)
- Lock-bounce fix opened upstream as peetzweg/opendisplay#562 (PR build passed both lock tests 12-09; fork app reinstalled).

## Sound: Mac / Both / Device (2026-12-09 16:52–16:59, iPhone 11 Pro Max, commit a78ae76)
- Build: upstream audio PR #274 (typed frames pv 4, AAC 48 kHz stereo 128 kbps) + fork picker "Sound plays on" in the Mac panel (under Quality); Core Audio tap, macOS asks once for system-audio recording.
- ✅ Both: Mac + iPhone play. ✅ Device: Mac silent, iPhone plays. ✅ Mac: back to Mac only. ✅ Lock the iPhone in Device → Mac sound back within ~2 s (tap stops 1.5 s after the receiver is gone).
- Log: ~47 audio packets/s, 0–7 underruns per 5 s, buffer target 6–8 packets, avSkew ≈ −20 ms (sound slightly ahead of the picture); kept working across USB → Wi-Fi and TCP → UDP video.
- ⏰ TODO: **Both is out of sync** — the iPhone lags the Mac by its jitter buffer + network (≈ 0.1–0.2 s). Fix idea: in Both, mute the Mac too and play the tapped audio locally, delayed by the receiver's aE2e50 + buffer.
- ✅ iPad Air 1 (2026-12-09 17:10, iOS 12 app 0.2.0, commit f7d9cb0): `framing: tagged (receiver pv 4)`, Device mode plays on the iPad, Mac silent; back to Mac OK. Install: download the `LegacyPadDisplay-ipa` artifact from the "Build iOS 12 IPA" workflow → Impactor (Auto Refresh only). Lock in Device → Mac sound back after ~5–7 s (no `sleeping` from the old app, on purpose).

## Review fixes + Dock rescue (2026-12-09 17:55–18:17, commits 14504b7 + 1fd136c)
- Session code review (10 findings) fixed in 14504b7: mute paces playback (volume 0), silent AAC frames sent, stale player completions ignored, drain timer idles, SCK path sliced, encoder copy/format checks, drop counter on queue, < 14.2 no needless restart; iOS 12 app 0.2.1 (connection callbacks, watchdog stops audio) + GPL note in ios12-client/README.
- Installed: Mac app, iPhone app, iPad 0.2.1 (Impactor). ✅ Device on iPhone + iPad, pause 10 s → sound back at once.
- ✅ Dock rescue (`Mac/DockRescue.swift`): `killall Dock` 1.5 s after any display is removed (debounced) and 2 s after quitting with devices connected. Verified: Disconnect iPad → log "dock rescue … restarting the Dock", Dock process restarted 18:17:18 (invisible with auto-hide). Closing the iPad app keeps the virtual display (no removal → no restart). Off: `defaults write local.extrascreen.mac.debug dockRescueDisabled -bool YES`.
- ✅ Dock rescue on display ADD (2026-12-09 19:20, b02b451): Dock clicks stopped raising apps after the iPad screen was re-created (18:30:45) right after a removal-rescue — nothing restarted the Dock. Now any display add also triggers it. Verified: relaunch → iPad reconnected over Wi-Fi → log "dock rescue: a display was added — restarting the Dock" 1.7 s after "virtual display created".
- ✅ Dock rescue twice (2026-12-09 19:35): Dock clicks broke again after the single 19:20:30 restart (1.5 s after the add = too early). Now two restarts per change, +1.5 s and +6 s. Verified: relaunch → iPad reconnected → log "restarting the Dock (+1.5s)" 19:35:17 and "(+6.0s)" 19:35:21.
