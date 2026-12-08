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
