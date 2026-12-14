import AppKit

/// Tells when the pointer comes onto a notch while the island is closed, for "Open on hover".
/// A global monitor of mouse moves would wake the app for each move of the pointer in every
/// app. In its place, a small invisible window over each screen's notch has a tracking area,
/// so the app hears of the pointer only while it is on a notch.
///
/// - A hardware notch has nothing under it to click, so its window takes the notch's room.
/// - On a screen without one, the window covers the middle of the menu bar, and only while
///   that screen shows a menu bar: with none (it hides itself, or the screen has no menu bar
///   of its own) the window would cover the top of other apps' windows.
/// - It never shows over a fullscreen app: the windows lack `.fullScreenAuxiliary`.
///
/// A click on a sensor opens the island, as a click on the dot does.
@MainActor
final class NotchHoverSensor {
    /// The pointer came onto a notch, moved on it, or left it. Read `NSEvent.mouseLocation`.
    var onPointer: (() -> Void)?
    var onClick: (() -> Void)?

    private(set) var active = false
    private var windows: [NSPanel] = []
    private var watching = false

    /// The sensors' rectangles now, for `--idle-check`.
    var rectsForCheck: [NSRect] { windows.map(\.frame) }
    var windowsForCheck: [NSWindow] { windows }

    func setActive(_ on: Bool) {
        guard on != active else { return }
        active = on
        if on { watch() }
        rebuild()
    }

    /// The rectangle a sensor covers on this screen, or nil for none.
    static func rect(for screen: NSScreen) -> NSRect? {
        let g = NotchGeometry.forScreen(screen)
        if !g.hasRealNotch, screen.frame.maxY - screen.visibleFrame.maxY < 1 { return nil }
        // As `PanelController.checkNotchHover` measures it.
        return g.notchRect.insetBy(dx: -8, dy: 0)
    }

    private func rebuild() {
        let rects = active ? NSScreen.screens.compactMap(Self.rect(for:)) : []
        // Waking the same display can leave the old frames but no live sensor.
        guard rects != windows.map(\.frame) || windows.contains(where: { !$0.isVisible }) else { return }
        windows.forEach { $0.orderOut(nil) }
        windows = rects.map(makeWindow)
        // A pointer that is on a notch already gets no mouse-entered event, and one that was on
        // a window that went gets no mouse-exited event: say where it is now.
        onPointer?()
    }

    private func makeWindow(_ rect: NSRect) -> NSPanel {
        let w = NotchPanel()
        w.allowsKey = false
        w.canHide = false
        w.level = .statusBar // under the dot's ear, which is one level up
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        // Set false on purpose: so the clear window still takes the pointer.
        w.ignoresMouseEvents = false
        w.setFrame(rect, display: false)
        let view = SensorView(frame: NSRect(origin: .zero, size: rect.size))
        view.onPointer = { [weak self] in self?.onPointer?() }
        view.onClick = { [weak self] in self?.onClick?() }
        w.contentView = view
        w.orderFrontRegardless()
        return w
    }

    /// Screens come and go, and a space change can show or hide a screen's menu bar.
    private func watch() {
        guard !watching else { return }
        watching = true
        let update: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.rebuild() }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main, using: update)
        for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.screensDidWakeNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main, using: update)
        }
    }
}

private final class SensorView: NSView {
    var onPointer: (() -> Void)?
    var onClick: (() -> Void)?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        // Moves only while the pointer is on the notch: a button let go there starts the rest.
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                                       owner: self))
    }

    override func mouseEntered(with event: NSEvent) { onPointer?() }
    override func mouseMoved(with event: NSEvent) { onPointer?() }
    override func mouseExited(with event: NSEvent) { onPointer?() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { onClick?() }
}
