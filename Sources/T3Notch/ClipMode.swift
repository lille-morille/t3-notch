import AppKit
import ApplicationServices
import Carbon.HIToolbox
import ScreenCaptureKit
import SwiftUI
import os

/// A screen region added as context: the cropped PNG plus a thumbnail for the island, and
/// what the agent should know about it (filled in shortly after the clip is taken).
struct Clip: Identifiable, Equatable {
    var id = UUID()
    let png: Data
    let thumbnail: NSImage
    var context: PickContext?
    /// What you wrote about this selection. It goes to the agent with the selection.
    var comment = ""
    /// Where its chip sits in the message text (UTF-16 units, the text without chips). Nil
    /// until the message field places it at the caret.
    var offset: Int?
    /// An attachment in T3's own field, shown here at its place. It has no picture data: T3
    /// keeps that, so only T3 can send it (see `T3Composer`).
    var t3: T3Attachment?

    /// What the selection is, in a few words, for its chip.
    var label: String {
        if let t3 { return t3.name }
        guard let c = context else { return "Selection" }
        let name = c.page.flatMap { $0.name ?? $0.hint ?? $0.text } ?? c.element.flatMap { $0.name ?? $0.description }
            ?? c.elementText ?? c.page?.tag ?? c.element?.role ?? "Selection"
        let words = name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return words.isEmpty ? "Selection" : String(words.prefix(40))
    }

    static func == (a: Clip, b: Clip) -> Bool { a.id == b.id }
}

// MARK: - Clipping mode

/// Picks a part of the screen, in one of two modes.
///
/// Clip mode, ⌘P from the open island: freezes every screen, then lets you hover to pick a UI
/// element (Accessibility) or drag a rectangle. Releasing adds the clip and returns to the
/// island; with ⇧ held it stays for more. Keys: k or ↑ picks the parent, j or ↓ the child,
/// h and l the previous and next sibling. ⏎ adds the highlight and ends, ⌫ removes the last
/// pick, Esc or ⌘P leave.
///
/// Select mode, ⌃⌥ held in any app (see `SelectTrigger`), a tap of them, or ⌘P
/// in the island: shows the element under the pointer and takes no focus. The screen stays
/// live, or freezes as the mode starts (`Settings.selectFreeze`). A scroll changes the level.
/// Letting go hides it. A click captures the screens and opens a comment field beside the
/// selection (or, with `Settings.selectComment` off, acts at once). ⏎ adds the pick to the
/// island's next message and ⌘⏎ sends it to the chat now, or the other way round
/// (`Settings.selectSends`). Esc leaves. There, ⌃K picks the parent, ⌃J the child, ⌃H and ⌃L
/// the previous and next sibling, as k, j, h and l do in clip mode.
///
/// Clip mode (`start(depth:)`) is only the scripted demo's now; ⌘P starts select mode.
///
/// Rects are global and top-left-origin (CoreGraphics/Accessibility space) throughout.
@MainActor
final class ClipController {
    private let state = ClipState()
    private var windows: [NotchPanel] = []
    private var monitors: [Any] = []
    private var resignObserver: Any?
    /// What is picked, and the pictures it is cut from.
    private var picker: ScreenPicker { state.screenPicker }
    private let onFinish: ([Clip], Int) -> Void
    private var finished = false
    /// Select mode: the chat the comment goes to, and where the result goes. Nil in clip mode.
    private let select: Select?
    /// Select mode, while ⌃⌥ is held: takes the scroll and the click from the app under the
    /// pointer, which keeps the focus.
    private var tap: EventTap?
    /// Where the left button went down, while the tap holds it.
    private var pressAt: CGPoint?
    /// The box key (`DragSwitch.boxKey`) was down when the button went down: a box from the
    /// press itself.
    private var boxKeyAtPress = false
    /// ⏎ came before the screens were captured: act when they are (true sends now).
    private var sendWhenFrozen: Bool?
    /// The screens froze as select mode started (`Settings.selectFreeze`): picks are cut
    /// from that picture, taken once.
    private let freeze = Settings.selectFreeze
    /// A pick opens the comment field; else it acts at once (`Settings.selectComment`).
    private let asksComment = Settings.selectComment
    /// The screens are captured (or could not be), after the click.
    private var captured = false
    /// When the click (or the end of the drag) made the selection, for routing's log.
    private var pickedAt: ContinuousClock.Instant?
    /// Typed between the click and the comment field's focus.
    private var earlyKeys = ""
    /// The chat list's shortcut came in that time: the list opens with the card.
    private var chatsWhenReady = false
    /// Another app took the keyboard with a comment written: the selection is kept.
    private var kept = false
    /// ⏎ was pressed: the selection goes out (true sends it now, false adds it to the island).
    private var sending: Bool?
    /// The chat that showed when ⏎ was pressed. The end can come a second later, and the
    /// island's chat can change in that time.
    private var sendTo: String?
    /// The comment did not go out with a selection; it goes to the island.
    private var unsent = false
    /// The selections with no picture, at the end.
    private var missing = 0
    /// Select mode ended because the hold ended, not by Esc.
    private var released = false
    /// The button went up before the first probe answered: the comment opens when it does.
    private var clicking = false
    /// The overlay that holds the keyboard while the comment field is open, and the app that
    /// gets it back.
    private weak var keyPanel: NotchPanel?
    private var previousApp: NSRunningApplication?
    /// After a navigation key the highlight is not where the pointer points: keep it until the
    /// pointer moves 8pt away.
    private var lockedAt: CGPoint?
    /// While the card is open: takes ⌘N before the app in front, which may own it in its menu
    /// (a new item, window or chat). Every other key passes (`IslandKeyTap`).
    private let keyTap = IslandKeyTap()
    /// ⌘N came between the click and the card: the projects open with the card.
    private var projectsWhenReady = false
    /// The ⌘N list's order, as in the island (`NewChatRouting`).
    private let newChatRouting = NewChatRouting()
    /// What is known of the selection and its picture, for that order (`reportCapture`).
    private var selectionFacts: RouteSelection?
    private var selectionImage: CGImage?

    /// A note written on a card that Esc closed. The next card for the same pick (within
    /// `samePickWindow`), or any card within `anyPickWindow`, starts with it, as ⇥ and ⌘N keep
    /// it on the open card. A note that went out (sent, added to the island, or kept there when
    /// another app took the keyboard) is never brought back.
    struct LeftNote: Equatable {
        let text: String
        let selection: CGRect?
        var at: Date
    }
    static var leftNote: LeftNote?
    static let anyPickWindow: TimeInterval = 120
    static let samePickWindow: TimeInterval = 600

    /// The left note for a card on `selection`, if it is still to be brought back.
    static func leftNote(for selection: CGRect?, now: Date = .now) -> String? {
        guard let left = leftNote else { return nil }
        let age = now.timeIntervalSince(left.at)
        let same = left.selection.flatMap { a in selection.map { b in
            abs(a.minX - b.minX) <= 2 && abs(a.minY - b.minY) <= 2 && abs(a.width - b.width) <= 2 && abs(a.height - b.height) <= 2
        } } ?? false
        return age < anyPickWindow || (same && age < samePickWindow) ? left.text : nil
    }

    struct Select {
        /// The title of the chat the comment goes to, nil with none.
        let title: () -> String?
        /// The id of that chat, nil with none.
        let target: () -> String?
        /// ⇥ and ⇧⇥: the next or previous chat.
        let cycle: (Int) -> Void
        /// The chat list: its rows, and a pick from it (by chat id), which changes the chat as
        /// `cycle` does.
        let store: Store
        let choose: (String) -> Void
        let onEnd: (SelectEnd) -> Void
        /// A scroll changed the level while ⌃⌥ was held. The welcome tour follows it.
        var onScroll: () -> Void = {}
        /// ⏎ took this: its picture, where it is on the screens (top-left origin), the
        /// comment, and whether it is sent now (else added to the draft). It comes at once; the
        /// end of select mode brings the clip a moment later.
        var onPick: (NSImage, CGRect, String, _ now: Bool) -> Void = { _, _, _, _ in }
        /// The picture of the selection was taken (after the click, a drag or a new pick), with
        /// the app, the window title, the page host and how it was picked, when known, and the
        /// selected text read on this Mac (for content origin, never sent). Routing asks its model then.
        var onCapture: (CGImage, _ app: String?, _ window: String?, _ host: String?, _ path: String?, _ element: String?,
                         _ pickedBy: String?, _ devContext: DevContext?, _ sourceFile: String?, _ pickedText: String?) -> Void
            = { _, _, _, _, _, _, _, _, _, _ in }
        /// ⇥ or a click on the card's chip chose one of routing's two chats (by id): the
        /// selection goes there, as a chat picked by hand does.
        var chooseRoute: (String) -> Void = { _ in }
        /// Routing runs for this selection: the card's row keeps room for its chip from the start.
        var routing = false
        /// The comment changed: routing reads it (`RouterSession.noteChanged`).
        var noteChanged: (String) -> Void = { _ in }
        /// The router's prior for this selection (`RouterSession.prior`): the chat list's order.
        var prior: () -> RouterPrior? = { nil }
    }

    /// One saved selection in select mode, for the overlay's outlines, badges and dim holes.
    struct SelectPick: Identifiable, Equatable {
        let id: UUID
        var frame: CGRect
        var textLines: [CGRect]?
        var outlines: [CGRect]?
        var label: String?
        var isRegion: Bool
    }

    /// Saved snapshots for select mode, in selection order. Each carries its own chain,
    /// hierarchy depth and captured screens.
    private var snapshots: [ScreenPicker.PickSnapshot] = []
    /// Which snapshot anchored `RouterSession` (`onCapture`). Additions keep this anchor so
    /// routing does not thrash; removing it re-anchors on the earliest remaining pick.
    private var routeAnchorID: UUID?
    /// The anchor whose picture went to routing. An anchor goes once, when it is captured.
    private(set) var reportedAnchorID: UUID?
    /// Whether the current mouse press in `.annotate` adds (`⌃⌥` held or collecting) or replaces.
    private var pressAddMode = false
    /// Where the left button went down inside `.annotate` overlays (outside the comment card).
    private var annotatePressAt: CGPoint?
    private var annotateBoxKeyAtPress = false
    /// Saved text selection range while temporarily hiding the card to collect more picks.
    private var savedCaret: NSRange?
    /// True once the comment card has opened at least once in this session (so `LeftNote`
    /// preserves the draft even if the user later removes all picks while collecting).
    private var cardOpenedOnce = false

    private var allCaptured: Bool { !snapshots.isEmpty && snapshots.allSatisfy(\.captured) }
    private var activeSnapshotIndex: Int? {
        guard !snapshots.isEmpty else { return nil }
        if let id = state.activePickID, let i = snapshots.firstIndex(where: { $0.id == id }) { return i }
        return snapshots.count - 1
    }

    enum SelectEnd {
        var isRelease: Bool { if case .released = self { true } else { false } }

        /// The hold ended before a click: ⌃⌥ let go, or something else was pressed.
        case released
        /// Esc, or another app took the keyboard.
        case cancelled
        /// ⏎ or ⌘⏎: the selection(s) and their shared comment, for the chat that showed when
        /// it was pressed (`to`, nil with none). `now`: send at once; else add to the island.
        case send([Clip], comment: String, now: Bool, to: String?)
        /// A selection has no picture (`missing` of them; Screen Recording may be off), so
        /// nothing goes out. The other selections and the comment go to the island.
        case unsent([Clip], comment: String, missing: Int)
        /// Another app took the keyboard while a comment was written: the selection(s) and the
        /// comment wait in the island, which stays closed. `missing` had no picture.
        case kept([Clip], comment: String, missing: Int)

        /// What the island says about selections that have no picture. Nil with none.
        static func missingText(_ missing: Int, of count: Int) -> String? {
            guard missing > 0 else { return nil }
            if missing == count { return "The screen could not be captured, so nothing was sent. Select again." }
            return "\(missing) of \(count) selections could not be captured, so nothing was sent. Select \(missing == 1 ? "it" : "them") again, or send the rest."
        }
    }

    init(select: Select? = nil, onFinish: @escaping ([Clip], Int) -> Void) {
        self.select = select
        self.onFinish = onFinish
    }

    /// Captures the screens and shows the overlay. Calls `onFinish` with the clips taken
    /// (possibly none) when the mode ends; `onFailure` if capture is not allowed.
    /// Captures the screens and shows the overlay; calls `onFinish` with the clips taken
    /// (possibly none). The caller checks Screen Recording first (see `Permission`).
    /// The running clipping session, for the demo script.
    static weak var current: ClipController?

    // Demo hooks: a scripted pointer, element chain, scroll and click.
    func demoHover(pointer: CGPoint, chain: [CGRect]) {
        state.pointer = pointer
        picker.setFrames(chain)
    }
    func demoScroll(_ step: Int) { picker.step(step) }
    func demoClick() { if let h = state.highlight { add(h) } }

    // Check hooks (`--select-route-tab`, `--select-multi`): the click, and what the card holds.
    func annotateForCheck(_ rect: CGRect) {
        addOrTogglePick(rect, region: true, isDrag: true, keepCollecting: false)
    }
    var stateForCheck: ClipState { state }
    var finishedForCheck: Bool { finished }
    var cardWindowForCheck: NSWindow? { keyPanel }
    var canUnlatchOnTap: Bool { isLatched && state.phase == .hover && snapshots.isEmpty }
    /// `--select-new-chat`: a key as the card's key tap gets it (nil while the tap is off), and
    /// the ⌘N list's ranking.
    func feedKeyForCheck(_ cg: CGEvent) -> Bool? { keyTap.isRunning ? keyTap.feedForCheck(cg) : nil }
    /// `--select-look`: the pointer, a drag and the button going up, as the event tap gets them.
    func hoverForCheck(_ p: CGPoint) { hover(p, scripted: true) }
    func dragForCheck(from start: CGPoint, to p: CGPoint, flags: CGEventFlags = []) {
        if pressAt == nil { _ = tapped(.leftMouseDown, Self.mouseEvent(.leftMouseDown, at: start, flags: flags)) }
        _ = tapped(.leftMouseDragged, Self.mouseEvent(.leftMouseDragged, at: p, flags: flags))
    }
    /// `--drag-switch` / `--select-multi`: modifier keys going down or up.
    func flagsForCheck(_ flags: CGEventFlags) {
        if state.phase == .annotate {
            handleAnnotateFlags(NSEvent.ModifierFlags(rawValue: UInt(flags.rawValue)))
            return
        }
        let e = CGEvent(source: nil)!
        e.type = .flagsChanged
        e.flags = flags
        _ = tapped(.flagsChanged, e)
    }
    /// The box key in this hold (`DragSwitch.key`).
    var boxKeyForCheck: CGEventFlags { DragSwitch.key(holdKeys: SelectTrigger.keys, held: !isLatched) }
    var holdFlagsForCheck: CGEventFlags { CGEventFlags(rawValue: UInt64(SelectTrigger.keys.rawValue)) }
    func mouseUpForCheck(at p: CGPoint, flags: CGEventFlags = []) {
        _ = tapped(.leftMouseUp, Self.mouseEvent(.leftMouseUp, at: p, flags: flags))
    }
    func clickAnnotateForCheck(at p: CGPoint, holdKeys: Bool = false) {
        let flags: NSEvent.ModifierFlags = holdKeys ? SelectTrigger.keys : []
        annotatePressDown(at: p, flags: flags)
        annotatePressUp(at: p, flags: flags)
    }
    func dragAnnotateForCheck(from start: CGPoint, to end: CGPoint, holdKeys: Bool = false) {
        let flags: NSEvent.ModifierFlags = holdKeys ? SelectTrigger.keys : []
        annotatePressDown(at: start, flags: flags)
        annotatePressDrag(to: end, flags: flags)
        annotatePressUp(at: end, flags: flags)
    }
    func removePickForCheck(id: UUID) { removePick(id: id) }
    func startAddForCheck() { enterCollectingFromAnnotate(addOne: true) }
    /// Another app takes the keyboard.
    func interruptForCheck() { interrupted() }
    func commitForCheck(now: Bool = true) {
        if sendWhenFrozen == nil { sendTo = select?.target() }
        commit(now: now)
    }
    /// Drops a drag without a pick, so the next shot starts clean.
    func cancelDragForCheck() {
        pressAt = nil
        picker.endDrag()
        state.drag = nil
        state.dragBox = false
    }
    private static func mouseEvent(_ type: CGEventType, at p: CGPoint, flags: CGEventFlags = []) -> CGEvent {
        let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: .left)!
        e.flags = flags
        return e
    }
    var newChatRoutingForCheck: NewChatRouting { newChatRouting }

    static func start(depth: Int, onFinish: @escaping ([Clip], Int) -> Void) -> ClipController {
        let controller = ClipController(onFinish: onFinish)
        current = controller
        controller.state.depth = depth
        Task { await controller.begin() }
        return controller
    }

    /// One overlay per screen, over everything. `takesMouse` false lets clicks through.
    private func showOverlays(takesMouse: Bool) {
        for screen in NSScreen.screens {
            let panel = NotchPanel()
            panel.level = .screenSaver
            panel.ignoresMouseEvents = !takesMouse
            panel.setFrame(screen.frame, display: false)
            panel.contentView = FirstClickHostingView(rootView: ClipOverlayView(
                state: state, screenRect: ScreenSpace.rect(of: screen),
                onHover: { [weak self] p in self?.hover(p) },
                onAdd: { [weak self] r in self?.add(r) },
                onRemove: { [weak self] i in self?.remove(i) },
                onPressDown: { [weak self] p in self?.annotatePressDown(at: p, flags: NSEvent.modifierFlags) },
                onPressDrag: { [weak self] p in self?.annotatePressDrag(to: p, flags: NSEvent.modifierFlags) },
                onPressUp: { [weak self] p in self?.annotatePressUp(at: p, flags: NSEvent.modifierFlags) },
                onRemovePick: { [weak self] id in self?.removePick(id: id) },
                onCommentShown: { [weak self] in self?.focusComment() }))
            panel.orderFrontRegardless()
            windows.append(panel)
        }
        picker.hide(windows)
        state.screens = ScreenSpace.screens
    }

    private func begin() async {
        await picker.beginFrozen()
        showOverlays(takesMouse: true)
        windows.first(where: { $0.frame.contains(NSEvent.mouseLocation) })?.makeKey()
        // Only the frontmost app may hide the pointer; T3 Notch is frontmost while clipping,
        // and the island hands focus back when it hides.
        NSApp.activate()
        NSCursor.hide()
        withAnimation(Motion.content) { state.active = true }
        installMonitors()
        hover(ScreenSpace.mouse())
    }

    private func installMonitors() {
        // Keys reach the mode only while T3 Notch is the active app. When another app takes
        // focus (⌘⇥, a dialog), end the mode, or Esc and ⏎ would go to that app.
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.finish() } }
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self else { return e }
            return MainActor.assumeIsolated { self.key(e) } ? nil : e
        } as Any)
        // Hover from mouse moves too: SwiftUI hover may not fire on screens whose overlay
        // is not the key window.
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] e in
            MainActor.assumeIsolated {
                if self?.state.drag == nil { self?.hover(ScreenSpace.mouse()) }
            }
            return e
        } as Any)
        // Scroll to grow (up) or shrink (down) the picked element.
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] e in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.picker.scroll(e, onNavigate: self.beginNavigation)
            }
            return nil
        } as Any)
    }

    /// Handles a key while the mode runs. Returns true when the key was used.
    private func key(_ e: NSEvent) -> Bool {
        if select != nil { return commentKey(e) }
        let mods = e.modifierFlags.intersection([.command, .shift, .control, .option])
        switch (e.keyCode, e.charactersIgnoringModifiers?.lowercased()) {
        case (53, _): finish() // Esc
        case (35, _) where mods == .command: finish() // ⌘P
        case (36, _), (76, _): // ⏎ adds the highlight (unless already added) and ends
            if state.hoveredSaved == nil, let h = state.highlight, !state.added.contains(where: { $0.isSame(as: h) }) {
                add(h, keepOpen: true)
            }
            finish()
        case (51, _), (117, _): // ⌫: remove the last pick
            if !state.added.isEmpty { remove(state.added.count - 1) }
        case (126, _), (_, "k"): keyboardStep(1)
        case (125, _), (_, "j"): keyboardStep(-1)
        case (123, _), (_, "h"): sibling(-1)
        case (124, _), (_, "l"): sibling(1)
        default: return false
        }
        return true
    }

    /// Keyboard navigation takes over from the pointer: it overrides a saved clip under the
    /// pointer and holds the highlight until the pointer moves.
    private func beginNavigation() {
        lockedAt = state.pointer
        state.navigating = true
    }

    private func keyboardStep(_ step: Int) {
        picker.move(step, onNavigate: beginNavigation)
        if state.phase == .annotate, !state.collecting { syncActiveSnapshotFromPicker() }
    }

    /// Moves the highlight to the previous (−1) or next (+1) sibling of the highlighted
    /// element, and keeps it there until the pointer moves 8pt.
    private func sibling(_ direction: Int) {
        picker.sibling(direction, onNavigate: beginNavigation)
    }

    private func hover(_ p: CGPoint, scripted: Bool = false) {
        guard scripted || !Store.demo else { return } // the demo script drives the pointer
        guard state.phase != .annotate || state.collecting else {
            // While commenting, still track pointer so saved pick hover/× controls update.
            state.pointer = p
            return
        }
        guard !clicking else { return } // the click's own answer comes first
        state.pointer = p
        if select != nil { picker.track(p) }
        if let locked = lockedAt {
            guard hypot(p.x - locked.x, p.y - locked.y) > 8 else { return }
            lockedAt = nil
            state.navigating = false
            picker.cancelPending() // the pointer leads again: drop pending navigation results
        }
        picker.point(at: p, accept: { [weak self] in
            guard let self else { return false }
            return self.lockedAt == nil && (self.state.phase != .annotate || self.state.collecting)
        }) { [weak self] changed in
            // Select mode: a light tap each time the pointer comes onto another element.
            guard let self, changed, self.state.phase == .hover || self.state.collecting, self.state.drag == nil else { return }
            self.state.hoverTap()
        }
    }

    /// Adds a clip. Releasing returns to the island with it straight away; holding ⇧ while
    /// releasing keeps clipping, so the next release without ⇧ brings them all back.
    private func add(_ rect: CGRect, keepOpen: Bool = false) {
        if select != nil {
            // Legacy fallback if called in select mode.
            if state.phase == .annotate { replaceWithRegion(rect) }
            return
        }
        guard rect.width >= 4, rect.height >= 4, let clip = picker.clip(of: rect) else { return }
        state.clips.append(clip)
        readContext(of: clip.id, rect: rect)
        withAnimation(Motion.snappy) { state.added.append(rect) }
        if !keepOpen, !NSEvent.modifierFlags.contains(.shift) { finish() }
    }

    /// Reads what the agent should know about a clip (app, window, element, marked window
    /// shot) in the background; `finish` waits for it.
    private func readContext(of id: UUID, rect: CGRect) {
        let reading = picker.context(of: rect) { [weak self] ctx in
            guard let self else { return }
            if let i = self.state.clips.firstIndex(where: { $0.id == id }) { self.state.clips[i].context = ctx }
            self.pendingContexts -= 1
            if self.pendingContexts == 0, let done = self.whenContextsRead { self.whenContextsRead = nil; done() }
        }
        if reading { pendingContexts += 1 }
    }

    private func readContext(of id: UUID, snapshot snap: ScreenPicker.PickSnapshot) {
        let reading = picker.context(of: snap) { [weak self] ctx in
            guard let self else { return }
            if let i = self.state.clips.firstIndex(where: { $0.id == id }) { self.state.clips[i].context = ctx }
            self.pendingContexts -= 1
            if self.pendingContexts == 0, let done = self.whenContextsRead { self.whenContextsRead = nil; done() }
        }
        if reading { pendingContexts += 1 }
    }

    private var pendingContexts = 0
    private var whenContextsRead: (() -> Void)?

    /// Removes a saved clip and stays in clipping mode.
    private func remove(_ index: Int) {
        guard state.added.indices.contains(index), state.clips.indices.contains(index) else { return }
        withAnimation(Motion.snappy) {
            state.added.remove(at: index)
            state.clips.remove(at: index)
        }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        for m in monitors { NSEvent.removeMonitor(m) }
        monitors = []
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        resignObserver = nil
        if select == nil { NSCursor.unhide(); picker.end() } else { leaveSelect() }
        keepLeftNote()
        withAnimation(select == nil ? Motion.close : Motion.hold) { state.active = false }
        Task { [windows, picker] in
            try? await Task.sleep(for: .milliseconds(220))
            for w in windows { w.orderOut(nil) }
            picker.forget(windows)
        }
        let deliver = { [self] in
            guard let select else { onFinish(state.clips, state.depth); return }
            let comment = state.comment.trimmingCharacters(in: .whitespacesAndNewlines)
            if kept, !state.clips.isEmpty {
                select.onEnd(.kept(state.clips, comment: comment, missing: missing))
            } else if let now = sending, !state.clips.isEmpty {
                select.onEnd(.send(state.clips, comment: comment, now: now, to: sendTo))
            } else {
                select.onEnd(unsent ? .unsent(state.clips, comment: comment, missing: missing) : released ? .released : .cancelled)
            }
        }
        if pendingContexts == 0 { deliver() } else {
            whenContextsRead = deliver
            // An app that stops answering must not hold the clips back: send them without
            // the context still missing by then.
            let wait = Self.contextWait(for: pendingContexts)
            Task { [weak self] in
                try? await Task.sleep(for: wait)
                guard let self, let done = self.whenContextsRead else { return }
                self.whenContextsRead = nil
                done()
            }
        }
    }

    /// How long the end waits for the context of `count` picks, which are read one after the
    /// other: a second each, and never more than three.
    static func contextWait(for count: Int) -> Duration { .seconds(min(max(count, 1), 3)) }

    /// Esc closed the card: its note waits for the next card (`LeftNote`). A note that goes
    /// out with this end is never brought back.
    private func keepLeftNote() {
        guard select != nil else { return }
        if kept || sending != nil || unsent { Self.leftNote = nil; return }
        // Only a card that showed its field; a pick that never opened one leaves the note as it was.
        guard cardOpenedOnce, asksComment, !released else { return }
        let text = state.comment
        Self.leftNote = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? nil : LeftNote(text: text, selection: state.selection, at: .now)
    }

    // MARK: Select mode

    /// ⌃⌥ is held in some app. Shows the element under the pointer on the live screen. The app
    /// keeps the focus: the overlays let clicks through, and an event tap takes the scroll
    /// (levels), the left button (the comment) and the pointer's moves (so hover effects in the
    /// app do not change what is under the pointer). Nil when the tap is not allowed
    /// (no Accessibility).
    static func startSelecting(_ select: Select) -> ClipController? {
        let controller = ClipController(select: select, onFinish: { _, _ in })
        return controller.beginHover() ? controller : nil
    }

    private func beginHover() -> Bool {
        // The tap sees the keys go up in order with the clicks. The hold trigger's events come
        // another way and can pass a click on a busy main thread.
        let events: [CGEventType] = [.mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp, .scrollWheel,
                                     .flagsChanged, .keyDown]
        guard let tap = EventTap(events, handler: { [weak self] type, event in self?.tapped(type, event) ?? false })
        else { return false }
        self.tap = tap
        tap.onMissedEvents = { [weak self] in self?.missedEvents() }
        state.phase = .hover
        showDestination()
        state.store = select?.store
        state.onChats = { [weak self] open in self?.setChats(open) }
        state.onChatPicked = { [weak self] i in self?.pickChat(i) }
        state.onSwap = { [weak self] in self?.swapRoute() }
        state.onStartAdd = { [weak self] in self?.enterCollectingFromAnnotate(addOne: true) }
        state.onComment = { [weak self] text in self?.select?.noteChanged(text) }
        picker.onArrive = { [weak self] in
            guard let self, self.state.phase == .annotate, !self.state.collecting else { return }
            self.syncActiveSnapshotFromPicker()
        }
        state.enterSends = Settings.selectSends
        state.asksComment = asksComment
        state.routing = select?.routing ?? false
        showOverlays(takesMouse: false)
        // Asks for the screen content now so the click can capture at once, freezes the
        // screens (`Settings.selectFreeze`), and finds text selected in the app in front.
        picker.begin(freeze: freeze, accept: { [weak self] in
            guard let self else { return false }
            return !self.finished && self.state.phase == .hover
        }, textFound: { [weak self] in
            if let p = self?.state.pointer { self?.hover(p) }
        })
        // One turn later, so the overlays are on screen and the fade has somewhere to start.
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.finished else { return }
            withAnimation(Motion.hold) { self.state.active = true }
        }
        hover(ScreenSpace.mouse())
        return true
    }

    /// The hold trigger says the hold ended: ⌃⌥ went up, or another key or button went down.
    /// Hides select mode if nothing was picked; opens the comment card if picks were collected.
    func holdEnded() {
        guard select != nil, !finished else { return }
        let flags = NSEvent.modifierFlags
        if state.phase == .annotate, state.collecting, !state.addOneMode {
            if !SelectTrigger.isHeld(flags) { finishCollecting() }
            return
        }
        guard state.phase == .hover else { return }
        if SelectTrigger.isHeld(flags) {
            // The keys are still down, so another modifier (such as ⌘ box override) or key was
            // pressed. If picks are already collected, keep collecting until ⌃⌥ is released.
            if snapshots.isEmpty { release() }
            return
        }
        // The keys went up. The tap gets that in order with a click made just before, so it
        // decides. This is for a tap that macOS turned off.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.release() }
    }

    /// Select mode stays on with the keys up (a tap of ⌃⌥ did it). The keys going up, or
    /// another key, no longer end it: Esc, a sent comment or a second tap does.
    private(set) var isLatched = false

    func latch() {
        guard select != nil, !finished else { return }
        isLatched = true
        state.latched = true
    }

    func unlatch() {
        isLatched = false
        state.latched = false
        release()
    }

    /// Ends the hold, unless a click is under way: with collected picks it opens the shared
    /// comment card, otherwise it exits select mode.
    private func release() {
        guard !isLatched, state.phase == .hover, !finished, pressAt == nil, !clicking else { return }
        if !snapshots.isEmpty {
            openCard()
            return
        }
        released = true
        finish()
    }

    /// The tap was off for a moment. A press it holds may have ended unseen, and would keep
    /// `release` from ending the hold: drop it, unless the button is still down (a drag goes
    /// on). The hold ends here if the keys went up too.
    private func missedEvents() {
        guard state.phase == .hover, !finished else { return }
        if pressAt != nil, CGEventSource.buttonState(.combinedSessionState, button: .left) { return }
        pressAt = nil
        state.drag = nil
        state.dragBox = false
        let flags = NSEvent.modifierFlags
        if !SelectTrigger.isHeld(flags) { release() }
    }

    /// An event the tap saw. Returns true to keep it from the app under the pointer.
    private func tapped(_ type: CGEventType, _ event: CGEvent) -> Bool {
        guard !finished else { return false }
        if type == .keyDown {
            // Before the click, a key is the app's. After it, what you type is the comment: the
            // field takes the keyboard a moment later and gets these keys then.
            if state.phase == .hover {
                // In the mode that stays, or while picks are already collected, Esc leaves it.
                // Every other key is the app's.
                let isEsc = event.getIntegerValueField(.keyboardEventKeycode) == Int64(kVK_Escape)
                guard isEsc, isLatched || !snapshots.isEmpty else { return false }
                if isLatched { unlatch() } else { finish() }
                return true
            }
            if let e = NSEvent(cgEvent: event), Settings.showChatsKey.matches(e) {
                chatsWhenReady.toggle()
                return true
            }
            if let e = NSEvent(cgEvent: event), Self.isNewChatKey(e) {
                projectsWhenReady = true
                KeyLog.note("⌘N", "select card: opens the projects with the card")
                return true
            }
            if !event.flags.contains(.maskCommand), !event.flags.contains(.maskControl),
               let chars = NSEvent(cgEvent: event)?.characters,
               chars.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) {
                earlyKeys += chars
            }
            return true
        }
        // Clicked, and the screens are being captured: keep the button and the scroll from
        // the app until the overlays take them. A scroll over the pick already moves its level.
        if state.phase == .annotate, type == .scrollWheel, let e = NSEvent(cgEvent: event) {
            _ = scrollAfterPick(e, at: event.location)
            return true
        }
        guard state.phase == .hover else { return type != .mouseMoved && type != .flagsChanged }
        let p = event.location
        switch type {
        case .flagsChanged:
            // The box key changes a drag at once, without a move.
            if let start = pressAt, state.drag != nil, let p = state.pointer { dragMoved(from: start, to: p, flags: event.flags) }
            if !SelectTrigger.isHeld(event.flags) { release() }
            return false
        case .mouseMoved:
            // The pointer still moves, but the app does not see it: its hover state stays as it
            // was when the keys went down. Else pointing at an element that hides on hover (a
            // chat row's status in T3 Code) hides it before it can be picked.
            hover(p)
            return true
        case .leftMouseDown:
            pressAt = p
            boxKeyAtPress = boxKey(event.flags)
            state.dragBox = boxKeyAtPress
            return true
        case .leftMouseDragged:
            guard let start = pressAt else { return false }
            state.pointer = p
            // Under `clickSlop` it is still a click; once a drag, it stays one.
            if state.drag != nil || hypot(p.x - start.x, p.y - start.y) >= DragSwitch.clickSlop {
                // From text, the drag selects whole words; elsewhere it is a rectangle.
                picker.drag(from: start, to: p)
                dragMoved(from: start, to: p, flags: event.flags)
            }
            return true
        case .leftMouseUp:
            // A button that went down before select mode showed belongs to the app.
            guard pressAt != nil else { return false }
            pressAt = nil
            let wasBox = state.dragBox
            state.dragBox = false
            // Stay in collecting while ⌃⌥ is still held (not latched); release opens the card.
            // Latched plain click opens the card immediately, as before.
            let held = SelectTrigger.isHeld(event.flags)
            let keepCollecting = asksComment && held
            if let d = state.drag {
                let words = picker.dragsText == true && !wasBox ? picker.hasRegion ? picker.selection : nil : nil
                picker.endDrag()
                state.drag = nil
                if let words {
                    addOrTogglePick(words, region: false, isDrag: true, keepCollecting: keepCollecting)
                } else {
                    addOrTogglePick(d, region: true, isDrag: true, keepCollecting: keepCollecting)
                }
            } else if let h = state.highlight {
                addOrTogglePick(h, region: false, isDrag: false, keepCollecting: keepCollecting)
            } else {
                // Clicked before the first probe answered: collect or comment on what it finds.
                clicking = true
                picker.pickNow(at: p, accept: { [weak self] in
                    guard let self, self.clicking else { return false }
                    self.clicking = false
                    return !self.finished && self.state.phase == .hover
                }) { [weak self] in
                    guard let self else { return }
                    self.state.pointer = p
                    let flags = NSEvent.modifierFlags
                    let stillHeld = SelectTrigger.isHeld(flags)
                    if let h = self.state.highlight {
                        self.addOrTogglePick(h, region: false, isDrag: false, keepCollecting: self.asksComment && stillHeld)
                    }
                    if !stillHeld { self.release() }
                }
                return true
            }
            // Nothing to comment on (or all picks toggled off), and the keys went up: end hold.
            if !held { release() }
            return true
        case .scrollWheel:
            if let e = NSEvent(cgEvent: event) { picker.scroll(e, onNavigate: beginNavigation) }
            select?.onScroll()
            return true
        default:
            return false
        }
    }

    /// After the click, while the card is up and nothing is sent: a scroll over a saved pick
    /// moves it one level up or down (making it active); while collecting, scroll adjusts the
    /// live hovered candidate. With the select keys held (or latched) it scrolls anywhere.
    /// Over the card or its chat list the scroll is theirs. The card stays put (`cardAnchor`)
    /// and the note and its focus stay. A box has no levels. Returns true when used.
    private func scrollAfterPick(_ e: NSEvent, at p: CGPoint) -> Bool {
        guard state.phase == .annotate, !finished else { return false }
        if state.collecting {
            picker.scroll(e, onNavigate: beginNavigation)
            select?.onScroll()
            return true
        }
        if state.cardArea?.insetBy(dx: -4, dy: -4).contains(p) == true { return false }
        // Find the smallest saved pick under the pointer, if any.
        var hitSnap: ScreenPicker.PickSnapshot?
        var smallestArea = CGFloat.infinity
        for snapshot in snapshots {
            guard let frame = snapshot.frame, frame.insetBy(dx: -8, dy: -8).contains(p) else { continue }
            let area = frame.width * frame.height
            if area < smallestArea {
                smallestArea = area
                hitSnap = snapshot
            }
        }
        if let hitSnap, hitSnap.id != state.activePickID {
            state.activePickID = hitSnap.id
            picker.restore(hitSnap)
        }
        let overPick = hitSnap != nil || state.selection?.insetBy(dx: -8, dy: -8).contains(p) == true
        guard overPick || isLatched || SelectTrigger.isHeld(e.modifierFlags) else { return false }
        guard picker.region == nil else { return true }
        if state.cardAnchor == nil { state.cardAnchor = state.selection }
        picker.scroll(e, onNavigate: beginNavigation)
        syncActiveSnapshotFromPicker()
        return true
    }

    /// `--select-scroll`: a scroll at `p` after the click, as the overlays get it.
    func scrollForCheck(_ e: NSEvent, at p: CGPoint) -> Bool { scrollAfterPick(e, at: p) }
    /// `--select-scroll`: the note field has the keyboard.
    var commentFocusedForCheck: Bool {
        guard let keyPanel, keyPanel.isKeyWindow else { return false }
        return (keyPanel.firstResponder as? NSTextView)?.isEditable == true
    }
    /// `--select-scroll`: ends select mode without a pick, as Esc does.
    func endForCheck() { finish() }
    /// `--select-scroll`: a click after the first one, which moves the pick.
    func repickForCheck(at p: CGPoint) { repick(at: p) }

    /// The box key is down in `flags` (`DragSwitch.boxKey`).
    private func boxKey(_ flags: CGEventFlags) -> Bool {
        DragSwitch.boxKey(flags, holdKeys: SelectTrigger.keys, held: !isLatched)
    }

    /// A drag from `start` is at `p`: words in the start's text flow, or a box
    /// (`DragSwitch.mode`). Until the picker knows whether text is under the press, it stays
    /// as it was.
    private func dragMoved(from start: CGPoint, to p: CGPoint, flags: CGEventFlags, heldForBoxKey: Bool? = nil) {
        let key = heldForBoxKey.map { DragSwitch.boxKey(flags, holdKeys: SelectTrigger.keys, held: $0) } ?? boxKey(flags)
        let current: DragSwitch.Mode = state.dragBox ? .box : .text
        let mode: DragSwitch.Mode
        switch picker.dragsText {
        case nil: mode = key ? .box : current
        case false: mode = .box
        case true: mode = DragSwitch.mode(current: current, start: start, pointer: p, flow: picker.dragFlow, boxKey: key)
        }
        let boxAtPress = state.phase == .annotate ? annotateBoxKeyAtPress : boxKeyAtPress
        if mode == .box {
            // From text, the box starts outside the start word; with the box key down at the
            // press, or off text, at the press.
            let word = boxAtPress || picker.dragsText != true ? nil : picker.dragFlow?.startWord
            state.drag = DragSwitch.box(start: start, pointer: p, word: word)
        } else {
            state.drag = CGRect(x: min(start.x, p.x), y: min(start.y, p.y), width: abs(p.x - start.x), height: abs(p.y - start.y))
        }
        if (mode == .box) != state.dragBox { state.dragBox = mode == .box }
    }

    /// Adds a pick to the collection, or toggles off an exact duplicate when collecting via click.
    /// Captures each pick immediately; opens the shared comment card when `keepCollecting` is false.
    private func addOrTogglePick(_ rect: CGRect, region: Bool, isDrag: Bool, keepCollecting: Bool) {
        guard rect.width >= 4, rect.height >= 4, !finished else { return }
        guard Permission.screenRecording.isGranted || picker.capturesForCheck != nil else {
            unsent = true
            finish()
            return
        }
        // Clicking an already-selected exact target while collecting removes that exact item
        // (without removing a parent when clicking a smaller child inside it).
        if !isDrag, keepCollecting || (state.phase == .annotate && state.collecting),
           let existing = snapshots.firstIndex(where: { $0.frame?.isSame(as: rect) == true }) {
            let removedID = snapshots[existing].id
            snapshots.remove(at: existing)
            if state.activePickID == removedID { state.activePickID = snapshots.last?.id }
            syncPicks()
            if routeAnchorID == removedID { moveAnchor() }
            if !keepCollecting, state.phase == .annotate { finishCollecting() }
            return
        }
        guard let snap = picker.snapshot(region: region ? rect : nil) else { return }
        let id = snap.id
        snapshots.append(snap)
        state.activePickID = id
        syncPicks()
        if region {
            picker.probeWindow(for: rect, accept: { [weak self] in self?.finished == false }) { [weak self] result in
                guard let self, let i = self.snapshots.firstIndex(where: { $0.id == id }) else { return }
                self.picker.applyChain(result, to: &self.snapshots[i])
                if self.state.phase == .annotate, !self.state.collecting, self.state.activePickID == id {
                    self.picker.restore(self.snapshots[i])
                }
            }
        }
        if routeAnchorID == nil {
            pickedAt = .now
            routeAnchorID = id
        }
        captureSnapshot(id: id, around: rect)
        // Ask for comment is off: act immediately on the first pick, as before.
        if !asksComment {
            picker.cancelPending()
            restoreActiveSnapshot()
            sendTo = select?.target()
            sendWhenFrozen = state.enterSends
            withAnimation(Motion.content) { state.phase = .annotate; state.collecting = false }
            if allCaptured { commit(now: state.enterSends) }
            return
        }
        if keepCollecting {
            picker.clearRegion()
            picker.resetLevel()
        } else if state.phase == .hover {
            openCard()
        } else if state.phase == .annotate {
            finishCollecting()
        }
    }

    /// Captures the screens for one snapshot (`id`). Runs in the background so capture work
    /// overlaps with the user releasing `⌃⌥` or picking the next item.
    private func captureSnapshot(id: UUID, around rect: CGRect) {
        if picker.isFrozen {
            if let i = snapshots.firstIndex(where: { $0.id == id }) { snapshots[i].captured = true }
            captured = allCaptured
            reportAnchor()
            if let now = sendWhenFrozen, allCaptured { commit(now: now) }
            return
        }
        captured = false
        Task { [weak self, picker] in
            let shot = await picker.captureForPick(around: rect)
            guard let self, !self.finished else { return }
            if let i = self.snapshots.firstIndex(where: { $0.id == id }) {
                self.snapshots[i].frozen = shot.frozen
                self.snapshots[i].frozenWindows = shot.windows
                self.snapshots[i].captured = true
            }
            self.captured = self.allCaptured
            self.reportAnchor()
            if let now = self.sendWhenFrozen, self.allCaptured {
                self.commit(now: now)
            } else if self.state.phase == .annotate, !self.state.collecting, self.tap != nil, self.allCaptured {
                self.takeOver()
            }
        }
    }

    /// Opens the shared comment card beside the latest pick and hands over keyboard focus.
    private func openCard() {
        guard state.phase == .hover, !finished, !snapshots.isEmpty else { return }
        picker.cancelPending()
        restoreActiveSnapshot()
        state.cardAnchor = activeSnapshotIndex.flatMap { snapshots[$0].frame }
        sendTo = select?.target()
        cardOpenedOnce = true
        withAnimation(Motion.content) {
            state.phase = .annotate
            state.collecting = false
            state.addOneMode = false
        }
        if allCaptured || picker.isFrozen {
            captured = allCaptured
            takeOver()
            return
        }
        // A slow capture must not keep the comment field waiting.
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self, self.asksComment, self.state.phase == .annotate, !self.state.collecting else { return }
            self.takeOver()
        }
    }

    /// Temporarily hides the card to collect more selections while preserving note, caret and
    /// destination. Triggered by holding `⌃⌥` again in `.annotate`, or clicking `+` in the card.
    private func enterCollectingFromAnnotate(addOne: Bool) {
        guard state.phase == .annotate, !finished, !state.collecting, sendWhenFrozen == nil else { return }
        if let editor = keyPanel?.firstResponder as? NSTextView { savedCaret = editor.selectedRange }
        syncActiveSnapshotFromPicker()
        state.chatsOpen = false
        picker.clearHover()
        withAnimation(Motion.hold) {
            state.collecting = true
            state.addOneMode = addOne
        }
        hover(ScreenSpace.mouse())
    }

    /// Returns from collecting in `.annotate` back to the shared comment card, or exits if all
    /// selections were removed (preserving any draft via `LeftNote`).
    private func finishCollecting() {
        guard state.phase == .annotate, state.collecting, !finished, annotatePressAt == nil, !clicking else { return }
        if snapshots.isEmpty {
            finish()
            return
        }
        picker.cancelPending()
        restoreActiveSnapshot()
        // Reposition once after collecting more items if the active pick changed or the old
        // anchor was removed.
        if let activeFrame = activeSnapshotIndex.flatMap({ snapshots[$0].frame }) {
            state.cardAnchor = activeFrame
        }
        withAnimation(Motion.content) {
            state.collecting = false
            state.addOneMode = false
        }
        focusComment()
    }

    /// Handles modifier changes while `.annotate` is active: holding `⌃⌥` resumes collecting
    /// immediately (no 150 ms delay); releasing `⌃⌥` returns to the card once any drag ends.
    private func handleAnnotateFlags(_ flags: NSEvent.ModifierFlags) {
        guard state.phase == .annotate, !finished else { return }
        let cgFlags = CGEventFlags(rawValue: UInt64(flags.rawValue))
        if let start = annotatePressAt, state.drag != nil, let p = state.pointer {
            dragMoved(from: start, to: p, flags: cgFlags, heldForBoxKey: pressAddMode && !state.addOneMode)
        }
        let mods = flags.intersection(SelectTrigger.candidates)
        if !state.collecting {
            if mods == SelectTrigger.keys, !state.chatsOpen, sendWhenFrozen == nil {
                enterCollectingFromAnnotate(addOne: false)
            }
        } else if !state.addOneMode, !SelectTrigger.isHeld(flags) {
            finishCollecting()
        }
    }

    /// Mouse press outside the comment card while in `.annotate`. Decides add vs replace at
    /// mouse-down so releasing `⌃⌥` mid-drag never erases earlier selections.
    private func annotatePressDown(at p: CGPoint, flags: NSEvent.ModifierFlags) {
        guard state.phase == .annotate, !finished, sendWhenFrozen == nil else { return }
        annotatePressAt = p
        pressAddMode = state.collecting || SelectTrigger.isHeld(flags)
        let cgFlags = CGEventFlags(rawValue: UInt64(flags.rawValue))
        annotateBoxKeyAtPress = DragSwitch.boxKey(cgFlags, holdKeys: SelectTrigger.keys, held: pressAddMode && !state.addOneMode)
        state.dragBox = annotateBoxKeyAtPress
        state.pointer = p
    }

    /// Mouse drag outside the comment card while in `.annotate`: reuses `DragSwitch` so both
    /// replace-drags and add-drags support text selection and box drags consistently.
    private func annotatePressDrag(to p: CGPoint, flags: NSEvent.ModifierFlags) {
        guard state.phase == .annotate, !finished, let start = annotatePressAt else { return }
        state.pointer = p
        let cgFlags = CGEventFlags(rawValue: UInt64(flags.rawValue))
        if state.drag != nil || hypot(p.x - start.x, p.y - start.y) >= DragSwitch.clickSlop {
            picker.drag(from: start, to: p)
            dragMoved(from: start, to: p, flags: cgFlags, heldForBoxKey: pressAddMode && !state.addOneMode)
        }
    }

    /// Mouse release outside the comment card while in `.annotate`: adds if `pressAddMode`,
    /// otherwise replaces the entire selection while preserving the note.
    private func annotatePressUp(at p: CGPoint, flags: NSEvent.ModifierFlags) {
        guard state.phase == .annotate, !finished, annotatePressAt != nil else { return }
        annotatePressAt = nil
        let adding = pressAddMode
        let wasBox = state.dragBox
        state.dragBox = false
        let heldNow = SelectTrigger.isHeld(flags)
        if let d = state.drag {
            let words = picker.dragsText == true && !wasBox ? (picker.hasRegion ? picker.selection : nil) : nil
            picker.endDrag()
            state.drag = nil
            if adding {
                let keep = !state.addOneMode && heldNow
                if let words {
                    addOrTogglePick(words, region: false, isDrag: true, keepCollecting: keep)
                } else {
                    addOrTogglePick(d, region: true, isDrag: true, keepCollecting: keep)
                }
                if !keep, state.collecting { finishCollecting() }
            } else if let words {
                replaceWithCurrentSelection(words, region: false)
            } else {
                replaceWithRegion(d)
            }
            return
        }
        // Plain click vs add-click.
        if adding {
            let keep = !state.addOneMode && heldNow
            if state.collecting, let h = state.highlight, h.insetBy(dx: -4, dy: -4).contains(p) {
                addOrTogglePick(h, region: false, isDrag: false, keepCollecting: keep)
                if !keep, state.collecting { finishCollecting() }
            } else {
                clicking = true
                picker.pickNow(at: p, accept: { [weak self] in
                    guard let self, self.clicking else { return false }
                    self.clicking = false
                    return !self.finished && self.state.phase == .annotate
                }) { [weak self] in
                    guard let self else { return }
                    self.state.pointer = p
                    let stillHeld = SelectTrigger.isHeld(NSEvent.modifierFlags)
                    let keepNow = !self.state.addOneMode && stillHeld
                    if let h = self.state.highlight {
                        self.addOrTogglePick(h, region: false, isDrag: false, keepCollecting: keepNow)
                    }
                    if !keepNow, self.state.collecting { self.finishCollecting() }
                }
            }
        } else {
            repick(at: p)
        }
    }

    /// Removes one saved selection by id (clicking its `×` in `.annotate`). Keeping the card
    /// stationary; removing the last returns to picking with the draft preserved.
    private func removePick(id: UUID) {
        guard state.phase == .annotate, !finished, sendWhenFrozen == nil,
              let i = snapshots.firstIndex(where: { $0.id == id }) else { return }
        snapshots.remove(at: i)
        if snapshots.isEmpty {
            routeAnchorID = nil
            state.activePickID = nil
            syncPicks()
            enterCollectingFromAnnotate(addOne: true)
            return
        }
        if state.activePickID == id {
            state.activePickID = snapshots.last?.id
            restoreActiveSnapshot()
        }
        syncPicks()
        if routeAnchorID == id { moveAnchor() }
    }

    /// The anchor was removed: the earliest pick left takes its place. Routing gets it now, or
    /// when its capture ends. With a chat chosen by hand there is nothing left to route.
    private func moveAnchor() {
        routeAnchorID = snapshots.first?.id
        if byHand { reportedAnchorID = routeAnchorID }
        reportAnchor()
    }

    /// Synchronizes `state.picks` from `snapshots`.
    private func syncPicks() {
        let built: [SelectPick] = snapshots.compactMap { s in
            guard let frame = s.frame else { return nil }
            return SelectPick(id: s.id, frame: frame, textLines: s.textLines, outlines: s.outlines, label: s.label, isRegion: s.isRegion)
        }
        withAnimation(Motion.snappy) { state.picks = built }
    }

    /// Restores the active snapshot into `picker` so single-pick views, scroll and `⌃J/K/H/L`
    /// operate directly on it.
    private func restoreActiveSnapshot() {
        guard let i = activeSnapshotIndex else { return }
        state.activePickID = snapshots[i].id
        picker.restore(snapshots[i])
    }

    /// Writes `picker`'s updated chain/level back into the active snapshot and refreshes `state.picks`.
    private func syncActiveSnapshotFromPicker() {
        guard let i = activeSnapshotIndex else { return }
        picker.sync(&snapshots[i])
        syncPicks()
    }

    /// Replaces the entire selection with the current picker selection (e.g. text drag in `.annotate`).
    private func replaceWithCurrentSelection(_ rect: CGRect, region: Bool) {
        guard rect.width >= 4, rect.height >= 4, let snap = picker.snapshot(region: region ? rect : nil) else { return }
        pickedAt = .now
        state.cardAnchor = snap.frame
        snapshots = [snap]
        state.activePickID = snap.id
        routeAnchorID = snap.id
        syncPicks()
        captureSnapshot(id: snap.id, around: rect)
    }

    /// Replaces the entire selection with a dragged box in `.annotate`.
    private func replaceWithRegion(_ rect: CGRect) {
        guard rect.width >= 4, rect.height >= 4 else { return }
        pickedAt = .now
        selectRegion(rect)
        guard let snap = picker.snapshot(region: rect) else { return }
        let id = snap.id
        state.cardAnchor = rect
        snapshots = [snap]
        state.activePickID = id
        routeAnchorID = id
        syncPicks()
        picker.probeWindow(for: rect, accept: { [weak self] in self?.finished == false }) { [weak self] result in
            guard let self, let i = self.snapshots.firstIndex(where: { $0.id == id }) else { return }
            self.picker.applyChain(result, to: &self.snapshots[i])
            if self.state.activePickID == id { self.picker.restore(self.snapshots[i]) }
        }
        captureSnapshot(id: id, around: rect)
    }

    /// The overlays take the pointer and the keyboard for the comment field. T3 Notch does not
    /// become the active app, so the app you were in keeps its look.
    private func takeOver() {
        guard state.phase == .annotate, !finished, let tap else { return }
        tap.stop()
        self.tap = nil
        // A note left on a card Esc closed comes back first; keys typed since go after it.
        let left = Self.leftNote(for: state.selection)
        Self.leftNote = nil
        state.comment = (left ?? "") + state.comment + earlyKeys
        earlyKeys = ""
        for w in windows { w.ignoresMouseEvents = false }
        let front = NSWorkspace.shared.frontmostApplication
        if front?.processIdentifier != ProcessInfo.processInfo.processIdentifier { previousApp = front }
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self else { return e }
            return MainActor.assumeIsolated { self.key(e) } ? nil : e
        } as Any)
        // Holding ⌃⌥ again while commenting immediately resumes collecting (no 150 ms delay).
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] e in
            MainActor.assumeIsolated { self?.handleAnnotateFlags(e.modifierFlags) }
            return e
        } as Any)
        // Mouse moves on any screen update live hover while collecting, and saved-pick × hover.
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] e in
            MainActor.assumeIsolated {
                if self?.state.drag == nil { self?.hover(ScreenSpace.mouse()) }
            }
            return e
        } as Any)
        // A scroll over a saved pick changes its level; while collecting it scrolls the live hover.
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] e in
            let used = MainActor.assumeIsolated { self?.scrollAfterPick(e, at: ScreenSpace.mouse()) ?? false }
            return used ? nil : e
        } as Any)
        // Another app took the keyboard (⌘⇥, a dialog): leave, or ⏎ and Esc would go to it.
        // A click on another screen's overlay only moves the keyboard between our windows.
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: nil, queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, !self.windows.contains(where: \.isKeyWindow) else { return }
                    self.interrupted()
                }
            }
        }
        keyTap.onShortcut = { [weak self] e, name in
            guard let self, !self.state.collecting, Self.isNewChatKey(e) else { return false }
            KeyLog.note(name, "select card (key tap): " + self.showProjects())
            return true
        }
        keyTap.setRunning(true)
        focusComment()
        if chatsWhenReady || projectsWhenReady {
            let projects = projectsWhenReady
            chatsWhenReady = false
            projectsWhenReady = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                if projects { _ = self?.showProjects() } else { self?.setChats(true) }
            }
        }
    }

    /// ⌘N alone. ⌃N is "down" in the lists.
    private static func isNewChatKey(_ e: NSEvent) -> Bool {
        e.keyCode == UInt16(kVK_ANSI_N) && e.modifierFlags.intersection([.command, .shift, .control, .option]) == .command
    }

    /// ⌘N on the card or in its chat list: the list shows the projects for a new chat, as the
    /// island's ⌘N does (`PanelController.showNewChatPicker`): ranked by routing, with the note
    /// and the selection as the draft. Returns what happened, for the `keys` log.
    @discardableResult
    func showProjects() -> String {
        guard state.phase == .annotate, !finished, let select else { return "refused: no card" }
        if sendWhenFrozen != nil { return "refused: ⏎ was pressed, so the chat is set" }
        if state.chatsOpen && state.picker.projects { return "the projects already show" }
        let count = select.store.newChatProjects.count
        let fromList = state.chatsOpen
        withAnimation(Motion.content) {
            state.chatsOpen = true
            state.picker.showProjects(fromList: fromList)
            newChatRouting.start(store: select.store, picker: state.picker, draft: state.comment, clips: [],
                                 frontApp: previousApp, selection: selectionFacts, image: selectionImage)
        }
        focusCardField(search: true)
        return (count == 0 ? "no projects: " + select.store.newChatEmptyReason(query: "") : "\(count) projects")
            + (fromList ? ", from the chat list" : "")
    }

    /// Going to another app is not a wish to delete what you wrote: the selection(s) and their
    /// comment go to the island and wait there.
    private func interrupted() {
        if !finished, !state.comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if !state.collecting { syncActiveSnapshotFromPicker() }
            takeClips()
            kept = !state.clips.isEmpty
        }
        finish()
    }

    /// Gives the keyboard to the comment field, on the screen that shows it now.
    private func focusComment() {
        guard state.phase == .annotate, !state.collecting, !finished, tap == nil, let screen = state.cardScreen,
              let i = state.screens.firstIndex(of: screen), windows.indices.contains(i) else { return }
        let host = windows[i]
        if !host.isKeyWindow { host.makeKey() }
        keyPanel = host
        let restoreCaret = savedCaret
        savedCaret = nil
        // SwiftUI's FocusState is unreliable in a non-activating panel, so focus the field
        // through AppKit once SwiftUI has mounted it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self, weak host] in
            guard let self, !self.finished, !self.state.collecting, let host, host.isKeyWindow,
                  (host.firstResponder as? NSTextView)?.isEditable != true,
                  let field = host.contentView?.firstEditableText, host.makeFirstResponder(field),
                  let editor = host.firstResponder as? NSTextView else { return }
            let len = editor.string.utf16.count
            if let r = restoreCaret {
                let loc = min(r.location, len)
                editor.selectedRange = NSRange(location: loc, length: min(r.length, len - loc))
            } else {
                // A text field selects its text when it takes focus: put the cursor at the end.
                editor.selectedRange = NSRange(location: len, length: 0)
            }
        }
    }

    /// Keys while the comment field is open (or while temporarily collecting more picks).
    /// Returns true when the key was used; the others type into the field.
    private func commentKey(_ e: NSEvent) -> Bool {
        guard state.phase == .annotate, !finished else { return false }
        if state.collecting {
            if Int(e.keyCode) == kVK_Escape {
                if state.addOneMode && !snapshots.isEmpty {
                    finishCollecting()
                } else {
                    finish()
                }
                return true
            }
            return true
        }
        let editor = keyPanel?.firstResponder as? NSTextView
        // An input method is composing: ⏎ and Esc are its keys.
        if editor?.hasMarkedText() == true { return false }
        let mods = e.modifierFlags.intersection([.command, .shift, .control, .option])
        // ⌃ alone, or with the select keys still held from the click.
        let control = mods == .control || mods == SelectTrigger.keys.union(.control)
        if Settings.showChatsKey.matches(e) {
            setChats(!state.chatsOpen)
            return true
        }
        // Here only when the key tap did not take it (no Accessibility, or the tap is off).
        if Self.isNewChatKey(e) {
            KeyLog.note("⌘N", "select card: " + showProjects())
            return true
        }
        if state.chatsOpen { return chatsKey(e, mods: mods, control: control) }
        switch Int(e.keyCode) {
        case kVK_Escape:
            finish()
        case kVK_Return, kVK_ANSI_KeypadEnter:
            if mods == .shift {
                editor?.insertNewlineIgnoringFieldEditor(nil)
                return true
            }
            guard mods.isEmpty || mods == .command else { return false }
            if sendWhenFrozen == nil { sendTo = select?.target() }
            // ⏎ does what the setting says, ⌘⏎ the other.
            commit(now: mods == .command ? !state.enterSends : state.enterSends)
        case kVK_Tab where mods.subtracting(.shift).isEmpty: // ⇥ / ⇧⇥: the chat it goes to
            guard sendWhenFrozen == nil else { return true } // ⏎ was pressed: the chat is set
            // With routing's chip, ⇥ swaps its two chats; else it goes to the next chat.
            if state.route != nil { swapRoute(); return true }
            byHand = true
            select?.cycle(mods.contains(.shift) ? -1 : 1)
            showDestination()
        case kVK_ANSI_K where control, kVK_ANSI_P where control: keyboardStep(1)
        case kVK_ANSI_J where control, kVK_ANSI_N where control: keyboardStep(-1)
        case kVK_ANSI_H where control: sibling(-1)
        case kVK_ANSI_L where control: sibling(1)
        default: return false
        }
        return true
    }

    /// Keys while the chat list is open, as in the island's list. The others type in its search.
    private func chatsKey(_ e: NSEvent, mods: NSEvent.ModifierFlags, control: Bool) -> Bool {
        switch Int(e.keyCode) {
        case kVK_Escape: // one level back: from the projects to the chats they came from, else to the comment
            if state.picker.projects && state.picker.projectsFromList { backToChats() } else { setChats(false) }
        case kVK_Delete where state.picker.projects && state.picker.query.isEmpty && mods.isEmpty:
            backToChats() // ⌫ in an empty search goes back to the chats, as in T3
        case kVK_Return, kVK_ANSI_KeypadEnter: pickChat(state.picker.index)
        case kVK_DownArrow where mods.isEmpty: state.picker.move(by: 1)
        case kVK_UpArrow where mods.isEmpty: state.picker.move(by: -1)
        case kVK_ANSI_J where control, kVK_ANSI_N where control: state.picker.move(by: 1)
        case kVK_ANSI_K where control, kVK_ANSI_P where control: state.picker.move(by: -1)
        case kVK_Tab: break
        default: return false
        }
        return true
    }

    private func backToChats() {
        withAnimation(Motion.content) { if let store = select?.store { state.picker.reset(on: store) } }
    }

    /// Opens or closes the chat list beside the comment card. It opens on the chat the
    /// selection goes to now. Once ⏎ was pressed the chat is set, so it does not open.
    private func setChats(_ open: Bool) {
        guard state.phase == .annotate, !finished, select != nil, state.chatsOpen != open else { return }
        if open, sendWhenFrozen != nil { return }
        withAnimation(Motion.content) {
            state.chatsOpen = open
            if let store = select?.store {
                state.picker.clearPrior()
                if open, let p = select?.prior(), !p.scores.isEmpty || !p.chosen.isEmpty { state.picker.prior = .make(p) }
                state.picker.reset(on: store)
            }
        }
        focusCardField(search: open)
    }

    /// The router's prior changed (`RouterSession.onPrior`): the open chat list takes it, with
    /// no row moving under a search (`PickerState.offerPrior`).
    func offerPrior(_ p: RouterPrior) {
        guard state.chatsOpen, let store = select?.store else { return }
        state.picker.offerPrior(.make(p), store: store)
    }

    /// The card names the chat the selection goes to: a chat, or a new chat in a project.
    private func showDestination() {
        state.destination = select?.title() ?? ""
        state.destinationIsNew = ChatKey.isNewChat(select?.target())
        state.destinationProject = state.destinationIsNew ? select?.store.newChatProject(select?.target()) : nil
    }

    /// A chat picked in the card's list: the selection goes there, and the comment has the
    /// keys again.
    private func pickChat(_ i: Int) {
        guard let select, sendWhenFrozen == nil else { return }
        let rows = select.store.pickerRows(state.picker)
        guard rows.indices.contains(i), let id = rows[i]["key"].string else { return }
        select.store.notePick(id)
        select.choose(id)
        byHand = true
        showDestination()
        withAnimation(Motion.snappy) { state.route = nil }
        setChats(false)
    }

    /// A chat was chosen by hand (⇥ or the list): routing's answers no longer show.
    private var byHand = false

    /// Routing's answer came: the card's chat row shows it. A chat chosen by hand, a swap of
    /// the chip, or ⏎ is final, so a later answer changes nothing.
    func showRoute(_ route: CardRoute?) {
        guard select != nil, !finished, !byHand, sendWhenFrozen == nil, sending == nil,
              state.route?.chosen != true, state.route != route else { return }
        withAnimation(Motion.snappy) { state.route = route }
    }

    /// ⇥ or a click on the chip: the selection goes to the other of routing's two chats. The
    /// choice is the user's, so it is final; another ⇥ swaps back.
    private func swapRoute() {
        guard var route = state.route, let select, !finished, sendWhenFrozen == nil else { return }
        route.toModel.toggle()
        route.chosen = true
        withAnimation(Motion.snappy) { state.route = route }
        select.chooseRoute(route.destination.key)
        showDestination()
    }

    /// Gives the keyboard to the comment field or to the list's search field, once SwiftUI
    /// has them on screen.
    private func focusCardField(search: Bool) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, !self.finished, let host = self.keyPanel, host.isKeyWindow,
                  let fields = host.contentView?.editableTexts, !fields.isEmpty else { return }
            // In window coordinates a higher field has a larger y.
            let byHeight = fields.sorted { $0.convert($0.bounds, to: nil).midY > $1.convert($1.bounds, to: nil).midY }
            // While the list fades out its search field is still there: tell them apart by place.
            var field = byHeight[0]
            if byHeight.count > 1 {
                let upper = byHeight[0], lower = byHeight[byHeight.count - 1]
                field = search == self.state.chatsAbove ? upper : lower
            }
            guard host.makeFirstResponder(field), let editor = host.firstResponder as? NSTextView else { return }
            editor.selectedRange = NSRange(location: editor.string.utf16.count, length: 0)
        }
    }

    /// A plain click outside the comment field replaces the entire selection with what is under
    /// the pointer. The comment stays.
    private func repick(at p: CGPoint) {
        guard state.phase == .annotate, !finished else { return }
        pickedAt = .now
        state.cardAnchor = nil // the card moves with a new pick
        picker.repick(at: p, accept: { [weak self] in self?.finished == false }) { [weak self] in
            guard let self, let snap = self.picker.snapshot() else { return }
            self.state.pointer = p
            self.snapshots = [snap]
            self.state.activePickID = snap.id
            self.routeAnchorID = snap.id
            self.state.cardAnchor = snap.frame
            self.syncPicks()
            self.captureSnapshot(id: snap.id, around: snap.frame ?? .zero)
        }
    }

    /// Hands the anchor to routing, once, when its capture has ended.
    private func reportAnchor() {
        guard let id = routeAnchorID, id != reportedAnchorID,
              let snap = snapshots.first(where: { $0.id == id }), snap.captured else { return }
        reportedAnchorID = id
        report(snap)
    }

    /// Hands a pick's picture to `Select.onCapture`, with what is quickly known of where it is.
    /// `quick` hands it over at once, without the address, for a pick that goes on right away.
    private func report(_ snap: ScreenPicker.PickSnapshot, quick: Bool = false) {
        guard select != nil, !finished else { return }
        // For routing's log: how long the picture took to be ready after the click.
        let picked = pickedAt
        picker.facts(of: snap, quick: quick) { [weak self] image, facts in
            // The pick was removed or replaced while its address and text were read.
            guard let self, !self.finished, self.routeAnchorID == snap.id else { return }
            if let picked {
                let ms = { (d: Duration) in Int((d.seconds * 1000).rounded()) }
                let read = facts.read.map { ", page host \(ms($0)) ms" } ?? ""
                Routing.log.notice("picture \(ms(.now - picked), privacy: .public) ms after the pick\(read, privacy: .public)")
            }
            self.selectionFacts = RouteSelection(appName: facts.app, windowTitle: facts.window, host: facts.host,
                                                 path: facts.path, element: facts.element, pickedBy: facts.pickedBy,
                                                 devContext: facts.devContext, sourceFile: facts.sourceFile)
            self.selectionImage = image
            self.select?.onCapture(image, facts.app, facts.window, facts.host, facts.path, facts.element, facts.pickedBy,
                                   facts.devContext, facts.sourceFile, facts.pickedText)
            if !self.state.comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                self.select?.noteChanged(self.state.comment)
            }
        }
    }

    /// A dragged rectangle is the selection. It has no element, so look up its window for the
    /// agent's context.
    private func selectRegion(_ rect: CGRect) {
        picker.select(region: rect, accept: { [weak self] in self?.finished == false })
    }

    /// ⏎ or ⌘⏎: crops all selected picks out of their captured screens and ends. `now` sends
    /// them to the chat at once; else they go to the island. `finish` waits for what the agent
    /// should know about each pick.
    private func commit(now: Bool) {
        guard state.phase == .annotate, !finished, !snapshots.isEmpty else { return }
        if !state.collecting { syncActiveSnapshotFromPicker() }
        guard allCaptured else {
            sendWhenFrozen = now
            return
        }
        takeClips()
        if missing == 0 {
            sending = now
            // With no comment field, the click is the pick: routing gets the picture now, so its
            // verdict can come before the landing.
            if !asksComment { report(snapshots[0], quick: true) }
            select?.onPick(state.clips[0].thumbnail, snapshots[0].frame ?? .zero,
                           state.comment.trimmingCharacters(in: .whitespacesAndNewlines), now)
        } else {
            // Never a message with fewer selections than the card showed: the rest and the
            // note go to the island, which says what is missing.
            Permission.screenCaptureFailed()
            unsent = true
        }
        finish()
    }

    /// Cuts each pick out of its own picture and starts reading its context. Counts the picks
    /// that have none.
    private func takeClips() {
        let built = snapshots.compactMap { snap in
            snap.captured ? picker.clip(of: snap).map { (clip: $0, snap: snap) } : nil
        }
        missing = snapshots.count - built.count
        state.clips = built.map(\.clip)
        for (clip, snap) in built { readContext(of: clip.id, snapshot: snap) }
    }

    /// Select mode ends: the app gets its scroll, its clicks and its keyboard back.
    private func leaveSelect() {
        tap?.stop()
        tap = nil
        keyTap.setRunning(false)
        picker.end()
        for w in windows { w.ignoresMouseEvents = true }
        guard let keyPanel, keyPanel.isKeyWindow else { return }
        keyPanel.resignKey()
        previousApp?.activate()
    }

}

// MARK: - State

@Observable
@MainActor
final class ClipState {
    /// Clip mode, or select mode's two steps: `hover` while ⌃⌥ is held (live screen, no
    /// focus), then `annotate` once a click opened the comment field (frozen screens).
    enum Phase { case clip, hover, annotate }

    /// What is picked, and the pictures it is cut from (see `ScreenPicker`).
    let screenPicker = ScreenPicker()

    var active = false
    var phase = Phase.clip
    /// Select mode stays on with the keys up: it looks as clip mode does, so the mode shows.
    var latched = false
    /// Saved selections in select mode, in selection order.
    var picks: [ClipController.SelectPick] = []
    /// The active saved selection (latest added, or the one scrolled in `.annotate`).
    var activePickID: UUID?
    /// True while temporarily hiding the comment card to collect more selections (`⌃⌥` held
    /// again, or `+` clicked).
    var collecting = false
    /// True when collecting was started from the card's `+` button (hands-free add-one).
    var addOneMode = false
    /// True whenever live hover / collecting is active.
    var isCollecting: Bool { phase == .hover || collecting }
    /// The active saved pick, if any.
    var activePick: ClipController.SelectPick? {
        activePickID.flatMap { id in picks.first { $0.id == id } } ?? picks.last
    }
    /// Select mode froze the screens as it started: they show frozen while you pick.
    var freeze: Bool { screenPicker.isFrozen }
    /// ⏎ in the comment field sends the pick now; ⌘⏎ adds it. False: the other way round.
    var enterSends = false
    /// A pick opens the comment field (`Settings.selectComment`).
    var asksComment = true
    /// Every screen's frame, to choose the one that shows the comment field.
    var screens: [CGRect] {
        get { screenPicker.screens }
        set { screenPicker.screens = newValue }
    }
    /// Select mode: a dragged rectangle is the selection, in place of an element.
    var region: CGRect? { screenPicker.region }
    /// Select mode: the comment being written. Each change goes to routing (`onComment`).
    var comment = "" { didSet { if comment != oldValue { onComment?(comment) } } }
    @ObservationIgnored var onComment: ((String) -> Void)?
    /// The level you want (see `ScreenPicker.depth`).
    var depth: Int {
        get { screenPicker.depth }
        set { screenPicker.depth = newValue }
    }
    var drag: CGRect?
    /// The drag is a box (`DragSwitch`): over text it selects words until the pointer leaves
    /// the text flow, or while the box key is down.
    var dragBox = false
    /// Where the pointer is (global), for the dot cursor.
    var pointer: CGPoint?
    var added: [CGRect] = []
    var clips: [Clip] = []
    /// Select mode: the title of the chat the comment goes to ("" for none).
    var destination = ""
    /// Select mode: the comment goes to a new chat in the project `destination` names.
    var destinationIsNew = false
    /// That project, for its icon.
    var destinationProject: JSON?
    /// Select mode: the chat list is open beside the comment card.
    var chatsOpen = false
    /// Select mode: routing's answer on the comment card, a pair of chats that ⇥ swaps. Nil
    /// without one, or once a chat was picked by hand.
    var route: CardRoute?
    /// Routing runs for this selection: the chat row has fixed room for the name, the chip and
    /// the hint, so an answer changes the row in place.
    var routing = false
    /// `--select-route-typing`: the card's parts as laid out, by name (`measuredForCheck`).
    @ObservationIgnored var framesForCheck: [String: CGRect] = [:]
    @ObservationIgnored var onSwap: (() -> Void)?
    /// That list's search and highlight, and where its rows come from.
    let picker = PickerState()
    @ObservationIgnored var store: Store?
    /// The list shows above the card (no room below it), so its search field is the upper one.
    @ObservationIgnored var chatsAbove = false
    @ObservationIgnored var onChats: ((Bool) -> Void)?
    @ObservationIgnored var onChatPicked: ((Int) -> Void)?
    @ObservationIgnored var onStartAdd: (() -> Void)?
    /// A navigation key moved the highlight: it wins over a saved clip under the pointer.
    var navigating = false
    @ObservationIgnored private let haptics = ClipHaptics()
    func hoverTap() { haptics.hover() }

    /// The saved clip under the pointer (newest wins), which a click removes.
    var hoveredSaved: Int? {
        guard drag == nil, !navigating, let p = pointer else { return nil }
        return added.lastIndex { $0.contains(p) }
    }

    var highlight: CGRect? {
        if let drag { return screenPicker.dragsText == true && !dragBox ? screenPicker.textRun?.bounds ?? drag : drag }
        if let i = hoveredSaved { return added[i] }
        return screenPicker.selection
    }

    /// Words dragged over, laid out as a text selection draws them: during a drag over text
    /// and for the pick it gives. Nil before a drag (hover) and for a click: the unit is then
    /// outlined (`outlines`, or one box).
    var textLines: [CGRect]? {
        guard hoveredSaved == nil, let h = highlight, !(drag != nil && dragBox),
              let raw = screenPicker.textRun?.lines, !raw.isEmpty,
              raw.reduce(CGRect.null, { $0.union($1) }).isSame(as: h) else { return nil }
        if let cached = textLayout, cached.raw == raw { return cached.laid }
        let laid = TextSelection.fragments(raw)
        textLayout = (raw, laid)
        return laid
    }
    @ObservationIgnored private var textLayout: (raw: [CGRect], laid: [CGRect])?

    /// The line boxes of a hovered or clicked unit that wraps (a link over two lines): each
    /// line is outlined. Nil for one box.
    var outlines: [CGRect]? {
        guard hoveredSaved == nil, drag == nil, textLines == nil, let h = highlight,
              let s = screenPicker.selection, s.isSame(as: h) else { return nil }
        return screenPicker.lines
    }

    /// The dragged words look selected: during the drag and after it.
    var textSelected: Bool { drag != nil || phase == .annotate }

    /// Whether the page behind the text highlight on `screen` is dark, from the frozen picture
    /// (the system appearance without one).
    func textOnDark(_ lines: [CGRect], screen: CGRect) -> Bool {
        if let cached = darkCache, cached.lines == lines, cached.screen == screen { return cached.dark }
        let dark = screenPicker.picture(for: screen).flatMap { TextSelection.isDark(lines, image: $0, screen: screen) }
            ?? (NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)
        darkCache = (lines, screen, dark)
        return dark
    }
    @ObservationIgnored private var darkCache: (lines: [CGRect], screen: CGRect, dark: Bool)?

    /// Select mode: what the comment is about. A drag in progress is not it yet, so the
    /// comment field stays where it is until the drag ends.
    var selection: CGRect? {
        if phase == .annotate && !collecting { return activePick?.frame ?? screenPicker.selection }
        return screenPicker.selection
    }

    /// While collecting, the saved pick whose frame matches the live hover target exactly
    /// (clicking removes that exact pick).
    var exactHoveredPickID: UUID? {
        guard phase != .clip, isCollecting, drag == nil, let h = highlight else { return nil }
        return picks.first { $0.frame.isSame(as: h) }?.id
    }

    /// The pick the card was placed beside, once a scroll changed the pick's level after the
    /// click: the card stays there, so the note does not move away while you type.
    var cardAnchor: CGRect?
    /// What the card is placed beside: the pick, or where it was before a scroll changed its level.
    var cardSubject: CGRect? { cardAnchor ?? selection }
    /// The card and its chat list, global, while the card shows: a scroll there is theirs.
    var cardArea: CGRect?

    /// The screen that shows the comment field: the one the selection is mostly on.
    var cardScreen: CGRect? {
        guard let s = cardSubject else { return nil }
        return screens.max(by: { area($0.intersection(s)) < area($1.intersection(s)) })
    }

    /// The frozen frame of one screen, once it is captured.
    func image(for screen: CGRect) -> CGImage? { screenPicker.image(for: screen) }

    /// A short "role · name" label for the highlighted element.
    var highlightLabel: String? {
        guard drag == nil, hoveredSaved == nil else { return nil }
        return screenPicker.label
    }

    private func area(_ r: CGRect) -> CGFloat { r.isNull ? 0 : r.width * r.height }
}

// MARK: - Haptics

/// Trackpad feedback: a light tap when select mode's pointer comes onto another element, a
/// light tap per level, and a fast burst of strong ones each time a step cannot go on: at
/// the top or bottom level, or at the last sibling. Each one is logged (category "haptics"), so `log stream` shows
/// them on a Mac with no trackpad.
@MainActor
final class ClipHaptics {
    enum Edge: String { case top, bottom, first, last }

    private let perform: (NSHapticFeedbackManager.FeedbackPattern) -> Void
    private let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "dev.t3notch.app", category: "haptics")

    init(perform: @escaping (NSHapticFeedbackManager.FeedbackPattern) -> Void = {
        NSHapticFeedbackManager.defaultPerformer.perform($0, performanceTime: .now)
    }) {
        self.perform = perform
    }

    func step(depth: Int) {
        perform(.alignment)
        log.notice("haptic step depth=\(depth, privacy: .public)")
    }

    /// The pointer came onto another element. A fast sweep over many gives a few taps, not a buzz.
    func hover() {
        let now = Date()
        guard now.timeIntervalSince(lastHover) > 0.07 else { return }
        lastHover = now
        perform(.alignment)
        log.notice("haptic hover")
    }
    private var lastHover = Date.distantPast

    /// A step that cannot go on: a fast burst of three strong taps, unlike the one light tap
    /// of a step. It comes again for each try, a scroll that goes on gives a few per second.
    func limit(_ edge: Edge) {
        let now = Date()
        guard now.timeIntervalSince(lastLimit) > 0.22 else { return }
        lastLimit = now
        for i in 0..<3 {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.045) { [perform] in perform(.levelChange) }
        }
        log.notice("haptic limit \(edge.rawValue, privacy: .public)")
    }
    private var lastLimit = Date.distantPast
}

// MARK: - Overlay

/// One screen's overlay. Clip mode: the frozen frame, dimmed everywhere except the highlight.
/// Select mode: only the highlight on the live screen while ⌃⌥ is held, then the frozen
/// frame, the dim and the comment field once you click.
private struct ClipOverlayView: View {
    let state: ClipState
    let screenRect: CGRect
    let onHover: (CGPoint) -> Void
    let onAdd: (CGRect) -> Void
    let onRemove: (Int) -> Void
    /// Select mode (`.annotate`): pointer press, drag and release outside the comment card.
    let onPressDown: (CGPoint) -> Void
    let onPressDrag: (CGPoint) -> Void
    let onPressUp: (CGPoint) -> Void
    /// Select mode: removes one saved pick by id.
    let onRemovePick: (UUID) -> Void
    /// Select mode: the comment field is on this screen now.
    let onCommentShown: () -> Void
    @State private var cardSize = CGSize(width: CommentCard.width, height: 64)
    /// A press that started on the comment card or a pick's remove badge is not a pick.
    @State private var pressOnCard: Bool?
    @State private var pressSent = false

    var body: some View {
        let highlight = state.highlight.map(local)
        let globalLines = state.textLines
        let textLines = globalLines?.map(local)
        let outlines = state.outlines?.map(local)
        let selecting = state.phase != .clip
        let showLiveHighlight = !selecting || state.isCollecting || state.drag != nil || state.picks.count <= 1
        let exactRemoveID = state.exactHoveredPickID
        let hoveredAnnotateID = hoveredPickInAnnotate
        ZStack(alignment: .topLeading) {
            // Select mode stays on the live screen: the frozen picture has no island in it, so
            // showing it made an open island vanish for a moment.
            if !selecting || state.freeze, let image = state.image(for: screenRect) {
                Image(decorative: image, scale: CGFloat(image.width) / screenRect.width)
                    .resizable()
                    .frame(width: screenRect.width, height: screenRect.height)
            }
            // Dim with holes where the selection(s) are. Not while ⌃⌥ is held on a live screen:
            // nothing but the outlines shows then. Latched hover, add-one and commenting dim.
            let quiet = (state.phase == .hover && !state.latched)
                || (state.phase == .annotate && state.collecting && !state.addOneMode)
            Rectangle().fill(.black.opacity(state.active && !quiet ? 0.38 : 0))
                .overlay(alignment: .topLeading) {
                    if selecting, !state.picks.isEmpty {
                        ForEach(state.picks) { pick in
                            pickHole(pick)
                        }
                    }
                    if showLiveHighlight {
                        if let lines = textLines {
                            TextFragmentsShape(rects: lines)
                                .blendMode(.destinationOut)
                                .transaction { $0.animation = nil }
                        } else if let lines = outlines {
                            ForEach(Array(lines.enumerated()), id: \.offset) { _, l in
                                RoundedRectangle(cornerRadius: 3, style: .continuous)
                                    .frame(width: l.width, height: l.height)
                                    .offset(x: l.minX, y: l.minY)
                                    .blendMode(.destinationOut)
                            }
                        } else if let h = highlight {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .frame(width: h.width, height: h.height)
                                .offset(x: h.minX, y: h.minY)
                                .blendMode(.destinationOut)
                        }
                    }
                }
                .compositingGroup()
            ForEach(Array(state.added.enumerated()), id: \.offset) { _, r in
                let l = local(r)
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color(white: 0.55), lineWidth: 2) // darker than the live selection
                    .frame(width: l.width, height: l.height)
                    .offset(x: l.minX, y: l.minY)
                    .transition(.opacity.combined(with: .scale(1.04)))
            }
            // Saved selections in select mode: drawn during collecting (1+) and multi-item
            // commenting (2+). Single-item commenting uses the standard single-selection view
            // below so its look is unchanged.
            if state.active, selecting, !state.picks.isEmpty,
               (state.isCollecting || state.picks.count >= 2 || state.drag != nil) {
                ForEach(Array(state.picks.enumerated()), id: \.element.id) { index, pick in
                    let isActive = pick.id == state.activePick?.id
                    let isExactRemove = pick.id == exactRemoveID
                    savedPickOutline(pick, isActive: isActive, removing: isExactRemove, quiet: quiet)
                    if state.picks.count >= 2 || isExactRemove {
                        pickBadge(index: index, pick: pick, isActive: isActive,
                                  removing: isExactRemove,
                                  showClose: state.phase == .annotate && !state.collecting && state.picks.count >= 2 && hoveredAnnotateID == pick.id)
                    }
                }
            }
            // Clip mode's pointer, live hover / drag highlight, or single-item select outline.
            if state.active, showLiveHighlight, exactRemoveID == nil {
                if let lines = textLines, let global = globalLines {
                    TextSelectionView(fragments: lines, image: state.screenPicker.picture(for: screenRect), screenSize: screenRect.size,
                                      selected: state.textSelected, dark: state.textOnDark(global, screen: screenRect))
                        .transition(.identity)
                } else if let lines = outlines {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, l in
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(Color.accentColor.opacity(0.28))
                            .overlay(RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .strokeBorder(Color.accentColor, lineWidth: 1.5))
                            .frame(width: l.width, height: l.height)
                            .offset(x: l.minX, y: l.minY)
                            .allowsHitTesting(false)
                    }
                } else if let shape = highlight ?? (selecting ? nil : state.pointer.map({ p in
                    let l = local(CGRect(origin: p, size: .zero))
                    return CGRect(x: l.minX - 6, y: l.minY - 6, width: 12, height: 12)
                })) {
                    let isDot = highlight == nil
                    // The mode that stays on outlines in white, as clip mode does.
                    let accent = selecting && !(state.latched && state.phase == .hover)
                    let fill = selecting ? Color.accentColor.opacity(quiet ? 0.08 : 0) : .white.opacity(isDot ? 0.95 : 0)
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(fill)
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(accent ? Color.accentColor : .white.opacity(0.9), lineWidth: accent ? 2 : 1.5))
                        .shadow(color: .black.opacity(isDot || accent ? 0.35 : 0), radius: 2)
                        .frame(width: shape.width, height: shape.height)
                        .offset(x: shape.minX, y: shape.minY)
                        .allowsHitTesting(false)
                        // A drag that leaves the text becomes a box in one fast step (`DragSwitch`);
                        // hover keeps the outline's own animation.
                        .transition(state.drag != nil ? .opacity.animation(.easeOut(duration: DragSwitch.boxFade)) : .opacity)
                }
            }
            // What the highlight is, just above it (or inside, at the top of the screen).
            if state.active, showLiveHighlight, exactRemoveID == nil, let h = highlight, let label = state.highlightLabel {
                Text(label)
                    .font(.system(size: 11, weight: .medium)).lineLimit(1)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(.black.opacity(0.72), in: .capsule)
                    .foregroundStyle(.white)
                    .fixedSize()
                    .offset(x: max(h.minX, 4), y: Self.labelIsAbove(h) ? h.minY - 22 : h.minY + 4)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
            if state.active, let i = state.hoveredSaved {
                let l = local(state.added[i])
                Image(systemName: "xmark").font(.system(size: 12, weight: .bold))
                    .frame(width: 28, height: 28)
                    .glassEffect(.regular, in: .circle)
                    .position(x: l.midX, y: l.midY)
                    .allowsHitTesting(false)
                    .transition(.blurReplace.combined(with: .scale(0.6)))
            }
            // Select mode's comment field, beside the selection, on the screen it is mostly on.
            if state.active, state.asksComment, state.phase == .annotate, !state.collecting,
               state.cardScreen == screenRect, let card = cardFrame {
                CommentCard(state: state)
                    .onGeometryChange(for: CGSize.self, of: { $0.size }) { cardSize = $0 }
                    .offset(x: card.minX, y: card.minY)
                    .onAppear(perform: onCommentShown)
                    .transition(.opacity.combined(with: .scale(0.96)))
                // The chat list hangs under the card, or over it with no room below. The card
                // itself does not move.
                if state.chatsOpen, let store = state.store, let list = chatsFrame(card: card) {
                    CardChats(store: store, state: state)
                        .offset(x: list.minX, y: list.minY)
                        .transition(.opacity.combined(with: .scale(0.97, anchor: list.minY < card.minY ? .bottom : .top)))
                }
            }
        }
        .frame(width: screenRect.width, height: screenRect.height, alignment: .topLeading)
        // A drag follows the pointer with no lag; the pick after it moves as before.
        .animation(state.drag == nil ? Motion.select : nil, value: state.highlight)
        .animation(Motion.select, value: state.selection) // the comment field moves with it
        .animation(Motion.content, value: state.chatsOpen)
        .animation(Motion.snappy, value: state.hoveredSaved)
        .animation(Motion.snappy, value: state.picks)
        .animation(Motion.hold, value: state.collecting)
        .animation(selecting ? Motion.hold : Motion.content, value: state.active)
        .animation(Motion.hold, value: state.latched)
        .onChange(of: cardArea, initial: true) { _, area in
            // The screen that shows the card says where it is; the others say nothing.
            if let area { state.cardArea = area } else if state.cardScreen == screenRect || state.phase != .annotate || state.collecting { state.cardArea = nil }
        }
        .contentShape(Rectangle())
        .onContinuousHover(coordinateSpace: .local) { phase in
            if case .active(let p) = phase, state.drag == nil { onHover(global(p)) }
        }
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .local)
                .onChanged { v in
                    if pressOnCard == nil {
                        let list = state.chatsOpen ? cardFrame.flatMap(chatsFrame) : nil
                        let onCard = !state.collecting && [cardFrame, list].contains { $0?.insetBy(dx: -4, dy: -4).contains(v.startLocation) == true }
                        let onBadge = !state.collecting && state.picks.count >= 2 && badgeHitPick(at: v.startLocation) != nil
                        pressOnCard = onCard || onBadge
                    }
                    guard pressOnCard == false else { return }
                    let start = global(v.startLocation), now = global(v.location)
                    if state.phase == .annotate {
                        if !pressSent {
                            pressSent = true
                            onPressDown(start)
                        }
                        onPressDrag(now)
                        return
                    }
                    state.pointer = now
                    if hypot(now.x - start.x, now.y - start.y) > 4 {
                        state.drag = CGRect(x: min(start.x, now.x), y: min(start.y, now.y),
                                            width: abs(now.x - start.x), height: abs(now.y - start.y))
                    }
                }
                .onEnded { v in
                    let wasOnCard = pressOnCard
                    let hadSent = pressSent
                    pressOnCard = nil
                    pressSent = false
                    guard wasOnCard == false else { return }
                    if state.phase == .annotate {
                        if !hadSent { onPressDown(global(v.startLocation)) }
                        onPressUp(global(v.location))
                        return
                    }
                    if let d = state.drag {
                        state.drag = nil
                        onAdd(d)
                    } else if let i = state.hoveredSaved {
                        onRemove(i) // a click on a saved clip removes it
                    } else if let h = state.highlight {
                        onAdd(h) // a click adds the highlighted element
                    }
                    onHover(global(v.location))
                }
        )
        .ignoresSafeArea()
    }

    @ViewBuilder
    private func pickHole(_ pick: ClipController.SelectPick) -> some View {
        if let lines = pick.textLines?.map(local) {
            TextFragmentsShape(rects: lines)
                .blendMode(.destinationOut)
                .transaction { $0.animation = nil }
        } else if let lines = pick.outlines?.map(local) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, l in
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .frame(width: l.width, height: l.height)
                    .offset(x: l.minX, y: l.minY)
                    .blendMode(.destinationOut)
            }
        } else {
            let l = local(pick.frame)
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .frame(width: l.width, height: l.height)
                .offset(x: l.minX, y: l.minY)
                .blendMode(.destinationOut)
        }
    }

    @ViewBuilder
    private func savedPickOutline(_ pick: ClipController.SelectPick, isActive: Bool, removing: Bool, quiet: Bool) -> some View {
        let strokeColor: Color = removing ? .red : (isActive ? Color.accentColor : Color.accentColor.opacity(0.75))
        let lineWidth: CGFloat = removing ? 2 : (isActive ? 2.5 : 1.5)
        if let raw = pick.textLines, !raw.isEmpty {
            TextSelectionView(fragments: raw.map(local), image: state.screenPicker.picture(for: screenRect),
                              screenSize: screenRect.size, selected: true, dark: state.textOnDark(raw, screen: screenRect))
                .allowsHitTesting(false)
        } else if let raw = pick.outlines, !raw.isEmpty {
            ForEach(Array(raw.map(local).enumerated()), id: \.offset) { _, l in
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(strokeColor.opacity(removing ? 0.22 : 0.2))
                    .overlay(RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .strokeBorder(strokeColor, lineWidth: lineWidth))
                    .frame(width: l.width, height: l.height)
                    .offset(x: l.minX, y: l.minY)
                    .allowsHitTesting(false)
            }
        } else {
            let l = local(pick.frame)
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(removing ? Color.red.opacity(0.12) : (quiet ? Color.accentColor.opacity(0.08) : .clear))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(strokeColor, lineWidth: lineWidth))
                .shadow(color: .black.opacity(0.3), radius: 2)
                .frame(width: l.width, height: l.height)
                .offset(x: l.minX, y: l.minY)
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private func pickBadge(index: Int, pick: ClipController.SelectPick, isActive: Bool, removing: Bool, showClose: Bool) -> some View {
        let origin = badgeOrigin(for: pick)
        HStack(spacing: 4) {
            if removing {
                Image(systemName: "minus")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 18, height: 18)
            } else {
                Text("\(index + 1)")
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .frame(minWidth: 18, minHeight: 18)
            }
            if showClose {
                Button { onRemovePick(pick.id) } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, showClose ? 4 : 0)
        .background(removing ? Color.red.opacity(0.9) : Color.black.opacity(0.82), in: .capsule)
        .overlay(Capsule().strokeBorder(removing ? Color.white.opacity(0.35) : (isActive ? Color.accentColor : Color.white.opacity(0.25)), lineWidth: isActive ? 1.5 : 1))
        .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
        .offset(x: origin.x, y: origin.y)
        .allowsHitTesting(showClose)
        .transition(.opacity.combined(with: .scale(0.85)))
    }

    private func badgeOrigin(for pick: ClipController.SelectPick) -> CGPoint {
        let l = local(pick.frame)
        let x = min(max(l.minX, 4), max(4, screenRect.width - 48))
        let y = l.minY >= 24 ? l.minY - 22 : l.minY + 4
        return CGPoint(x: x, y: y)
    }

    private func badgeRect(for pick: ClipController.SelectPick) -> CGRect {
        let o = badgeOrigin(for: pick)
        return CGRect(x: o.x - 4, y: o.y - 4, width: 52, height: 26)
    }

    private func badgeHitPick(at localPoint: CGPoint) -> UUID? {
        for pick in state.picks.reversed() {
            if badgeRect(for: pick).contains(localPoint) { return pick.id }
        }
        return nil
    }

    private var hoveredPickInAnnotate: UUID? {
        guard state.phase == .annotate, !state.collecting, state.drag == nil,
              state.picks.count >= 2, let p = state.pointer else { return nil }
        if state.cardArea?.insetBy(dx: -4, dy: -4).contains(p) == true { return nil }
        let lp = CGPoint(x: p.x - screenRect.minX, y: p.y - screenRect.minY)
        if let badge = badgeHitPick(at: lp) { return badge }
        return state.picks
            .filter { $0.frame.insetBy(dx: -4, dy: -4).contains(p) }
            .min { ($0.frame.width * $0.frame.height) < ($1.frame.width * $1.frame.height) }?.id
    }

    /// The label sits above the highlight when there is room, else inside its top edge.
    private static func labelIsAbove(_ highlight: CGRect) -> Bool { highlight.minY >= 24 }

    /// Where the comment card is on this screen, while it shows here.
    private var cardFrame: CGRect? {
        guard state.phase == .annotate, !state.collecting, state.cardScreen == screenRect, let h = state.cardSubject.map(local) else { return nil }
        // Room for the label above an element, whether or not it shows during a drag.
        let clear: CGFloat = state.region == nil && Self.labelIsAbove(h) ? 24 : 0
        let others = state.picks.compactMap { pick -> CGRect? in
            let l = local(pick.frame)
            guard !l.isSame(as: h), l.intersects(CGRect(origin: .zero, size: screenRect.size)) else { return nil }
            return l
        }
        return CGRect(origin: CommentPlacement.origin(card: cardSize, beside: h, in: screenRect.size, clearAbove: clear, avoiding: others),
                      size: cardSize)
    }

    /// The card and its chat list, global, while the card shows on this screen.
    private var cardArea: CGRect? {
        guard state.asksComment, !state.collecting, let card = cardFrame else { return nil }
        let list = state.chatsOpen ? chatsFrame(card: card) : nil
        return (list.map { card.union($0) } ?? card).offsetBy(dx: screenRect.minX, dy: screenRect.minY)
    }

    /// Where the chat list goes beside the card: under it when there is room, else over it.
    private func chatsFrame(card: CGRect) -> CGRect? {
        let h = CardChats.height(state.picker), gap: CGFloat = 6
        // Room for the tallest list decides the side, so filtering never moves it.
        let below = card.maxY + gap + CardChats.maxHeight <= screenRect.height - CommentPlacement.margin
        state.chatsAbove = !below
        let y = below ? card.maxY + gap : max(card.minY - gap - h, CommentPlacement.margin)
        return CGRect(x: card.minX, y: y, width: card.width, height: h)
    }

    private func local(_ r: CGRect) -> CGRect {
        r.offsetBy(dx: -screenRect.minX, dy: -screenRect.minY)
    }

    private func global(_ p: CGPoint) -> CGPoint {
        CGPoint(x: p.x + screenRect.minX, y: p.y + screenRect.minY)
    }
}
