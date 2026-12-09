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
// devices, a canvas rebuild) costs one round. Two restarts per round (+1.5 s, +6 s): one
// restart 1.5 s after an add was too early on 2026-12-09. Off switch for A/B tests:
// `defaults write local.extrascreen.mac.debug dockRescueDisabled -bool YES`.

import CoreGraphics
import Foundation

enum DockRescue {
    /// Two restarts: the first one fast; the second once the new screen has
    /// settled (seen 2026-12-09: a restart 1.5 s after an iPad screen was
    /// added was too early, Dock clicks still didn't raise apps).
    private static let delays: [TimeInterval] = [1.5, 6]
    private static var pending: [DispatchWorkItem] = []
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
        pending.forEach { $0.cancel() }
        pending = delays.map { delay in
            let work = DispatchWorkItem {
                Log.info("dock rescue: a display was \(what) — restarting the Dock (+\(delay)s)")
                run("/usr/bin/killall", ["Dock"])
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            return work
        }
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
