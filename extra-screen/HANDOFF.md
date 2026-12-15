# Second display (iPhone / iPad / iMac) + split-screen co-op — HANDOFF

Status (2026-11-30): research only. No iMac bought yet. Nothing built.
**2026-12-09 (later): iPhone tests A–F done + adaptive TCP/UDP on Wi-Fi + two code-review rounds fixed (switching recalibrated on live 5 s data; lock/unlock verified live; review #3: café Wi-Fi support dropped, simple AWDL rule kept); next = iPad Air 1.** **2026-12-09 (end): iPad Air 1 runs as a screen over USB (prebuilt iOS 12 IPA, Impactor-signed, auto re-sign on); Wi-Fi tested OK too; next = measure iPad fps/latency, then port UDP/AWDL/adaptive to the iOS 12 client.** **2026-12-09 (night): SOUND done — "Sound plays on: Mac / Both / Device" (upstream audio PR #274 + Core Audio tap) works on iPhone + iPad Air 1 (iOS 12 app 0.2.1 now in the repo's `ios12-client/`, built by GitHub Actions); code-review fixes in; stuck-Dock fix (auto `killall Dock`). Last commit 1fd136c. Next = iPad fps/latency + UDP/AWDL port.** **Both-mode sync: no zero-delay fix exists (device always lags: encode + network + jitter buffer; best case ~30–50 ms = still an audible echo). Only real fix = delay the Mac to match (mute Mac, play tapped audio locally delayed by the receiver's aE2e50) → both ~0.1–0.2 s late, Mac sound trails its screen. PARKED 2026-12-09: user said don't build; build only if asked.**

## ✅ Upstream PR open (2026-12-09) — iOS 27 lock bounce · iPad Air 1 WORKS (USB + Wi-Fi) · NEXT = iPad measure + port UDP/AWDL

- PR: https://github.com/peetzweg/opendisplay/pull/562 (from everthinq:fix/ios-lock-bounce, worktree ../pr-lock, commit 3a0723e).
- Hardware test on the PR build (USB): both lock tests passed — bounce ignored at +0.16 s, Mac stayed asleep while locked, reconnected on unlock.
- Review round 1 (4 findings) fixed in commit bd0a8d1 (protected-data gate, systemUptime window, unlock clears lock); re-tested on hardware, PR body updated.
- Fork now uses the same code: iOS/LockBounce.swift + tests, lock section of OpenSidecarPhoneApp.swift identical to the PR. Committed + pushed 6234f20 (12-09 ~11:00); lock test on the fork app passed (long + quick lock).
- The phone runs the normal fork app (bundle local.extrascreen.ios) again.
- PR state: waiting for upstream review. Nothing else pending on it.
- Build gotchas: tests target is `OpenSidecarMacTests` (not MacTests); signed iOS builds need `DEVELOPMENT_TEAM` from `.env` (`set -a; . ./.env`), PR builds go to ../build/dd-pr-ios.
- **iPad Air 1 Phase 0 (2026-12-09): WORKS over USB.** iPad on iOS 12.5.7, unmodified prebuilt IPA (cuongpham1 v0.1.1, `build/ipad/LegacyPadDisplay.ipa`) + our fork's Mac app as-is → "Extending to iPad (2048×1536)", H.264 60 fps Best 18 Mbps. Install path: Xcode 27 does NOT list iOS 12 devices (not even ineligible) → can't register the iPad without a password; used **Impactor** (MIT, `brew install --cask impactor`, archived upstream 12-04, brew disables 2027-12-07) signed in with a free Apple ID (any Apple ID; the iPad's own iCloud account/password is irrelevant). Re-sign is AUTOMATIC: installed with Impactor's "Auto Refresh [BETA]" (only that option ticked) → entry in ~/.config/PlumeImpactor/accounts.json `refreshes` (copy in refresh_store/); Impactor checks every 3 min and re-signs when < 3 days left AND the iPad is connected (USB, or Wi-Fi if "Show this iPad when on Wi-Fi" is on); failure = Mac notification. First due 2026-12-13 11:27 UTC (signature until ~12-16). Impactor 2.7.3 has no start-at-login setting → own LaunchAgent `~/Library/LaunchAgents/local.impactor.tray.plist` (`open -g -j -a Impactor`, RunAtLoad). Don't read accounts.json raw (holds an Apple session token). Docs commit 7e9d648 pushed; end of 12-09 session: iPad + iPhone both connected-capable, both auto re-sign. `ideviceinstaller`/libimobiledevice installed (pairing OK). Mac log shows a harmless "unknown control message type: pong" from the legacy client. **Wi-Fi WORKS too (12-09 15:18): unplugged → Mac found it via Bonjour on en0 (router Wi-Fi, TCP), same H.264 2048×1536 @60 Best 18 Mbps; Finder's "Show this iPad when on Wi-Fi" hangs on "Loading…" (iOS 12 vs macOS 27) → skipped, so Impactor re-sign needs the cable (EnableWifiConnections unset; could set via pymobiledevice3).** Next: measure fps/latency, then port UDP/AWDL/adaptive to the iOS 12 client.
- **Sound on the device (2026-12-09, commits a78ae76 + f7d9cb0):** upstream PR #274 (audio) applied + fork picker "Sound plays on: Mac / Both / Device" (`Mac/SystemAudioTap.swift`, Core Audio process tap, mutedWhenTapped for Device; tap only while a pv-4 receiver is connected; stops 1.5 s after it's gone). Review found 4 bugs (untagged audio frame on reconnect, IOProc on the stop queue, dead tap after failed rebuild, headset input buffer), all fixed. iPhone hardware test passed all 4 checks; iPad Air 1 with the iOS 12 app 0.2.0 (repo folder `ios12-client/`, GitHub Actions build) works too. Review fixes 14504b7 (iPad 0.2.1). **Dock rescue** (Mac/DockRescue.swift): `killall Dock` 1.5 s after a display is removed and after quitting — fixes the stuck Dock; verified. **12-09 19:20 (b02b451): also after a display is ADDED** — Dock clicks stopped raising apps after the iPad screen was re-created right after a removal-rescue (log 18:30:45, no restart); verified: reconnect → "dock rescue: a display was added". **12-09 19:35: one restart 1.5 s after an add was too early (Dock clicks broken again after 19:20) → now TWO restarts, +1.5 s and +6 s; verified in log.** Both-mode sync: no zero-delay fix exists (device always lags: encode + network + jitter buffer; best case ~30–50 ms = still an audible echo). Only real fix = delay the Mac to match (mute Mac, play tapped audio locally delayed by the receiver's aE2e50) → both ~0.1–0.2 s late, Mac sound trails its screen. PARKED 2026-12-09: user said don't build; build only if asked.
- **Free Apple ID = 7-day signature (2026-12-09).** Developer Mode must stay on (user won't pay for a dev account). `opendisplay/resign.sh` rebuilds, re-signs and reinstalls the phone app (`./resign.sh`); a launchd job `local.extrascreen.resign` (10:00 + 18:00, `--auto`) does nothing until the signature ON THE PHONE has < 3 days left (expiry + device saved in ../build/dd-ios/installed-* only after a successful install; missing = re-sign; prefers the last phone), then deletes the cached profile (Xcode reuses it otherwise), rebuilds into ../build/dd-ios, installs without launching and shows a Mac notification. Log: `~/Library/Logs/Extra Screen Dev/resign.log`. Off: `./resign.sh --remove-schedule`. All paths tested after a review (fixes: failed install no longer hides an expiring phone; 6 tries instead of 2; last phone preferred), incl. a launchd-started forced renewal (keychain OK). Current signature valid until 2026-12-16; first scheduled renewal 12-13 18:00. Commits 28b2d78 (script) + 2ea98a7 (review fixes), pushed. End of 12-09 session: phone app restarted, Mac + phone connected (HEVC 60 fps Best); nothing pending except waiting for PR #562 review.
- **12-10: asked about 32-bit iPads (mini 1 A1432 iOS 9, iPad 4 A1459 iOS 10.3.3): yes, ~1 day port (Xcode 13 in a macOS 12 VM, no Metal, maybe no Network.framework); NOT started, details PLAN.md §Devices.**
- Capture-rounding PR skipped: duplicate of upstream #413 / #507. Commenting on #507 with our data needs the owner's OK.
- If upstream asks for changes: edit in ../pr-lock, commit, `git push fork fix/ios-lock-bounce` (separate calls). Never push to peetzweg directly.

## 1. Goal
- Own "DisplayBridge": use the user's **iPhone 11 Pro Max, iPad Air 1 (MD788KN/B, owned, iOS 12) or a used 27" 5K iMac** as a second display for the MacBook Air M1 — as efficiently as possible (any language/tech).
- Links: cable AND wireless (AWDL), automatic switching.
- Built per OS, not per device: one macOS receiver (any iMac/MacBook/Mac mini) + one iOS receiver (any iPhone/iPad); iPad Air 1 = same source, legacy iOS 12 build.
- Later: own fork/feature — split-screen co-op games (nxnative) with player 1 on the Mac screen and player 2 on the second screen.
- **Full build plan: PLAN.md.**

## 2. Which iMac (decided constraints)
- Must be 27" 5K. 24" (M1+) rejected by the user.
- User wants NO adapters (no Thunderbolt 2 → TB3 adapter, no USB-C Ethernet adapter).

| Model | Ports | Used price (rough) | Notes |
|---|---|---|---|
| Late 2014 (iMac15,1) | TB2 | $150–250 | needs adapter; sRGB only (no P3); M290X/M295X GPU overheating risk; max Big Sur |
| Late 2015 (iMac17,1) | TB2 | $200–300 | needs adapter (+$49); P3; max Monterey; best value if adapter accepted |
| **2017 (iMac18,3)** | **TB3** | $300–500 | **cheapest adapter-free 5K**; max Ventura (13) |
| 2019 / 2020 | TB3 | sometimes close to 2017 | same setup; **also works natively via Apple's AirPlay to Mac as an extended display (no app; 2017 not supported; 5K quality/latency unverified)** |

- User found 2017 at ~$450–500 ("a lot for a screen"). Tip: base 2017 with 1TB HDD sells cheaper; specs irrelevant for display use.
- Before buying: inspect panel (burn-in, edge stains, dead pixels).
- Cable: Thunderbolt 3/4 or USB4 rated 40 Gb/s (not a USB-C charging cable).
- Desk: stand depth 20.3 cm, 65 × 51.6 cm — same as a monitor; tilt only (VESA kit for height).
- Power (estimates, unmeasured): iMac as display ~60–90 W vs ASUS PA27JCV ~25–35 W → ~$15–30/yr extra.

### Alternatives considered (27" 5K monitors, rough prices from memory)
Kuycon G27P ~$500–600 · ASUS ProArt PA27JCV ~$700–800 · Samsung ViewFinity S9 ~$800–1,300 · BenQ PD2730S ~$900 · LG UltraFine 5K used ~$350–500 · Apple Studio Display $1,599. 27" 4K (~$250) = 163 ppi, softer text on macOS.

## 3. Software options

### DisplayBridge (https://displaybridge.app/) — paid, $29 once, 7-day trial, license only on sender
- Sender macOS 13+; receiver macOS 13+, or Legacy Receiver on 10.15.4+ (2012–2015 iMacs).
- Transport: direct Thunderbolt 3/4/5 / USB4, or direct gigabit Ethernet. Never Wi-Fi.
- 5K 60 Hz on 27" 5K iMacs 2014–2020 and iMac Pro.
- Already has: audio (Mac / iMac / both), iMac webcam+mic+speakers for calls (v1.5), brightness + volume sliders, keyboard/mouse sharing with hotkeys and gestures, several iMacs at once, extend/mirror, auto-reconnect, screen-off, Lower latency (~25 ms) and 10-bit options.
- Not listed: clipboard/file drag, single-window streaming, split-screen, Wi-Fi, Windows/Linux, iPad. No DRM video (Netflix etc. black).

### TargetBridge (https://github.com/swellweb/targetBridge) — free, MIT, 371★, last push 2026-11-23 — ⚠️ UNVETTED 10-second find; see §5 step 0
- Sender: Swift (`TargetBridge-Sender/TBDisplaySender/`, main logic in `TBDisplaySenderService.swift` ~170 KB). Receiver: C/ObjC (`TargetBridge-Receiver/TBReceiverC/src/`, `main.c`, `display.c`, `decoder.c`, `net.c`).
- Has: mirror/extend, multiple receivers, audio relay, Input Dockstation (kbd/mouse + text clipboard sync), brightness/volume/Night Shift/True Tone, experimental Network Link (Ethernet/Wi-Fi), H.264/HEVC per receiver, 2560×1440 → 5120×2880 profiles; **5K 48 recommended, 5K 60 experimental**.
- ⚠️ Pre-built receiver needs **macOS 14 Sonoma** (Intel). 2015/2017 iMacs officially stop at Monterey/Ventura → build receiver from source (targets macOS 11; packaging issue #167) or OpenCore Legacy Patcher to get Sonoma.
- Maintainer paused new features (health) → expect to maintain own fork.

### Found 2026-12-08 (details + sources in PLAN.md)
- **OpenDisplay** (github.com/peetzweg/opendisplay, GPL-3, 6.8k★, active): Mac sender (macOS 14+) + iPhone/iPad receiver (iOS 15+) + Mac receiver (macOS 12+). usbmuxd/TB Bridge/Ethernet/Wi-Fi, TCP only, skips AWDL, 5K ≈ 30 fps. **Chosen base.** (Found by research — not the repo the user sent; the user sent TargetBridge, now borrow-only because OpenDisplay already covers iPhone/iPad/Mac receivers, runs on macOS 12 and has an iOS 12 client.)
- **cuongpham1/ipad-iphone-second-monitor-ios12-free** (MIT): iOS 12 receiver for OpenDisplay, runs on iPad Air 1; prebuilt .ipa. **Base for the iPad.**
- Borrow from: TargetBridge (5K/TB tuning), Sharp (lossless text tiles), waps2k/imac-display (2017 5K iMac + Ventura reference), seyhmusnas-cmd/ipad-monitor (backpressure, idle keyframe).
- Apple native: no iOS app to view/control a Mac; Sidecar = iPad only and not Air 1, never iPhone; AirPlay to Mac = Mac→Mac extended display for MacBook 2018+/iMac 2019+/Mac mini 2020+ only.

### How these apps work (inferred)
Virtual display on sender (private `CGVirtualDisplay`) → ScreenCaptureKit capture → VideoToolbox HEVC/H.264 hardware encode (raw 5K60 ≈ 28 Gb/s, so must compress) → direct link (Thunderbolt Bridge IP / Ethernet) → receiver hardware decode → fullscreen Metal.

## 4. Split-screen co-op idea (nxnative)
- nxnative (https://github.com/seedds/nxnative, MIT): the user's own Switch games run natively on Apple silicon Macs (macOS 26.6+, Xcode 27.2); Horizon HLE host + NVN→Metal. Per-game profiles in `dm/games/<titleid>/` (with optional `patches.py`). Not an emulator.
- Plan (crop version, moderate effort): TargetBridge makes the iMac an extended display (unchanged) → in nxnative's present/Metal layer add an option that opens a 2nd fullscreen window on the iMac display and draws one half of each frame there, the other half in the main window → TargetBridge streams it like any desktop.
- Limits:
  - Only for games with real split-screen (e.g. Mario Kart World). Shared-screen co-op (Mario Wonder, Kirby, 3D World) can only be mirrored.
  - Each half is ~960×1080 (at 1080p) upscaled to 5K → soft.
  - Aspect: top/bottom split half = 32:9, side-by-side half = 8:9 → stretching to 16:9 distorts 2×; otherwise black bars.
  - iMac player sees ~25–40 ms extra latency (fine for casual co-op).
  - Controllers stay on the main Mac.
- Proper 16:9 view per player = per-game camera/viewport patching (reverse-engineering) → hard; only for a favourite game.

## 4b. Transport decision (2026-12-02): cable + wireless (AWDL)
- User decided: support **both** links.
  - **Thunderbolt Bridge cable:** best quality and latency; preferred when it's plugged in.
  - **AWDL wireless** (Apple Wireless Direct Link, the peer-to-peer Wi-Fi AirDrop runs on, interface `awdl0`). AirDrop itself only sends files, so it's not used.
- Switch automatically and smoothly between the two (cable plugged/unplugged). Option: send over both at once for redundancy or extra bandwidth.
- AWDL details below.
- How: Network.framework with `includePeerToPeer = true` + Bonjour discovery (the same path Sidecar and Continuity use). No router needed.
- Fits: compressed 5K60 HEVC ≈ 50–150 Mb/s; the 2017 iMac's 802.11ac (3×3) should give several hundred Mb/s in practice.
- Risks to design for:
  - Latency spikes: AWDL hops channels, and sharing the radio with a normal Wi-Fi connection makes it worse.
  - Dropouts.
  - Expect more latency than a cable.
- Must-haves:
  - UDP, not TCP.
  - Adaptive bitrate.
  - Forward error correction or fast keyframe recovery.
  - Low-latency VideoToolbox settings (no B-frames, small GOP or intra-refresh).
  - Measure jitter early.
- No existing app found that does 5K iMac-as-display over AWDL (DisplayBridge: never Wi-Fi; TargetBridge Network Link is experimental) → include this in the §5 step 0 repo research.

### AWDL bandwidth (estimates, 2026-12-02/03)
- Mac (MacBook Air M1, probable sender, Wi-Fi 6 2×2) ↔ iMac 2017 (Wi-Fi 5 3×3) over AWDL, no router: max 867 Mb/s (limited to 2 streams by the Air); real ~300–500 Mb/s, less if either is also on normal Wi-Fi. 5K60 HEVC needs ~50–150 Mb/s → 2–3× headroom. Bandwidth is fine; latency spikes and dropouts are the real risk.
- The user's internet speed test (660 down / 65 up) is irrelevant to AWDL (internet path, not Mac↔iMac).
- Rough pre-test now: AirDrop a 1–2 GB video iPhone 11 Pro Max → Air and time it (AirDrop runs over AWDL). Real test with the iMac: iperf3 over AWDL and over the cable, plus jitter.

## 4c. Other facts checked
- **No video input on any 5K iMac** (2014–2020), no Target Display Mode → an Xbox can't connect over HDMI. Workarounds: USB HDMI capture card ($15–30 cheap ~50–100 ms; Elgato HD60 X ~$150 ~30–50 ms; it's an adapter) or Xbox Remote Play (xbox.com/play in Chrome or Edge / OneCast, ~50–100 ms). Max 1080p/4K upscaled.
- **Screens:** all 27" 5K 218 ppi P3. 2015 ~350 nits 8-bit · 2017/2019 500 nits 10-bit dithered · 2020 adds True Tone + optional nano-texture (used $600–900). 24" M1: 4480×2520 218 ppi, ~79% of the area, 500 nits, True Tone, Wi-Fi 6, latest macOS, ~$500–700 used (rejected: too small). → **2017 remains the sweet spot** for our own app; if a 2019/2020 is close in price, it also works with Apple's AirPlay to Mac without any app (2026-12-08).

## 5. Next steps
**Superseded by PLAN.md §Phases (2026-12-08).** Repo research (step 0 below) is DONE → OpenDisplay + iOS 12 client. Phase 0 smoke test (iPhone + iPad, no iMac needed) can run now. Old list kept for history:
0. ~~FIRST, before building: research alternative repos.~~ (done 2026-12-08) TargetBridge was just the first repo the user found in 10 seconds — not a vetted choice. Survey open-source "iMac as display / Target Display Mode replacement / virtual display streaming over Thunderbolt" projects (GitHub search, Reddit, HN, MacRumors forums), compare activity, license, receiver macOS support (old Intel iMacs!), latency/5K60, code quality, and pick the base on evidence.
   - **Language/stack is NOT fixed to Swift/ObjC.** Pick whatever squeezes the most performance — fps, latency, bandwidth/compression efficiency (e.g. C/C++/Rust/Zig hot paths, Metal compute, zero-copy IOSurface/CVPixelBuffer paths, hardware HEVC/ProRes/AV1-where-available, custom low-latency transport over Thunderbolt Bridge such as raw UDP/RDMA-style instead of TCP). Swift/ObjC only where Apple APIs force it (CGVirtualDisplay, ScreenCaptureKit, VideoToolbox bindings). Benchmark before committing.
1. Buy: 2017 27" 5K (adapter-free) or 2015 + Apple TB3→TB2 adapter (cheaper). Check panel.
2. Try DisplayBridge 7-day trial and TargetBridge; decide which to base on.
3. If TargetBridge: get receiver running (build from source or OpenCore → Sonoma).
4. Prototype the nxnative 2-window crop on one split-screen game; tell Claude the exact Mac + iMac models/macOS versions.

## 2026-12-12 — Mac app installed in /Applications + starts at login
- Signed app: `/Applications/Extra Screen Dev.app` (copied from default DerivedData). Open via Spotlight "Extra Screen" or `open -a "Extra Screen Dev"`.
- Login item: `~/Library/LaunchAgents/local.extrascreen.app.plist` (`open -g -a "Extra Screen Dev"`, RunAtLoad). Off: `rm` that plist.
- Rebuild signed WITHOUT opening Xcode (from opendisplay/): `set -a; source .env; set +a; xcodebuild -project OpenSidecar.xcodeproj -scheme OpenSidecarMac -configuration Debug -allowProvisioningUpdates DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" build`, then copy the .app from DerivedData to /Applications.
- ⚠️ NEVER launch `build/dd/.../Extra Screen Dev.app` (unsigned test copy): no Screen Recording → no extra display. Always the signed /Applications copy.

## 2026-12-15 — iPhone dropped
- Owner no longer uses the iPhone (screen too small). Only the iPad (Impactor) is kept.
- Daily re-sign job `local.extrascreen.resign` unloaded; its plist moved to `~/Projects/imac-display/local.extrascreen.resign.plist.disabled` (move back to `~/Library/LaunchAgents` + `launchctl bootstrap gui/$(id -u) <plist>` to restore). `resign.sh` kept in the repo, unused.
- Last manual run failed anyway: Xcode had no Apple ID signed in ("No Accounts"); add one in Xcode → Settings → Accounts if the iPhone ever comes back.
- Phone cleanup (owner): delete the app, Developer Mode off (no restart when turning it off — only turning it on restarts).
