// DockRescue.swift — restart the Dock after a screen comes or goes (fork).
//
// macOS bug: after displays are added and removed (every virtual display
// this app creates and releases counts), the Dock can stay attached to a
// screen that no longer exists and stop popping up at the bottom of the real
// one. `killall Dock` fixes it (the Dock relaunches in ~1 s and rereads the
// screens). The same happens when a display is ADDED (seen 2026-12-09: iPad
// screen created right after a removal-rescue → Dock clicks stopped raising
// apps). So: shortly after any display is added or removed, and once after
// this app quits, restart the Dock. Debounced, so a burst of removals (several
// devices, a canvas rebuild) costs one restart. Off switch for A/B tests:
// `defaults write local.extrascreen.mac.debug dockRescueDisabled -bool YES`.

import CoreGraphics
import Foundation

enum DockRescue {
    private static let delay: TimeInterval = 1.5
    private static var pending: DispatchWorkItem?
    private static var installed = false

    private static var disabled: Bool {
        UserDefaults.standard.bool(forKey: "dockRescueDisabled")
    }

    /// Once, at launch (main thread).
    static func install() {
        guard !installed else { return }
        installed = true
        CGDisplayRegisterReconfigurationCallback({ _, flags, _ in
            let added = flags.contains(.addFlag)
            guard added || flags.contains(.removeFlag) else { return }
            DispatchQueue.main.async { DockRescue.schedule(added ? "added" : "removed") }
        }, nil)
    }

    private static func schedule(_ what: String) {
        guard !disabled else { return }
        pending?.cancel()
        let work = DispatchWorkItem {
            pending = nil
            Log.info("dock rescue: a display was \(what) — restarting the Dock")
            run("/usr/bin/killall", ["Dock"])
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// At quit: our virtual displays vanish when the process exits, after any
    /// code here could run — so leave a detached helper to restart the Dock
    /// a moment later.
    static func restartAfterExit() {
        guard !disabled else { return }
        run("/bin/sh", ["-c", "sleep 2; /usr/bin/killall Dock"])
    }

    private static func run(_ path: String, _ arguments: [String]) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        do { try process.run() } catch {
            Log.info("dock rescue: \(path) failed (\(error))")
        }
    }
}
