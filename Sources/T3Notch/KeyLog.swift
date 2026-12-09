import AppKit
import os

/// One log line for each named shortcut that reaches the island: handled, refused (and why)
/// or passed on to the field or the app. Only shortcuts: Esc, ⌘ with a key, and the list's
/// ⌃J/⌃K/⌃N/⌃P. Typed text and plain keys are never logged.
///
/// Read it with `log show --last 10m --predicate 'category == "keys"'`.
enum KeyLog {
    static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "dev.t3notch.app", category: "keys")

    /// The shortcut's name, such as "⌘N", or nil for a key that is typing.
    static func shortcut(_ event: NSEvent) -> String? {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if event.keyCode == 53 && mods.isEmpty { return "⎋" }
        let listMove: Set<UInt16> = [38, 40, 45, 35] // J K N P
        guard mods.contains(.command) || (mods == .control && listMove.contains(event.keyCode)),
              let binding = KeyBinding(event: event) else { return nil }
        return binding.label
    }

    /// The shortcuts `PanelController.handleKey` owns, which the key tap may take from the app in
    /// front: the chat list and open-in-T3 keys (rebindable), ⌘N, ⌘W, ⌘Z, ⌘⏎, ⌘⌫, ⌘, ⌘P ⌘.,
    /// Esc and the list's ⌃J/⌃K/⌃N/⌃P. Any other ⌘ key (⌘Tab, ⌘Space, ⌘Q, ⌘C...) is never taken.
    static func islandOwns(_ event: NSEvent) -> Bool {
        if Settings.showChatsKey.matches(event) || Settings.openInT3Key?.matches(event) == true { return true }
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        switch mods {
        case []: return event.keyCode == 53
        case .control: return [38, 40, 45, 35].contains(event.keyCode)
        case .command: return [45, 13, 6, 36, 51, 43, 35, 47].contains(event.keyCode) // N W Z ⏎ ⌫ , P .
        default: return false
        }
    }

    static func note(_ name: String, _ outcome: String) {
        log.notice("\(name, privacy: .public) \(outcome, privacy: .public)")
    }
}

extension Store {
    /// Why the new-chat picker has no rows, in one line.
    func newChatEmptyReason(query: String) -> String {
        if !query.isEmpty, !newChatProjects.isEmpty { return "No project matches this search." }
        switch connection {
        case .t3NotRunning: return "T3 is not running, so there are no projects to start a chat in."
        case .connecting: return "Connecting to T3. The projects show here when it is connected."
        case .failed: return "Not connected to T3, so there are no projects to start a chat in."
        case .connected: break
        }
        // Nothing of this Mac's T3 has come in yet: its shell is still loading.
        let loaded = environmentId.map { env in
            projects.keys.contains { $0.hasPrefix(env + "/") } || threads.keys.contains { $0.hasPrefix(env + "/") }
        } ?? false
        if !loaded { return "Loading the projects from T3." }
        return "T3 has no projects. Add a project in T3 first."
    }
}

/// While the island is open, sees each key the session gets before any app does (`EventTap`).
/// A ⌘ key can go to the app in front even while the island's panel is key: the panel does not
/// make the island's app the active one, and the active app may own that key in its menu (⌘N
/// for a new window or thread). The tap hands the island's shortcuts to the island first, and
/// keeps the ones it uses from the app behind. Typing and every other key pass untouched: the
/// callback reads two fields of the event and returns. It runs only while the island is open,
/// never while it is closed or peeking. It needs Accessibility, as select mode's tap does.
@MainActor
final class IslandKeyTap {
    private var tap: EventTap?
    /// One of the island's shortcuts (`KeyLog.islandOwns`). Returns true to keep it from the apps.
    var onShortcut: ((NSEvent, String) -> Bool)?

    var isRunning: Bool { tap != nil }

    func setRunning(_ on: Bool) {
        if on, tap == nil {
            tap = EventTap([.keyDown]) { [weak self] _, event in self?.saw(event) ?? false }
            KeyLog.log.notice("tap \(self.tap == nil ? "could not start (no Accessibility)" : "on", privacy: .public)")
        } else if !on, let t = tap {
            t.stop()
            tap = nil
            KeyLog.log.notice("tap off")
        }
    }

    /// Checks: an event as the tap's callback gets it, when macOS gives the tap none (a locked
    /// screen keeps the keyboard from taps). True: the tap keeps it from the apps.
    func feedForCheck(_ cg: CGEvent) -> Bool { saw(cg) }

    private func saw(_ cg: CGEvent) -> Bool {
        let flags = cg.flags
        guard flags.contains(.maskCommand) || flags.contains(.maskControl)
                || cg.getIntegerValueField(.keyboardEventKeycode) == 53 else { return false } // typing
        guard let event = NSEvent(cgEvent: cg), KeyLog.islandOwns(event), let name = KeyLog.shortcut(event) else { return false }
        return onShortcut?(event, name) ?? false
    }
}
