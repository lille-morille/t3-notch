import AppKit
import Carbon.HIToolbox

/// Reports while the select keys (`keys`, ⌃⌥ by default) are held in any app. `onHold(true)`
/// comes once all of them have been down for `delay` with no other key, modifier, click or
/// scroll, so a chord for an app's own shortcut never shows select mode. `onHold(false)` comes when a key goes up or something
/// else is pressed. Off while VoiceOver runs (⌃⌥ is its VO key) and while a password field
/// has secure input.
///
/// Global monitors see other apps' events only with Accessibility, which select mode needs too.
@MainActor
final class SelectTrigger {
    /// How long both keys must stay down before select mode shows.
    static let delay: TimeInterval = 0.15
    /// The modifiers a hold may use.
    nonisolated static let candidates: NSEvent.ModifierFlags = [.control, .option, .shift, .command]
    private nonisolated static let named: [(NSEvent.ModifierFlags, String, String)] = [
        (.control, "⌃", "control"), (.option, "⌥", "option"), (.shift, "⇧", "shift"), (.command, "⌘", "command"),
    ]

    /// The keys to hold, set in the settings window. ⌃⌥ by default.
    static var keys: NSEvent.ModifierFlags { Settings.selectHoldKeys }

    /// Two or more of the candidates. One key alone is down on its way to every shortcut.
    nonisolated static func usable(_ keys: NSEvent.ModifierFlags) -> Bool {
        named.filter { keys.contains($0.0) }.count >= 2 && candidates.isSuperset(of: keys)
    }

    /// All the select keys are down in these flags (others may be too).
    static func isHeld(_ flags: NSEvent.ModifierFlags) -> Bool { flags.isSuperset(of: keys) }
    static func isHeld(_ flags: CGEventFlags) -> Bool { isHeld(NSEvent.ModifierFlags(rawValue: UInt(flags.rawValue))) }

    /// Keys as macOS shows them, in ⌃⌥⇧⌘ order: "⌃⌥".
    nonisolated static func label(_ keys: NSEvent.ModifierFlags) -> String {
        named.filter { keys.contains($0.0) }.map(\.1).joined()
    }

    /// Keys in words: "Control and Option", "Control, Option and Shift".
    nonisolated static func names(_ keys: NSEvent.ModifierFlags) -> String {
        let words = named.filter { keys.contains($0.0) }.map { $0.2.capitalized }
        guard words.count > 1 else { return words.first ?? "" }
        return words.dropLast().joined(separator: ", ") + " and " + words.last!
    }

    /// The keys of the hold, as the welcome tour draws them.
    static var keycaps: [KeyCap] {
        named.filter { keys.contains($0.0) }.map { KeyCap(symbol: $0.1, name: $0.2) }
    }

    /// The settings window is recording new keys: holding them must not show select mode.
    static var paused = false

    /// A tap is ⌃⌥ down and up again within this time, with nothing else pressed.
    static let tap: TimeInterval = 0.3

    private let onHold: (Bool) -> Void
    /// A short tap of ⌃⌥: select mode stays on with the keys up (or goes off, if it stayed).
    private let onTap: () -> Void
    /// When both keys went down, for the tap.
    private var downAt: Date?
    private var monitors: [Any] = []
    private var detector = HoldDetector()
    /// What `onHold` was last told.
    private var reported = false
    /// Bumped by every change, so a pending start that a newer change replaced is dropped.
    private var generation = 0

    init(onHold: @escaping (Bool) -> Void, onTap: @escaping () -> Void) {
        self.onHold = onHold
        self.onTap = onTap
        let flags: (NSEvent) -> Void = { [weak self] e in
            MainActor.assumeIsolated { self?.flagsChanged(e.modifierFlags) }
        }
        let other: (NSEvent) -> Void = { [weak self] e in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Once select mode shows, the left button and the scroll are its own.
                if self.reported, [.leftMouseDown, .scrollWheel].contains(e.type) { return }
                guard self.detector.interrupt() else { return }
                self.downAt = nil
                self.changed()
            }
        }
        spoilerHandler = other
        monitors = [
            NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: flags) as Any,
            NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { e in flags(e); return e } as Any,
            NSEvent.addLocalMonitorForEvents(matching: Self.spoilers) { e in other(e); return e } as Any,
        ]
    }

    /// A key, click or scroll in this order ends a hold.
    private static let spoilers: NSEvent.EventTypeMask = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
    private var spoilerHandler: ((NSEvent) -> Void)?
    /// Sees the keys, clicks and scrolls of other apps. It wakes the app for every one of them,
    /// so it runs only while the keys are held: only then can they end a hold.
    private var globalSpoilers: Any?

    private func watchSpoilers(_ on: Bool) {
        if on, globalSpoilers == nil, let spoilerHandler {
            globalSpoilers = NSEvent.addGlobalMonitorForEvents(matching: Self.spoilers, handler: spoilerHandler)
        } else if !on, let m = globalSpoilers {
            NSEvent.removeMonitor(m)
            globalSpoilers = nil
        }
    }

    /// Select mode ended by itself (sent, or Esc) while the keys may still be down. If they
    /// are, the hold goes on: select mode shows again at once.
    func resume() {
        detector = HoldDetector()
        downAt = nil
        generation += 1
        reported = false
        flagsChanged(NSEvent.modifierFlags, delay: 0)
    }

    private func flagsChanged(_ flags: NSEvent.ModifierFlags, delay: TimeInterval = SelectTrigger.delay) {
        let mods = flags.intersection(Self.candidates.union(.function))
        let keys = Self.keys
        let other = !mods.subtracting(keys).isEmpty
        guard detector.update(keysDown: mods.isSuperset(of: keys), anyDown: !mods.isEmpty, other: other) else { return }
        if detector.held {
            downAt = Date()
        } else if let down = downAt {
            // The keys went up with nothing else pressed (an interrupt clears `downAt`).
            downAt = nil
            if !other, Date().timeIntervalSince(down) < Self.tap, Self.enabled { onTap() }
        }
        changed(delay: delay)
    }

    /// `detector.held` changed: start after the delay, or stop now.
    private func changed(delay: TimeInterval = SelectTrigger.delay) {
        generation += 1
        // Off after the event that ended the hold, not inside its own monitor's call.
        if detector.held { watchSpoilers(true) } else {
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.detector.held else { return }
                self.watchSpoilers(false)
            }
        }
        guard detector.held else { report(false); return }
        guard delay > 0 else { report(Self.enabled); return }
        let started = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.generation == started, self.detector.held, Self.enabled else { return }
            self.report(true)
        }
    }

    private func report(_ held: Bool) {
        guard held != reported else { return }
        reported = held
        onHold(held)
    }

    /// Off by setting, while the settings window records new keys, under VoiceOver, and while
    /// secure input is on.
    static var enabled: Bool {
        Settings.controlOptionSelect && !paused && !NSWorkspace.shared.isVoiceOverEnabled && !IsSecureEventInputEnabled()
    }
}

/// The hold state machine, kept free of AppKit so it can be tested on its own.
struct HoldDetector {
    /// The select keys are all down, with nothing else pressed since they went down.
    private(set) var held = false
    /// Something else happened while the keys were down: no hold until all are up.
    private var spoiled = false

    /// Feeds the modifiers that are down now. Returns true when `held` changed.
    /// `keysDown`: all the select keys are down. `anyDown`: any modifier is.
    mutating func update(keysDown: Bool, anyDown: Bool, other: Bool) -> Bool {
        if other { spoiled = true }
        if !anyDown { spoiled = false }
        let now = keysDown && !other && !spoiled
        defer { held = now }
        return now != held
    }

    /// A key, click or scroll while the keys are down ends the hold. Returns true when it did.
    mutating func interrupt() -> Bool {
        guard held else { return false }
        spoiled = true
        held = false
        return true
    }
}
