# iPad app for iOS 12 (fork)

The receiver for old iPads stuck on iOS 12 (tested: iPad Air 1, iOS 12.5.7).
Based on [cuongpham1/ipad-iphone-second-monitor-ios12-free](https://github.com/cuongpham1/ipad-iphone-second-monitor-ios12-free)
v0.1.1 (MIT, see LICENSE), with the fork's additions:

- **0.2.0: sound.** Speaks protocol 4 (tagged frames) and plays the Mac's
  audio ("Sound plays on: Device / Both" in the Mac app). The audio files
  (`FrameCodec`, `AudioPacket`, `AudioJitterBuffer`, `AudioPlayer`) are copies
  of `../Shared/` — keep them in sync.

Build: Xcode 27 can't target iOS 12, so GitHub Actions builds it with Xcode 16
(`.github/workflows/build-ios12-ipa.yml`, runs on pushes touching this folder
or by hand). Download the `LegacyPadDisplay-ipa` artifact, then sign and
install it with Impactor (free Apple ID). After editing `iOS/project.yml`,
regenerate with `env -u DEVELOPMENT_TEAM xcodegen generate` in `iOS/` (keeps
the team id out of the committed project).

## License

The original app (cuongpham1) is MIT — see `LICENSE`. The audio files copied
from this repo's `../Shared/` (`FrameCodec.swift`, `AudioPacket.swift`,
`AudioJitterBuffer.swift`, `AudioPlayer.swift`) are OpenDisplay code under
GPL-3.0, like the rest of this repository, so the app as built from this folder
(0.2.0+) is distributed under GPL-3.0. The MIT notice still applies to the
original files.
