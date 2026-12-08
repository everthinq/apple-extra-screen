# Testing guide — "Apple extra screen app"

Built 2026-12-08. Repo (private): github.com/everthinq/apple-extra-screen, branch `extra-screen`. Code: `~/Projects/imac-display/opendisplay` (fork of OpenDisplay, local branch `extra-screen`, commits `a98a42b` + `b508e96` (review fixes)). Plan: PLAN.md.

## Test order (decided by the user, 2026-12-08)
| # | Receiver | OS | Status |
|---|---|---|---|
| **1** | **iPhone 11 Pro Max** | **iOS 27.2** | **← test first (main focus)** |
| 2 | iPhone 17 (maybe) | iOS 27.2 | optional, after #1 |
| 3 | iPad Air 1 (MD788KN/B) | iOS 12.5.x | ⏰ **reminder: test this too** (see "iPad" below) |

⏰ **Reminder: the sender in every test is the MacBook Air M1** (macOS 27.2). All Mac-side steps below run on it.

## What's new in this build (what you're testing)
- **Wireless video over UDP with resend requests.** On Wi-Fi the overlay's link label shows **`WiFi·UDP`**. If UDP fails, it falls back to TCP on its own (label `WiFi`).
- **AWDL:** the iPhone is found even when it's not on the same Wi-Fi as the Mac (the link AirDrop uses).
- **Cable is unchanged** (label `USB`): TCP over the Lightning/USB cable, which measured best.
- The apps are named **"Extra Screen"**, so they install next to the App Store "OpenDisplay" without clashing.

## One-time setup (≈15 min)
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
| A cable | | | | | |
| B Wi-Fi UDP | | | | | |
| C AWDL | | | | | |
| D switching | | | | | freeze length: |
| E Wi-Fi TCP | | | | | |
| F touch | | | | | |

## Results — iPhone 17, iOS 27.2 (optional)
Same table as above.

## iPad Air 1 (iOS 12) — ⏰ don't forget
- It works **today over TCP** (cable and Wi-Fi) with this Mac build: the iOS 12 client speaks the same protocol, and the new parts are optional add-ons it simply doesn't ask for.
- Install: download `LegacyPadDisplay.ipa` from github.com/cuongpham1/ipad-iphone-second-monitor-ios12-free/releases → Sideloadly → your Apple ID → trust on the iPad. Source is in `~/Projects/imac-display/ios12-client`.
- **Not yet in the iPad app:** the UDP path and AWDL. That's the next build step after the iPhone results (built in GitHub Actions with Xcode 16, since this Mac's Xcode 27 can't target iOS 12).
- Also measure: does it reach 60 fps at 2048×1536, or only ~30? (Overlay isn't in the iOS 12 client; watch for smoothness and note it.)

## Known limits of this build
- Delay-based bitrate adaptation on Wi-Fi isn't in yet (fixed bitrate, as upstream). Planned after the test results.
- The Mac receiver (another Mac / the future iMac as a screen) has the same UDP + AWDL code, untested until there's a second Mac.
- One encoder on the M1: several screens at 60 fps at once won't work (PLAN.md, encoder budget).
- Free Apple ID: the iPhone app expires after 7 days. Press Run in Xcode again.
