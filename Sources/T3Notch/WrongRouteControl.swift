import AppKit

/// The sent notice's "Wrong?" hint, as a control that takes a click. The island's panel lets
/// the pointer through while it is closed, so a small clear window lies over the hint, only
/// while the notice shows. It wakes the app only for the pointer on the hint (a tracking area),
/// never for moves elsewhere. A click marks the send as the wrong chat; while the pointer is on
/// it the hint is brighter and the notice stays.
@MainActor
final class WrongRouteControl {
    var onClick: (() -> Void)?
    /// The pointer came onto the hint or left it.
    var onHover: ((Bool) -> Void)?

    private(set) var hovering = false
    private var window: NotchPanel?
    /// The control's window while it shows, for `--sent-notice`.
    var windowForCheck: NSWindow? { window }

    /// Where the hint is: the left wing's free part, between the picture and the notch
    /// (`SentNoticeView`).
    static func rect(notch: NSRect) -> NSRect {
        let start = notch.minX - SentNoticeView.wing + SentNoticeView.thumbInset
            + SentNoticeView.thumbSize(notchHeight: notch.height).width + 4
        return NSRect(x: start, y: notch.minY, width: notch.minX - start, height: notch.height)
    }

    func show(over rect: NSRect) {
        hide()
        let w = NotchPanel()
        w.allowsKey = false
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        w.ignoresMouseEvents = false
        w.setFrame(rect, display: false)
        let view = HintView(frame: NSRect(origin: .zero, size: rect.size))
        view.onPointer = { [weak self, weak view] in
            guard let self, let view else { return }
            self.setHovering(view.window.map { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? false)
        }
        view.onClick = { [weak self] in self?.onClick?() }
        w.contentView = view
        w.orderFrontRegardless()
        window = w
        // A pointer that is on the hint already gets no mouse-entered event.
        setHovering(NSMouseInRect(NSEvent.mouseLocation, rect, false))
    }

    func hide() {
        window?.orderOut(nil)
        window = nil
        setHovering(false)
    }

    private func setHovering(_ on: Bool) {
        guard on != hovering else { return }
        hovering = on
        onHover?(on)
    }
}

private final class HintView: NSView {
    var onPointer: (() -> Void)?
    var onClick: (() -> Void)?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self))
    }

    override func mouseEntered(with event: NSEvent) { onPointer?() }
    override func mouseExited(with event: NSEvent) { onPointer?() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { onClick?() }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}
