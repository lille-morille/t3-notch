import AppKit
import SwiftUI

/// A small dot that shows the target thread's status while the overlay is hidden. Clicking it
/// opens the overlay.
///
/// It goes on the main display (the one with the menu bar, as set in System Settings). On a
/// screen with a hardware notch, the notch grows a black ear on its right that holds the dot
/// (`NotchEarView`). Without a hardware notch, the dot stands in the menu bar where the drawn
/// notch would end. The island itself still opens on whichever screen the pointer is on. The
/// panel stays on screen so the dot can animate in and out; it ignores the mouse while there is
/// no dot.
@MainActor
final class StatusDotController {
    private let panel: NotchPanel
    private let store: Store
    private let ui: OverlayUIState
    /// Whether the dot's screen has a hardware notch for the ear to join.
    private let layout = DotLayout()

    init(store: Store, ui: OverlayUIState, onClick: @escaping () -> Void, onRightClick: @escaping () -> Void) {
        self.store = store
        self.ui = ui
        panel = NotchPanel()
        panel.allowsKey = false
        panel.level = .statusBar + 1
        var hover: (Bool) -> Void = { _ in }
        let host = FirstClickHostingView(rootView: StatusDotView(store: store, ui: ui, layout: layout, onClick: onClick,
                                                                 onHover: { hover($0) }))
        host.onRightClick = onRightClick // right-click (or ⌃-click) opens settings
        panel.contentView = host
        place()
        panel.orderFrontRegardless()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.place() }
        }
        observe()
        watchFullscreen()
        watchHover()
        hover = { [weak self] over in self?.pointerMoved(over: over) }
    }

    // MARK: Tooltip

    private let tip = NotchPanel()
    private let tipModel = TooltipModel()
    private var hoverTask: Task<Void, Never>?
    private var hovering = false

    /// After half a second over the dot, a small glass label fades in below it. Drawn by
    /// the app because system tooltips rarely show for an app that is not in front.
    private func watchHover() {
        tip.allowsKey = false
        tip.ignoresMouseEvents = true
        tip.level = .statusBar + 2
        tip.contentView = NSHostingView(rootView: TooltipView(model: tipModel, text: "Click to show · Right-click for settings"))
        // The dot's own hover (its tracking area) says when the pointer comes and goes: a global
        // monitor of the pointer would wake the app for every move in every app.
        NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] e in
            MainActor.assumeIsolated { self?.hideTip() } // a click dismisses it
            return e
        }
    }

    private func pointerMoved(over pointer: Bool) {
        let over = pointer && !panel.ignoresMouseEvents
        guard over != hovering else { return }
        hovering = over
        hoverTask?.cancel()
        if over {
            hoverTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(550))
                guard let self, !Task.isCancelled, self.hovering else { return }
                self.showTip()
            }
        } else {
            hideTip()
        }
    }

    private func showTip() {
        let size = CGSize(width: 280, height: 40)
        let dot = panel.frame
        // Centred under the dot, not under the panel, which reaches into the notch.
        let midX = dot.minX + NotchEarView.lead(realNotch: layout.realNotch) + NotchEarView.earWidth / 2
        tip.setFrame(NSRect(x: midX - size.width / 2, y: dot.minY - size.height - 2, width: size.width, height: size.height),
                     display: false)
        tip.orderFrontRegardless()
        withAnimation(Motion.snappy) { tipModel.shown = true }
    }

    private func hideTip() {
        hoverTask?.cancel()
        guard tipModel.shown else { return }
        withAnimation(.easeOut(duration: 0.15)) { tipModel.shown = false }
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard let self, !self.tipModel.shown else { return }
            self.tip.orderOut(nil)
        }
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
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkFullscreen() }
        }
        timer.tolerance = 0.5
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

    /// The clickable area is the ear: the full notch height, from a little inside the notch
    /// (where the ear covers the notch's round corner) to the ear's outer end.
    private func place() {
        let g = NotchGeometry.forScreen(Self.dotScreen)
        if layout.realNotch != g.hasRealNotch { layout.realNotch = g.hasRealNotch }
        let notch = g.notchRect
        let width = NotchEarView.panelWidth(marked: StatusDotView.marked(ui), realNotch: g.hasRealNotch)
        let frame = NSRect(x: notch.maxX - NotchEarView.lead(realNotch: g.hasRealNotch), y: notch.minY,
                           width: width, height: notch.height)
        // Each frame set is a window server round trip: only when the frame changes.
        if panel.frame != frame { panel.setFrame(frame, display: true) }
    }

    /// The dot shows now (for `--idle-check`).
    var visibleForCheck: Bool { !panel.ignoresMouseEvents && panel.isVisible }

    /// Keeps click-through in step with whether a dot is showing.
    private func observe() {
        withObservationTracking {
            let ignores = StatusDotView.effective(store: store, ui: ui) == .hidden
            if panel.ignoresMouseEvents != ignores { panel.ignoresMouseEvents = ignores }
            // Room for the mark of waiting selections, only while it shows.
            place()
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

@Observable
@MainActor
final class DotLayout {
    var realNotch = true
}

private struct StatusDotView: View {
    let store: Store
    let ui: OverlayUIState
    let layout: DotLayout
    let onClick: () -> Void
    let onHover: (Bool) -> Void

    /// No dot while the island is open: the island's own header shows the status.
    static func effective(store: Store, ui: OverlayUIState) -> Store.Indicator {
        // The notice of a sent selection widens the notch over the dot's place.
        ui.mode == .hidden && ui.sentNotice == nil && !ui.notchScreenFullscreen && !ui.dotHiddenByUser
            ? store.indicator : .hidden
    }

    /// Selections wait in the island for the next message.
    static func marked(_ ui: OverlayUIState) -> Bool { ui.mode == .hidden && !ui.clips.isEmpty }

    @State private var hovering = false

    var body: some View {
        let _ = IdleCheck.dotBodies &+= 1
        NotchEarView(indicator: Self.effective(store: store, ui: ui), marked: Self.marked(ui),
                     realNotch: layout.realNotch, hovering: hovering)
            .contentShape(Rectangle())
            .onHover { hovering = $0; onHover($0) }
            .onTapGesture(perform: onClick)
    }
}

/// The closed notch's ear: the black notch grows to the right to hold the status dot, with the
/// same black and the same round bottom corner, so the dot reads as a part of the notch. The
/// ear starts `overlap` inside the notch, where it covers the notch's own round corner, so the
/// two shapes join with no gap. With no dot (`.hidden`) the ear has no width and the notch has
/// its normal size. On a screen without a hardware notch there is no black: the dot stands alone.
/// Also used by `--render-dots` and `--render-notch`.
struct NotchEarView: View {
    let indicator: Store.Indicator
    var marked = false
    var realNotch = true
    var hovering = false
    var animate = true

    /// The ear's width right of the notch, without the selections' mark.
    static let earWidth: CGFloat = 36
    /// Room for the mark of waiting selections, only while it shows.
    static let markWidth: CGFloat = 14
    /// How far the ear reaches into the notch: room for the notch's whole continuous corner.
    static let overlap: CGFloat = 16
    /// The concave curve where the ear meets the top of the screen, as the notch has.
    static let shoulder: CGFloat = 6
    /// The notch's bottom corner radius (as `OverlayView.notchRadius` draws it).
    static let radius: CGFloat = 10

    static func lead(realNotch: Bool) -> CGFloat { realNotch ? overlap : 0 }

    static func panelWidth(marked: Bool, realNotch: Bool) -> CGFloat {
        lead(realNotch: realNotch) + earWidth + (marked ? markWidth : 0) + (realNotch ? shoulder : 0)
    }

    var body: some View {
        let shown = indicator != .hidden
        let mark = marked && shown
        let width = shown ? Self.earWidth + (mark ? Self.markWidth : 0) : 0
        let ear = NotchEar(lead: Self.lead(realNotch: realNotch), width: width,
                           radius: Self.radius, shoulder: realNotch ? Self.shoulder : 0)
        HStack(spacing: 0) {
            dot(shown).frame(width: Self.earWidth)
            if mark {
                Image(systemName: "paperclip")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.7))
                    .frame(width: Self.markWidth, alignment: .leading)
                    .offset(x: -6)
                    .transition(.blurReplace.combined(with: .scale(0.4)))
            }
        }
        .animation(Motion.snappy, value: mark)
        .padding(.leading, Self.lead(realNotch: realNotch))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background { if realNotch { ear.fill(.black) } }
        // The dot goes into the notch with the ear, not over the menu bar.
        .clipShape(ear)
        // Grows after the island has shrunk into the notch, just before the dot pops in.
        .animation(shown ? Motion.snappy.delay(0.16) : Motion.snappy, value: width)
    }

    private func dot(_ shown: Bool) -> some View {
        StatusDotGlyph(indicator: indicator, animate: animate)
            // Wait for the island to shrink into the notch before popping back out.
            .animation(shown ? Motion.open.delay(0.22) : Motion.snappy, value: shown)
            .background {
                // Shows the whole clickable area on hover.
                Circle().fill(.white.opacity(hovering && shown ? 0.16 : 0))
                    .frame(width: 26, height: 26)
                    .scaleEffect(hovering ? 1 : 0.6)
            }
            .animation(Motion.snappy, value: hovering)
            .frame(maxHeight: .infinity)
    }
}

/// The ear's outline, in a box whose top edge is the top of the screen: a square part inside
/// the notch (`lead` wide), then `width` beyond the notch's edge, ending in the notch's round
/// bottom corner (continuous, as `OverlayView` draws the notch) and a concave shoulder at the
/// top. The shoulder grows with the ear, so at zero width the shape is only the notch's own
/// corner, inside the notch.
struct NotchEar: Shape {
    var lead: CGFloat
    var width: CGFloat
    var radius: CGFloat
    var shoulder: CGFloat

    var animatableData: CGFloat {
        get { width }
        set { width = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let w = max(width, 0)
        let edge = rect.minX + lead + w
        let body = CGRect(x: rect.minX, y: rect.minY, width: lead + w, height: rect.height)
        var p = UnevenRoundedRectangle(bottomTrailingRadius: radius, style: .continuous).path(in: body)
        let s = min(shoulder, w / 2)
        if s > 0 {
            // One fill with the body, and 1pt into it, so no hairline shows between them.
            p.move(to: CGPoint(x: edge - 1, y: rect.minY))
            p.addLine(to: CGPoint(x: edge + s, y: rect.minY))
            p.addArc(tangent1End: CGPoint(x: edge, y: rect.minY), tangent2End: CGPoint(x: edge, y: rect.maxY), radius: s)
            p.addLine(to: CGPoint(x: edge - 1, y: rect.minY + s))
            p.closeSubpath()
        }
        return p
    }
}

/// The dot for one state. One SF Symbol morphs between states (`.replace`), bounces when
/// the state changes. Also used by `--render-dots`.
struct StatusDotGlyph: View {
    let indicator: Store.Indicator
    var animate = true

    private var spec: (symbol: String, color: Color, scale: CGFloat) {
        switch indicator {
        case .hidden, .idle: return ("circle.fill", .gray.opacity(0.6), 0.5)
        case .running: return ("circle.fill", Color(red: 0.12, green: 0.55, blue: 0.24), 0.6) // dark green, steady
        case .awaitingInput: return ("questionmark.circle.fill", ThreadRow.indigo, 1) // T3's "Awaiting Input"
        case .needsYou: return ("exclamationmark.circle.fill", .orange, 1)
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
/// outline with the notch drawn grey, the ear's growth in steps, and a screen without a notch.
@MainActor
enum DotPreview {
    private static let notch = CGSize(width: 190, height: 32)
    private static let barWidth: CGFloat = 340

    private static let states: [(Store.Indicator, String)] = [
        (.idle, "Idle, or no chat / T3 off"), (.running, "Running"), (.awaitingInput, "Asks a question"), (.needsYou, "Needs you"),
        (.failed, "Failed"), (.done, "Reply you haven't seen"), (.hidden, "Hidden (overlay open)"),
    ]

    /// A menu bar with the hardware notch in its middle and the ear's panel where
    /// `StatusDotController.place` puts it.
    private static func bar(_ indicator: Store.Indicator, marked: Bool = false, realNotch: Bool = true,
                            barColor: Color = Color(white: 0.16), notchColor: Color = .black,
                            earWidth: CGFloat? = nil) -> some View {
        let height = realNotch ? notch.height : 24
        let notchMinX = (barWidth - notch.width) / 2
        let lead = NotchEarView.lead(realNotch: realNotch)
        return ZStack(alignment: .topLeading) {
            Rectangle().fill(barColor)
            if realNotch {
                UnevenRoundedRectangle(bottomLeadingRadius: NotchEarView.radius, bottomTrailingRadius: NotchEarView.radius,
                                       style: .continuous)
                    .fill(notchColor)
                    .frame(width: notch.width, height: height)
                    .offset(x: notchMinX)
            }
            Group {
                if let earWidth {
                    NotchEar(lead: lead, width: earWidth, radius: NotchEarView.radius, shoulder: NotchEarView.shoulder)
                        .fill(.black)
                } else {
                    NotchEarView(indicator: indicator, marked: marked, realNotch: realNotch, animate: false)
                }
            }
            .frame(width: NotchEarView.panelWidth(marked: marked, realNotch: realNotch), height: height)
            .offset(x: notchMinX + notch.width - lead)
        }
        .frame(width: barWidth, height: height)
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
            ("No status, notch drawn grey", AnyView(bar(.hidden, barColor: light, notchColor: Color(white: 0.4)))),
        ]), to: file("notch-hidden.png"))
        write(sheet([
            ("Running, selections waiting", AnyView(bar(.running, marked: true, barColor: light))),
            ("Reply, selections waiting", AnyView(bar(.done, marked: true))),
        ]), to: file("notch-marked.png"))
        // The notch grey, so the ear's own outline and its join with the notch show.
        write(sheet([
            ("Ear outline", AnyView(bar(.running, barColor: light, notchColor: Color(white: 0.4)))),
            ("Ear outline, with mark", AnyView(bar(.done, marked: true, barColor: light, notchColor: Color(white: 0.4)))),
        ]), to: file("notch-shape.png"))
        let steps: [CGFloat] = [0, 0.25, 0.5, 0.75, 1]
        write(sheet(steps.map { f in
            ("Ear at \(Int(f * 100))%", AnyView(bar(.running, barColor: light, earWidth: NotchEarView.earWidth * f)))
        }), to: file("notch-growth.png"))
        write(sheet([
            ("No hardware notch: running", AnyView(bar(.running, realNotch: false, barColor: light))),
            ("No hardware notch: reply", AnyView(bar(.done, realNotch: false))),
            ("No hardware notch: hidden", AnyView(bar(.hidden, realNotch: false))),
        ]), to: file("notch-no-notch.png"))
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

@Observable
@MainActor
final class TooltipModel {
    var shown = false
}

private struct TooltipView: View {
    let model: TooltipModel
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .glassEffect(.regular.tint(.black.opacity(0.55)), in: .capsule)
            .opacity(model.shown ? 1 : 0)
            .scaleEffect(model.shown ? 1 : 0.85, anchor: .top)
            .offset(y: model.shown ? 0 : -4)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .environment(\.colorScheme, .dark)
    }
}
