import AppKit
import SwiftUI

/// A small dot that shows the target thread's status while the overlay is hidden. Clicking it
/// opens the overlay.
///
/// It goes on the main display (the one with the menu bar, as set in System Settings). On a
/// screen with a hardware notch, the notch grows black ears that hold the dot (`EarView`);
/// `EarVariant` says where the dot and the text go. Without a hardware notch, the dot stands in
/// the menu bar where the drawn notch would end. The island itself still opens on whichever
/// screen the pointer is on.
///
/// The ear's window is a fixed transparent canvas centred on the notch that never takes the
/// mouse, so the ear grows and shrinks inside it with no window change. Small clear windows
/// over the ear's black (`EarHitArea`) take its clicks and hover, never over the notch itself.
/// When the island opens on the same screen, it grows out of the ear's exact shape
/// (`EarSpec`, `NotchShape`), and the ear stays under it, so the two are one shape.
///
/// The ear says a little more, calmly: the number of chats that wait for you when more than one
/// does, and for a few seconds the title of a chat that finished (`chatFinished`).
@MainActor
final class StatusDotController {
    private let panel: NotchPanel
    private let store: Store
    private let ui: OverlayUIState
    /// The dot's screen, and the notice it shows (shared with the island).
    private var layout: DotLayout { ui.ear }
    private let hits = EarHitArea()
    private let onClick: () -> Void

    init(store: Store, ui: OverlayUIState, onClick: @escaping () -> Void, onRightClick: @escaping () -> Void) {
        self.store = store
        self.ui = ui
        self.onClick = onClick
        panel = NotchPanel()
        panel.allowsKey = false
        panel.level = .statusBar + 1
        panel.ignoresMouseEvents = true
        let host = NSHostingView(rootView: EarView(store: store, ui: ui))
        host.sizingOptions = []
        panel.contentView = host
        place()
        panel.orderFrontRegardless()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.place() }
        }
        hits.onClick = { [weak self] in self?.clicked() }
        hits.onRightClick = onRightClick // right-click (or ⌃-click) opens settings
        hits.onHover = { [weak self] over in self?.pointerMoved(over: over) }
        hits.accessibilityWords = { [weak self] in self?.accessibilityWords() ?? "" }
        observe()
        watchFullscreen()
        store.onChatFinished = { [weak self] key in
            // After the island had its turn: the focused chat's finish can open it.
            DispatchQueue.main.async { self?.chatFinished(key) }
        }
    }

    /// A click on a finished chat's title opens that chat. A click while the ear names another
    /// chat that waits for you or is done ("Approve: …") opens that chat, unless the island
    /// holds work for the focused one. Else the island opens as it is.
    private func clicked() {
        if let notice = layout.notice {
            endNotice()
            store.focusedThreadId = notice.key
        } else if layout.pointerOn, let key = store.dotCause().key, key != store.targetThreadId,
                  [.needsYou, .awaitingInput, .done].contains(store.indicator), store.holdsTarget?() != true {
            store.focusForAttention(key)
        }
        onClick()
    }

    // MARK: Finished chats

    private var noticeTask: Task<Void, Never>?
    /// How long a finished chat's title stays.
    static let noticeSeconds = 4.0

    /// Shows the chat's title in the ear for a few seconds. Not while the island is open, select
    /// mode runs or the dot is hidden, not on a screen without a hardware notch (no ear to hold
    /// it), and not for the chat that T3 Code shows in front of you.
    private func chatFinished(_ key: String) {
        guard Settings.showFinishedChats, layout.realNotch, ui.mode == .hidden, EarView.effective(store: store, ui: ui) != .hidden,
              !ui.selecting, let title = store.threads[key]?["title"].string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty, !shownInT3(key) else { return }
        layout.notice = DotLayout.Notice(key: key, title: title)
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.noticeSeconds))
            guard let self, !Task.isCancelled else { return }
            self.layout.notice = nil
        }
    }

    private func endNotice() {
        noticeTask?.cancel()
        if layout.notice != nil { layout.notice = nil }
    }

    /// T3 Code shows this chat, and its window is in view.
    private func shownInT3(_ key: String) -> Bool {
        guard store.chatShownInT3 == key, let pid = store.t3App?.processIdentifier else { return false }
        return T3Visibility.isInView(pid: pid)
    }

    // MARK: Hover

    /// The ear's own hover (the hit windows' tracking areas) says when the pointer comes and
    /// goes: a global monitor of the pointer would wake the app for every move in every app.
    /// While the pointer is on the ear, the ear says in words what the dot means
    /// (`EarView.spec`), at once, in its notice's place.
    private func pointerMoved(over: Bool) {
        if over {
            if !layout.hovering { layout.hovering = true }
            return
        }
        // From one of the ear's windows into the next, the pointer leaves one before it enters
        // the other: wait one turn of the main loop, so the words do not go and come back.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.layout.hovering, !self.hits.pointerInside else { return }
            self.layout.hovering = false
        }
    }

    /// The words the ear's hit windows give VoiceOver and the Select tool, worked out when asked.
    private func accessibilityWords() -> String {
        if let notice = layout.notice { return "Done: \(notice.title)" }
        return store.dotCause().words
    }

    // MARK: Fullscreen

    private var fullscreenTimer: Timer?

    /// Re-checks on space and app switches (entering fullscreen moves to a new space),
    /// and every 2s as a fallback for apps that fill the screen without a new space.
    private func watchFullscreen() {
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didActivateApplicationNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.checkFullscreen()
                    // The fullscreen animation takes a moment; look again once it settles.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { self?.checkFullscreen() }
                }
            }
        }
        // Nothing to see while the screens sleep: no fallback check then.
        center.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.setFullscreenTimer(false) }
        }
        center.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.setFullscreenTimer(true); self?.checkFullscreen() }
        }
        setFullscreenTimer(true)
        checkFullscreen()
    }

    private func setFullscreenTimer(_ on: Bool) {
        fullscreenTimer?.invalidate()
        fullscreenTimer = nil
        guard on else { return }
        // A fallback for an app that fills the screen with no new space and no change of the
        // front app (a slideshow that starts). Spaces and app changes are checked at once.
        // Each check reads the window list from the window server, a few ms.
        let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkFullscreen() }
        }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common)
        fullscreenTimer = timer
    }

    private func checkFullscreen() {
        let screen = Self.dotScreen
        let now = Spaces.isFullscreenSpace(on: screen) || Self.isFullscreen(on: screen)
        if ui.notchScreenFullscreen != now { ui.notchScreenFullscreen = now }
    }

    /// True when another app is fullscreen on this screen. That shows up in the window
    /// list one of two ways (bounds are readable without Screen Recording permission):
    /// - one normal window covering the whole screen, or
    /// - on a notched screen, where fullscreen content sits below the notch: a normal
    ///   window filling the screen below the menu-bar strip, plus a full-width strip
    ///   from the same app covering the menu bar. A maximized window has no such strip.
    /// Only normal (Dock) apps count: background tools such as agent cursor overlays keep a
    /// transparent window over the whole screen, and they are never a fullscreen app.
    private static func isFullscreen(on screen: NSScreen) -> Bool {
        guard let primary = NSScreen.screens.first,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return false }
        // CoreGraphics window coordinates have their origin at the primary screen's top-left.
        let s = CGRect(x: screen.frame.minX, y: primary.frame.maxY - screen.frame.maxY,
                       width: screen.frame.width, height: screen.frame.height)
        let strip = max(screen.safeAreaInsets.top, screen.frame.maxY - screen.visibleFrame.maxY, 24)
        let me = ProcessInfo.processInfo.processIdentifier
        func near(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) <= 2 }

        var body = Set<Int32>(), top = Set<Int32>()
        // Asking for an app's kind is a Launch Services round trip: only for the few windows
        // as wide as the screen, and once for each app.
        var regular: [Int32: Bool] = [:]
        func isRegular(_ pid: Int32) -> Bool {
            if let known = regular[pid] { return known }
            let answer = NSRunningApplication(processIdentifier: pid)?.activationPolicy == .regular
            regular[pid] = answer
            return answer
        }
        for w in list {
            guard let pid = w[kCGWindowOwnerPID as String] as? Int32, pid != me,
                  let layer = w[kCGWindowLayer as String] as? Int,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  let r = CGRect(dictionaryRepresentation: b as CFDictionary),
                  near(r.minX, s.minX), r.width >= s.width - 2, isRegular(pid) else { continue }
            let reachesBottom = r.maxY >= s.maxY - 2
            if layer == 0, near(r.minY, s.minY), reachesBottom { return true } // covers everything
            if layer == 0, r.minY > s.minY, r.minY <= s.minY + strip + 2, reachesBottom { body.insert(pid) }
            if near(r.minY, s.minY), r.height <= strip + 2 { top.insert(pid) }
        }
        return !body.isDisjoint(with: top)
    }

    /// The main display. `NSScreen.screens[0]` is the one with the menu bar; `NSScreen.main`
    /// is only the screen with the key window.
    static var dotScreen: NSScreen {
        NSScreen.screens.first ?? NSScreen.main ?? NSScreen.screens[0]
    }

    /// The canvas: centred on the notch, with room for the largest ear of every variant. It is
    /// set only when the screens change.
    private func place() {
        let g = NotchGeometry.forScreen(Self.dotScreen)
        if layout.realNotch != g.hasRealNotch { layout.realNotch = g.hasRealNotch }
        if layout.notch != g.notchSize { layout.notch = g.notchSize }
        let notch = g.notchRect
        let canvas = EarSpec.canvas(notch: g.notchSize)
        let frame = NSRect(x: notch.midX - canvas.width / 2, y: notch.maxY - canvas.height, width: canvas.width, height: canvas.height)
        // Each frame set is a window server round trip: only when the frame changes.
        if panel.frame != frame { panel.setFrame(frame, display: true) }
        updateHits()
    }

    /// The hit windows over the ear's black, while the island is closed.
    private func updateHits() {
        let spec = EarView.spec(store: store, ui: ui)
        let rects = ui.mode == .hidden ? spec.hitRects(notchRect: NotchGeometry.forScreen(Self.dotScreen).notchRect) : []
        hits.set(rects)
        if rects.isEmpty { pointerMoved(over: false) }
    }

    /// The ear's window, for `--ear-check`.
    var panelForCheck: NSWindow { panel }

    /// Shows a finished chat's title until `endNoticeForCheck`, for `--ear-check`.
    func showNoticeForCheck(_ title: String) {
        noticeTask?.cancel()
        layout.notice = DotLayout.Notice(key: "check", title: title)
    }

    func endNoticeForCheck() { endNotice() }

    /// `EarVariant.current` changed, for `--ear-check`.
    func variantChangedForCheck() { layout.variant = EarVariant.current }

    /// The clear windows that take the ear's clicks and hover, and whether the pointer is on
    /// the ear, for `--ear-check`.
    var hitWindowsForCheck: [NSWindow] { hits.visibleWindows }
    var hoveringForCheck: Bool { layout.hovering }
    /// The words the ear shows for the dot now, nil for none (a finished chat's title is not them).
    var hoverWordsForCheck: String? {
        let spec = EarView.spec(store: store, ui: ui)
        return spec.noticeCheck ? nil : spec.notice
    }

    /// The dot shows now (for `--idle-check`).
    var visibleForCheck: Bool { panel.isVisible && EarView.spec(store: store, ui: ui).shown && hits.showing }

    /// Keeps the hit windows in step with the ear, and ends a notice when the island opens.
    private func observe() {
        withObservationTracking {
            let shown = EarView.effective(store: store, ui: ui) != .hidden
            // The island opens, select mode starts or the dot hides: the title goes.
            if layout.notice != nil, !shown || ui.mode != .hidden || ui.selecting { endNotice() }
            updateHits()
        } onChange: {
            Task { @MainActor [weak self] in self?.observe() }
        }
    }
}

/// Takes the first click even though the app is never active; otherwise macOS spends
/// that click activating the window and the tap never fires.
final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    var onRightClick: (() -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func rightMouseDown(with event: NSEvent) {
        if let onRightClick { onRightClick() } else { super.rightMouseDown(with: event) }
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control), let onRightClick { onRightClick() } else { super.mouseDown(with: event) }
    }
}

/// Small clear windows over the ear's black that take its clicks and hover. The ear's own
/// window is a large canvas that lets the mouse through, so the menu bar's items beside the
/// ear stay clickable. Each window takes its final rectangle at once; none covers the notch.
@MainActor
final class EarHitArea {
    var onClick: () -> Void = {}
    var onRightClick: () -> Void = {}
    var onHover: (Bool) -> Void = { _ in }
    /// What the ear means in words, read only when the accessibility system asks.
    var accessibilityWords: () -> String = { "" }

    private var windows: [NotchPanel] = []
    private var inside = Set<ObjectIdentifier>()
    var pointerInside: Bool { !inside.isEmpty }


    var showing: Bool { windows.contains(where: \.isVisible) }
    var visibleWindows: [NSWindow] { windows.filter(\.isVisible) }

    func set(_ rects: [NSRect]) {
        while windows.count < rects.count { windows.append(makeWindow()) }
        for (i, w) in windows.enumerated() {
            if i < rects.count {
                if w.frame != rects[i] { w.setFrame(rects[i], display: false) }
                if !w.isVisible { w.orderFrontRegardless() }
            } else if w.isVisible {
                w.orderOut(nil)
                hover(w, false)
            }
        }
    }

    private func hover(_ w: NSWindow, _ on: Bool) {
        let id = ObjectIdentifier(w)
        if on { inside.insert(id) } else { inside.remove(id) }
        onHover(!inside.isEmpty)
    }

    private func makeWindow() -> NotchPanel {
        let w = NotchPanel()
        w.allowsKey = false
        w.level = .statusBar + 1 // over the notch's hover sensor, as the ear was
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        // Set false on purpose: so the clear window still takes the pointer.
        w.ignoresMouseEvents = false
        let view = EarHitView()
        view.onClick = { [weak self] in self?.onClick() }
        view.onRightClick = { [weak self] in self?.onRightClick() }
        view.onHover = { [weak self, weak w] on in if let w { self?.hover(w, on) } }
        view.words = { [weak self] in self?.accessibilityWords() ?? "" }
        w.contentView = view
        return w
    }
}

private final class EarHitView: NSView {
    var onClick: (() -> Void)?
    var onRightClick: (() -> Void)?
    var onHover: ((Bool) -> Void)?
    var words: (() -> String)?

    /// The last words, for a call from another thread (`OwnAccessibility`).
    private let label = AccessibilityValue<String?>(nil)

    // A button to VoiceOver and the Select tool, named with the same words the ear shows on
    // hover. No `toolTip`: the ear shows the words itself, at once. AppKit may call these from
    // any thread, so they are `nonisolated` and touch the view's state only on the main thread.
    nonisolated override func isAccessibilityElement() -> Bool { true }
    nonisolated override func accessibilityRole() -> NSAccessibility.Role? { .button }
    nonisolated override func accessibilityLabel() -> String? {
        guard Thread.isMainThread else { return label.current }
        let words = MainActor.assumeIsolated { self.words?() }
        label.current = words
        return words
    }
    nonisolated override func accessibilityHelp() -> String? { "Click to show · Right-click for settings" }
    nonisolated override func accessibilityPerformPress() -> Bool {
        if Thread.isMainThread {
            MainActor.assumeIsolated { self.onClick?() }
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated { self.onClick?() } }
        }
        return true
    }


    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { onHover?(true) }
    override func mouseExited(with event: NSEvent) { onHover?(false) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { onRightClick?() } else { onClick?() }
    }

    override func rightMouseDown(with event: NSEvent) { onRightClick?() }
}

/// The ear's state that the ear's window and the island share.
@Observable
@MainActor
final class DotLayout {
    var realNotch = true
    /// The dot screen's notch.
    var notch = CGSize(width: 190, height: 32)
    /// The pointer is on the ear.
    var hovering = false
    /// The pointer is on the notch of the dot's screen (its hover sensor).
    var onNotch = false
    /// The pointer is on the ear or the notch: the ear says what the dot means.
    var pointerOn: Bool { hovering || onNotch }
    var variant = EarVariant.current

    /// A chat that finished, shown in the ear for a few seconds.
    struct Notice: Equatable {
        let key: String
        let title: String
    }
    var notice: Notice?
}

/// The closed notch's ear on the dot's screen: the black shape and its content, drawn on the
/// fixed canvas. Changes move with one spring (`Motion.ear`).
struct EarView: View {
    let store: Store
    let ui: OverlayUIState

    /// No dot while the island is open on another screen (its header shows the status), while
    /// a sent selection's notice widens the notch over the dot's place, over a fullscreen app,
    /// or when hidden. While the island is open on the dot's screen the ear stays under it, so
    /// the island closes into the very shape it opened from.
    static func effective(store: Store, ui: OverlayUIState) -> Store.Indicator {
        let islandElsewhere = ui.mode != .hidden && !(ui.islandOnDotScreen && ui.ear.realNotch)
        return !islandElsewhere && ui.sentNotice == nil && !ui.notchScreenFullscreen && !ui.dotHiddenByUser
            ? store.indicator : .hidden
    }

    /// What the ear shows now, laid out for the current variant. A finished chat's title ends
    /// when the island opens: it leaves the ear and the island in the open's own update, so the
    /// island takes the ear in on one spring.
    ///
    /// While the pointer is on the ear or the notch and the island is closed, the ear says what
    /// the dot means (`Store.dotCause`) in the notice's place. Only then does it read the
    /// chats for it, so nothing runs for it while the pointer is away. The open drops the words
    /// as it drops a title: the island grows from the ear with them and fades them.
    static func spec(store: Store, ui: OverlayUIState) -> EarSpec {
        let indicator = effective(store: store, ui: ui)
        let closed = ui.mode == .hidden
        let hint = closed && ui.ear.pointerOn && indicator != .hidden && ui.ear.notice == nil ? store.dotCause().words : nil
        let input = EarInput(indicator: indicator, count: store.waitingCount, marked: !ui.clips.isEmpty,
                             notice: closed ? ui.ear.notice?.title : nil, hint: hint, realNotch: ui.ear.realNotch)
        return EarSpec.make(input, variant: ui.ear.variant, notch: ui.ear.notch)
    }

    var body: some View {
        let _ = IdleCheck.dotBodies &+= 1
        let spec = Self.spec(store: store, ui: ui)
        EarCanvas(spec: spec, hovering: ui.ear.hovering && ui.mode == .hidden, probe: .ear)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .animation(Motion.ear, value: spec)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(spec.notice ?? "")
            .help(spec.notice ?? "")
    }
}

/// The ear's black and its content on the canvas. Also used by `--render-notch`.
struct EarCanvas: View {
    let spec: EarSpec
    var hovering = false
    var animate = true
    var fill: Color = .black
    var probe: ShapeProbe.Target?

    var body: some View {
        let canvas = EarSpec.canvas(notch: spec.notch)
        let face = EarFace(spec: spec, canvas: canvas, hovering: hovering, animate: animate)
        if spec.realNotch {
            // One clip for the black and the content, which stays in the black and never goes
            // over the menu bar: the shape's path renders once a frame.
            // The black only as tall as the shape, so each frame fills no more than it shows.
            face
                .frame(width: canvas.width, height: spec.notch.height + spec.chinDepth, alignment: .top)
                .background(fill)
                .clipShape(spec.shape(probe: probe))
                .frame(width: canvas.width, height: canvas.height, alignment: .top)
        } else {
            face
        }
    }
}


/// The dot for one state. One SF Symbol morphs between states (`.replace`), bounces when
/// the state changes. Also used by `--render-dots`.
struct StatusDotGlyph: View {
    let indicator: Store.Indicator
    var animate = true

    /// The state's one colour, for the count beside the dot too.
    static func color(_ indicator: Store.Indicator) -> Color {
        StatusDotGlyph(indicator: indicator).spec.color
    }

    private var spec: (symbol: String, color: Color, scale: CGFloat) {
        switch indicator {
        case .hidden, .idle: return ("circle.fill", .gray.opacity(0.6), 0.5)
        case .running: return ("circle.fill", Color(red: 0.12, green: 0.55, blue: 0.24), 0.6) // dark green, steady
        case .awaitingInput: return ("questionmark.circle.fill", ThreadRow.indigo, 1) // T3's "Awaiting Input"
        case .needsYou: return ("exclamationmark.circle.fill", .orange, 1)
        // Not a request: the app could not read T3. A warning, apart from the approval's "!".
        case .broken: return ("exclamationmark.triangle.fill", .yellow, 1)
        case .failed: return ("xmark.circle.fill", .red, 1)
        case .done: return ("checkmark.circle.fill", .blue, 1)
        }
    }

    var body: some View {
        ZStack {
            if indicator != .hidden {
                Image(systemName: spec.symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(spec.color)
                    .scaleEffect(spec.scale)
                    .contentTransition(.symbolEffect(.replace.magic(fallback: .downUp.byLayer)))
                    .symbolEffect(.bounce, options: .nonRepeating, value: animate ? indicator : .idle)
                    .transition(.blurReplace.combined(with: .scale(0.2)))
            }
        }
        .frame(width: 22, height: 22)
        .animation(Motion.open, value: indicator)
    }
}

/// Draws the closed notch with its ear. `T3Notch --render-dots out.png` draws every dot state into
/// one PNG (the README's picture). `T3Notch --render-notch <dir>` writes the checks of the ear:
/// the states on a light and a dark menu bar, the hidden state, the selections' mark, the ear's
/// outline, the count, a finished chat's title, a screen without a notch, and every variant.
@MainActor
enum DotPreview {
    private static let notch = CGSize(width: 190, height: 32)
    private static let barWidth: CGFloat = 360
    private static let wide: CGFloat = 600

    private static let states: [(Store.Indicator, String)] = [
        (.idle, "Idle, or no chat / T3 off"), (.running, "Running"), (.awaitingInput, "Asks a question"),(.needsYou, "Needs you"), (.broken, "T3 protocol changed"),
        (.failed, "Failed"), (.done, "Reply you haven't seen"), (.hidden, "Hidden (overlay open)"),
    ]

    /// A menu bar with the hardware notch in its middle and the ear's canvas where
    /// `StatusDotController.place` puts it.
    private static func bar(_ indicator: Store.Indicator, marked: Bool = false, count: Int = 0, notice: String? = nil,
                            variant: EarVariant = .current, realNotch: Bool = true,
                            barColor: Color = Color(white: 0.16), outline: Bool = false,
                            barWidth: CGFloat = barWidth) -> some View {
        let size = CGSize(width: notch.width, height: realNotch ? notch.height : 24)
        let spec = EarSpec.make(EarInput(indicator: indicator, count: count, marked: marked, notice: notice, realNotch: realNotch),
                                variant: variant, notch: size)
        let canvas = EarSpec.canvas(notch: size)
        return ZStack(alignment: .top) {
            VStack(spacing: 0) {
                Rectangle().fill(barColor).frame(height: size.height)
                Rectangle().fill(Color(white: 0.3)) // the desktop under the menu bar
            }
            if realNotch {
                UnevenRoundedRectangle(bottomLeadingRadius: EarSpec.radius, bottomTrailingRadius: EarSpec.radius, style: .continuous)
                    .fill(.black)
                    .frame(width: size.width, height: size.height)
            }
            EarCanvas(spec: spec, animate: false, fill: outline ? Color(white: 0.45) : .black)
                .frame(width: canvas.width, height: canvas.height)
        }
        .frame(width: barWidth, height: canvas.height)
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    private static func sheet(_ rows: [(String, AnyView)]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(spacing: 18) {
                    row.1
                    Text(row.0).font(.system(size: 13)).foregroundStyle(.white)
                }
            }
        }
        .padding(20)
        .background(Color(white: 0.08))
        .environment(\.colorScheme, .dark)
    }

    @discardableResult
    private static func write(_ view: some View, to path: String) -> Bool {
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        guard let image = renderer.nsImage, let tiff = image.tiffRepresentation,
              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]),
              (try? png.write(to: URL(fileURLWithPath: path))) != nil else {
            print("render failed: \(path)"); return false
        }
        print("wrote \(path)")
        return true
    }

    static func render(to path: String) {
        write(sheet(states.map { ($0.1, AnyView(bar($0.0))) }), to: path)
    }

    static func renderNotch(to dir: String) {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        func file(_ name: String) -> String { (dir as NSString).appendingPathComponent(name) }
        let light = Color(white: 0.86)
        write(sheet(states.map { ($0.1, AnyView(bar($0.0))) }), to: file("notch-states-dark.png"))
        write(sheet(states.map { ($0.1, AnyView(bar($0.0, barColor: light))) }), to: file("notch-states-light.png"))
        write(sheet([
            ("No status: the notch keeps its size", AnyView(bar(.hidden, barColor: light))),
            ("No status, outline", AnyView(bar(.hidden, barColor: light, outline: true))),
        ]), to: file("notch-hidden.png"))
        write(sheet([
            ("Running, selections waiting", AnyView(bar(.running, marked: true, barColor: light))),
            ("Reply, selections waiting", AnyView(bar(.done, marked: true))),
        ]), to: file("notch-marked.png"))
        // The shape grey, so its outline and its join with the notch show.
        write(sheet([
            ("Ear outline", AnyView(bar(.running, barColor: light, outline: true))),
            ("Ear outline, with mark", AnyView(bar(.done, marked: true, barColor: light, outline: true))),
        ]), to: file("notch-shape.png"))
        write(sheet([
            ("No hardware notch: running", AnyView(bar(.running, realNotch: false, barColor: light))),
            ("No hardware notch: reply", AnyView(bar(.done, realNotch: false))),
            ("No hardware notch: hidden", AnyView(bar(.hidden, realNotch: false))),
            ("No hardware notch: 3 wait", AnyView(bar(.needsYou, count: 3, realNotch: false))),
        ]), to: file("notch-no-notch.png"))
        renderCounts(file)
        renderNotices(file)
        renderVariants(file)
    }

    /// The count of chats that wait, next to the dot.
    private static func renderCounts(_ file: (String) -> String) {
        let light = Color(white: 0.86)
        write(sheet([
            ("One waits: the dot alone", AnyView(bar(.needsYou, count: 1))),
            ("2 wait", AnyView(bar(.needsYou, count: 2))),
            ("12 wait", AnyView(bar(.needsYou, count: 12))),
            ("140 wait", AnyView(bar(.needsYou, count: 140))),
            ("3 wait, the front one asks", AnyView(bar(.awaitingInput, count: 3))),
            ("2 wait, selections waiting", AnyView(bar(.needsYou, marked: true, count: 2))),
            ("Running: no count", AnyView(bar(.running, count: 4))),
        ]), to: file("notch-count-dark.png"))
        write(sheet([
            ("2 wait", AnyView(bar(.needsYou, count: 2, barColor: light))),
            ("12 wait", AnyView(bar(.needsYou, count: 12, barColor: light))),
            ("3 wait, the front one asks", AnyView(bar(.awaitingInput, count: 3, barColor: light))),
            ("12 wait, outline", AnyView(bar(.needsYou, count: 12, barColor: light, outline: true))),
        ]), to: file("notch-count-light.png"))
    }

    private static let short = "Fix the login"
    private static let long = "Rewrite the sync layer so that offline edits merge cleanly"

    /// A finished chat's title in the ear.
    private static func renderNotices(_ file: (String) -> String) {
        let light = Color(white: 0.86)
        write(sheet([
            ("Short title", AnyView(bar(.done, notice: short, barWidth: wide))),
            ("Long title, cut", AnyView(bar(.done, notice: long, barWidth: wide))),
            ("Short title, light bar", AnyView(bar(.done, notice: short, barColor: light, barWidth: wide))),
            ("Long title, light bar", AnyView(bar(.done, notice: long, barColor: light, barWidth: wide))),
            ("Long title, outline", AnyView(bar(.done, notice: long, barColor: light, outline: true, barWidth: wide))),
        ]), to: file("notch-notice.png"))
    }

    /// Each variant (`EarVariant`) in each state, one sheet.
    private static func renderVariants(_ file: (String) -> String) {
        var rows: [(String, AnyView)] = []
        for v in EarVariant.allCases {
            let name = v.rawValue.uppercased()
            rows += [
                ("\(name): dot", AnyView(bar(.running, variant: v, barWidth: wide))),
                ("\(name): dot, 3 wait", AnyView(bar(.needsYou, count: 3, variant: v, barWidth: wide))),
                ("\(name): short title", AnyView(bar(.done, notice: short, variant: v, barWidth: wide))),
                ("\(name): long title", AnyView(bar(.done, notice: long, variant: v, barWidth: wide))),
                ("\(name): outline, 3 wait and title", AnyView(bar(.needsYou, count: 3, notice: short, variant: v,
                                                                  barColor: Color(white: 0.86), outline: true, barWidth: wide))),
            ]
        }
        write(sheet(rows), to: file("notch-variants.png"))
    }
}

/// Whether a screen's current desktop space is a fullscreen one, from macOS's own record of
/// spaces (SkyLight's `CGSCopyManagedDisplaySpaces`, as window managers such as yabai use).
/// It is private API, loaded at run time; if it is ever missing, this answers false and the
/// window-shape check above still runs.
enum Spaces {
    private typealias MainConnection = @convention(c) () -> Int32
    private typealias CopyDisplaySpaces = @convention(c) (Int32) -> Unmanaged<CFArray>?

    private static let functions: (MainConnection, CopyDisplaySpaces)? = {
        guard let lib = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY),
              let main = dlsym(lib, "CGSMainConnectionID"),
              let copy = dlsym(lib, "CGSCopyManagedDisplaySpaces") else { return nil }
        return (unsafeBitCast(main, to: MainConnection.self), unsafeBitCast(copy, to: CopyDisplaySpaces.self))
    }()

    /// Space type 4 is a fullscreen app's space.
    static func isFullscreenSpace(on screen: NSScreen) -> Bool {
        guard let (main, copy) = functions,
              let displays = copy(main())?.takeRetainedValue() as? [[String: Any]] else { return false }
        let uuid = displayUUID(screen)
        for display in displays {
            let id = display["Display Identifier"] as? String
            // "Main" when "Displays have separate Spaces" is off: one set of spaces for all.
            guard id == "Main" || id == uuid || displays.count == 1,
                  let current = display["Current Space"] as? [String: Any] else { continue }
            if (current["type"] as? Int) == 4 { return true }
        }
        return false
    }

    private static func displayUUID(_ screen: NSScreen) -> String? {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let uuid = CGDisplayCreateUUIDFromDisplayID(number.uint32Value)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, uuid) as String
    }
}
