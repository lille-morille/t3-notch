import AppKit
import ApplicationServices
import SwiftUI
import os

/// Borderless, non-activating panel over the notch. It is a fixed transparent canvas: the
/// island inside is drawn and animated by SwiftUI, so it can grow out of the notch.
final class NotchPanel: NSPanel {
    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 200, height: 40),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .statusBar + 1 // above the menu bar so it can cover the notch
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        hidesOnDeactivate = false
        isMovable = false
        acceptsMouseMovedEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        animationBehavior = .none
    }

    /// The status dot sets this false so clicking it never takes keyboard focus.
    var allowsKey = true
    override var canBecomeKey: Bool { allowsKey }
    override var canBecomeMain: Bool { false }

    /// Told when the panel comes on screen or leaves it.
    var onScreenChange: ((Bool) -> Void)?

    override func orderFrontRegardless() {
        super.orderFrontRegardless()
        onScreenChange?(true)
    }

    override func orderOut(_ sender: Any?) {
        super.orderOut(sender)
        onScreenChange?(false)
    }
}

/// Geometry of the notch on one screen.
struct NotchGeometry: Equatable {
    let screenFrame: NSRect
    let notchSize: CGSize
    let hasRealNotch: Bool

    static func forScreen(_ screen: NSScreen) -> NotchGeometry {
        let top = screen.safeAreaInsets.top
        if top > 0, let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
            let width = screen.frame.width - left.width - right.width
            return NotchGeometry(screenFrame: screen.frame, notchSize: CGSize(width: width, height: top), hasRealNotch: true)
        }
        let menuBar = max(24, screen.frame.maxY - screen.visibleFrame.maxY)
        return NotchGeometry(screenFrame: screen.frame, notchSize: CGSize(width: 190, height: menuBar), hasRealNotch: false)
    }

    /// The notch rectangle in screen coordinates.
    var notchRect: NSRect {
        NSRect(x: screenFrame.midX - notchSize.width / 2, y: screenFrame.maxY - notchSize.height,
               width: notchSize.width, height: notchSize.height)
    }

    static func screenUnderMouse() -> NSScreen {
        let p = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(p, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens[0]
    }
}

/// The springs every transition uses, so the island moves as one system.
enum Motion {
    /// 1 in the app. `--ear-check` raises it to draw the open and the close slowed down: every
    /// time in them scales by it, so each frame is a frame of the real motion.
    nonisolated(unsafe) static var pace: Double = 1
    /// Growing out of the notch, as the Dynamic Island does: a quick spring with one small
    /// overshoot (about 1 %, a few points at the island's size) and no wobble.
    static var open: Animation { .spring(response: 0.4 * pace, dampingFraction: 0.82) }
    /// The small peek under the pointer: no overshoot, so the row does not move after it lands.
    static var hover: Animation { .smooth(duration: 0.26 * pace) }
    /// Shrinking back into the notch: a little faster than the open, and no overshoot, so the
    /// island never goes smaller than the ear it closes into.
    static var close: Animation { .spring(response: 0.3 * pace, dampingFraction: 1) }
    /// The open island's content: in over the last part of the open (the shape is near its size
    /// when it starts and there when it ends), out at once on the close.
    static var contentIn: Animation { .easeOut(duration: 0.22 * pace).delay(0.08 * pace) }
    static var contentOut: Animation { .easeIn(duration: 0.12 * pace) }
    /// The small peek's content: in over the last part of its growth, so no text shows at the
    /// edge of a body that is still about the bar's size.
    static var hoverContentIn: Animation { .easeOut(duration: 0.14 * pace).delay(0.12 * pace) }
    /// The ear's content on the island: out as the island opens, back as it closes into the ear.
    static var faceOut: Animation { .easeOut(duration: 0.1 * pace) }
    static var faceIn: Animation { .easeOut(duration: 0.16 * pace).delay(0.12 * pace) }
    /// Content changes inside the open island.
    static let content = Animation.smooth(duration: 0.32)
    /// Small elements: dot, selection, buttons.
    static let snappy = Animation.snappy(duration: 0.28)
    /// The closed notch's ear: its black and its content, in and out with the same spring.
    static let ear = Animation.smooth(duration: 0.3)
    /// One reply replacing another.
    static let message = Animation.smooth(duration: 0.45)
    /// List selection: fast and nearly critically damped, so it feels instant.
    static let select = Animation.spring(response: 0.16, dampingFraction: 0.9)
    /// Select mode's highlight, in when ⌃⌥ goes down and out when it goes up.
    static let hold = Animation.smooth(duration: 0.16)
}

/// The app answers an accessibility hit test with its top window. In select mode that is the
/// overlay over the screen, so a pick on the island found nothing inside it. A point on the
/// open island goes to the island's own window: its text, its buttons, and the elements of a
/// page in it.
///
/// An Accessibility call from inside the app runs on the thread that makes it, so this may run
/// off the main thread: it answers on the main thread (`OwnAccessibility`).
final class NotchApplication: NSApplication {
    weak var island: NSWindow?

    nonisolated override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        nonisolated(unsafe) var hit: Any?
        OwnAccessibility.run(true) {
            MainActor.assumeIsolated { hit = self.hitOnMain(point) }
        }
        return hit
    }

    private func hitOnMain(_ point: NSPoint) -> Any? {
        if let island, let primary = NSScreen.screens.first, let open = IslandWindow.current,
           open.rect.contains(CGPoint(x: point.x, y: primary.frame.maxY - point.y)),
           let hit = island.accessibilityHitTest(point) {
            return hit
        }
        return super.accessibilityHitTest(point)
    }
}

/// Shows, hides and animates the island. The panel is a fixed canvas top-centred on the
/// chosen screen; clicks pass through everywhere except the island itself.
@MainActor
final class PanelController {
    enum Mode: Equatable { case hidden, expanded, peek }

    let panel = NotchPanel()
    let ui: OverlayUIState
    let store: Store
    private var geometry: NotchGeometry
    private var globalMouseMonitor: Any?
    /// Hears the pointer on a notch while the island is closed, in place of a global monitor.
    let hoverSensor = NotchHoverSensor()
    private var localMouseMonitor: Any?
    private var localKeyMonitor: Any?
    private var scrollMonitor: Any?
    private var heldKeyMonitor: Any?
    private var peekHideTask: Task<Void, Never>?
    private var orderOutTask: Task<Void, Never>?
    /// Reads the pointer while the island is open. Mouse-moved events are not enough: AppKit
    /// does not send them to a panel that is not key in an app that is not active, so a
    /// pointer that leaves the island over the panel's transparent canvas can go unseen.
    private var mouseTimer: Timer?
    /// What the current tour step waits for (see Onboarding.swift).
    var onboardingTask: Task<Void, Never>?
    /// The Hotkey step: the shortcut has folded the island once.
    var onboardingHidOnce = false
    /// How many successes the tour has had; each plays the next note up.
    var onboardingNote = 0
    /// The rows of the composer's list, for the chat the message goes to.
    let composerCandidates: ComposerCandidates

    init(store: Store) {
        self.store = store
        self.geometry = NotchGeometry.forScreen(NotchGeometry.screenUnderMouse())
        self.ui = OverlayUIState()
        self.composerCandidates = ComposerCandidates(store: store)
        ui.composer.onQuery = { [weak self] word in
            guard let self else { return }
            self.composerCandidates.search(word, menu: self.ui.composer, key: self.store.destination)
        }
        composerCandidates.onVocabulary = { [weak self] in self?.refreshComposerVocabulary() }
        composerCandidates.clipCount = { [weak self] in self?.ui.clips.count ?? 0 }
        ui.composer.onAction = { [weak self] item, _ in self?.composerAction(item) ?? false }
        ui.onClose = { [weak self] in self?.hide(cause: "close button") }
        ui.onOpenInT3 = { [weak self] in self?.openInT3() }
        ui.onOpenSettings = { [weak self] in self?.onOpenSettings?() }
        ui.onTitleTap = { [weak self] in
            guard let self, self.ui.onboarding == nil else { return }
            if self.ui.mode != .expanded {
                self.expand()
                if !self.ui.pickerOpen { self.setPicker(true) }
            } else {
                self.setPicker(!self.ui.pickerOpen)
            }
        }
        ui.onOpenPermission = { [weak self] permission in self?.grantPermissions(startingWith: permission) }
        ui.onRequestFocus = { [weak self] in self?.focusTextField() }
        ui.onSend = { [weak self] in self?.sendDraft(steer: Settings.enterSteers) }
        ui.onRetrySend = { [weak self] in self?.retrySend() }
        ui.onTypingChange = { [weak self] _ in self?.updateCursor() }
        ui.onIslandFrameChange = { [weak self] in self?.updateMouse() }
        ui.onOnboardingStep = { [weak self] step in self?.go(to: step) }
        ui.onOnboardingPickerClosed = { [weak self] in self?.onboardingPickerClosed() }
        panel.onScreenChange = { [weak self] on in
            guard let self, self.ui.canvasOnScreen != on else { return }
            // No animation: the island takes its closed shape (with the ear it grows out of)
            // and its content at once, unseen, so the open starts from them.
            var quiet = Transaction()
            quiet.disablesAnimations = true
            withTransaction(quiet) { self.ui.canvasOnScreen = on }
        }
        let host = FirstClickHostingView(rootView: OverlayView(store: store, ui: ui))
        host.sizingOptions = []
        panel.contentView = host
        panel.ignoresMouseEvents = true
        watchMouseMonitors()
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .mouseExited]) { [weak self] event in
            MainActor.assumeIsolated { self?.updateMouse() }
            return event
        }
        // Whenever the island takes keyboard focus (hotkey, or a click on it), remember the
        // app that had it, so hiding the island can hand focus straight back.
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: panel,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.rememberFrontApp()
                // Clicking a popped-up (peek) island opens it fully, ready to type and clip.
                // Not a click on its close button: that folds it away.
                if self.ui.mode == .peek, !self.ui.overHeaderButton { self.expand(cause: "click on peek") }
            }
        }
        // The tour's keycaps go down while you hold their keys.
        heldKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyUp]) { [weak self] event in
            MainActor.assumeIsolated { self?.trackHeldKeys(event) }
            return event
        }
        // A draft, selections, a running select mode and a message on its way belong to the
        // focused chat.
        store.holdsTarget = { [weak self] in
            guard let self else { return false }
            return !self.ui.draft.isEmpty || !self.ui.clips.isEmpty || self.clipper != nil || self.ui.sending > 0
                || self.landingRoute != nil
        }
        // A scroll on a peek asks for more than it shows. The small peek is one chat's row, so
        // it opens the list of chats around that row. The full peek opens with the history.
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, self.ui.mode == .peek, event.window === self.panel else { return }
                if self.ui.peekCompact, self.store.pendingRequest == nil {
                    guard abs(event.scrollingDeltaY) > 3, self.store.connection == .connected,
                          self.ui.onboarding == nil else { return }
                    self.expand()
                    if !self.ui.pickerOpen { self.setPicker(true) }
                } else if event.scrollingDeltaY > 3, self.ui.replyOffset <= 0 {
                    self.expand()
                }
            }
            return event
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return MainActor.assumeIsolated {
                guard self.panel.isKeyWindow else {
                    // Another window of the app has the keyboard while the island shows.
                    if self.ui.mode != .hidden, let name = KeyLog.shortcut(event) {
                        KeyLog.note(name, "refused: the island window is not key")
                    }
                    return false
                }
                // The tap has handed this shortcut to the island already, and let it through
                // because the island does not use it.
                if self.keyTap.isRunning, KeyLog.islandOwns(event) { return false }
                return self.loggedKey(event)
            } ? nil : event
        }
        keyTap.onShortcut = { [weak self] event, name in self?.tapKey(event, name) ?? false }
        // When the island's panel gets or loses the keyboard, in the `island` log.
        for (name, what) in [(NSWindow.didBecomeKeyNotification, "got"), (NSWindow.didResignKeyNotification, "lost")] {
            NotificationCenter.default.addObserver(forName: name, object: panel, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.ui.mode != .hidden else { return }
                    if what == "got" { self.keysElsewhere = false } // a click in the island
                    self.logKeyFocus("\(what) key")
                }
            }
        }
        ui.onAdvanceQuestion = { [weak self] in self?.advanceQuestion() }
        ui.onPreviousQuestion = { [weak self] in self?.previousQuestion() }
        ui.onPickOption = { [weak self] i in self?.pickOption(i) }
        ui.onMoveBack = { [weak self] in self?.moveBack() }
        ui.onMoveDraft = { [weak self] i in self?.moveDraft(toRow: i) }
        startDrafts()
        startAnswers()
        watchRequest()
        watchLeaving()
    }

    // MARK: - A draft for each chat

    private let shelf = DraftShelf()
    /// The chat the island's message and selections are for.
    private var draftOwner: String?

    /// T3's own attachments are not kept: they are T3's, and the next read brings them back.
    private var liveDraft: ChatDraft { ChatDraft(text: ui.draft, clips: ui.clips.filter { $0.t3 == nil }) }

    private func startDrafts() {
        draftOwner = store.focusedThreadId
        if let owner = draftOwner, let draft = shelf.take(owner) { show(draft) }
        ui.draftChats = shelf.chats
        store.onFocusChange = { [weak self] key in self?.targetChanged(to: key) }
        watchDraft()
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.shelf.saveNow(live: self.liveDraft, owner: self.draftOwner ?? self.store.focusedThreadId)
            }
        }
    }

    private func show(_ draft: ChatDraft) {
        ui.editingClip = nil
        ui.hoveredClip = nil
        ui.draft = draft.text
        ui.clips = draft.clips
    }

    /// Another chat is the focused one. What you wrote stays with the chat you wrote it for,
    /// and the island shows what waits for the new chat.
    private func targetChanged(to key: String?) {
        composerTargetChanged()
        guard let key, key != draftOwner else { return }
        var next = shelf.take(key) ?? ChatDraft()
        if let old = draftOwner {
            shelf.put(liveDraft, for: old)
        } else {
            next = liveDraft.after(next) // written with no chat: it is for the first one you pick
        }
        draftOwner = key
        syncedDraft = nil
        t3Held = []
        ui.clipDepth = 0
        ui.anchorReply() // a new chat starts at the top of its reply
        show(next)
        ui.draftChats = shelf.chats
        checkMove()
    }

    // MARK: - Moving a draft to another chat

    /// The last move of work from one chat to another: a whole draft (⌘⏎ in the chat list) or a
    /// selection that routing sent away from the last opened chat. ⌘Z, or the mark beside the
    /// chat's name, takes it back while the draft is as the move left it.
    private struct DraftMove {
        let origin: String
        let dest: String
        /// What went over.
        let moved: ChatDraft
        /// What the destination held before.
        let destBefore: ChatDraft
        /// What the destination held after, to see that nothing changed since.
        let afterText: String
        let afterClips: [UUID]
    }
    private var lastMove: DraftMove?

    private func noteMove(origin: String, dest: String, moved: ChatDraft, destBefore: ChatDraft) {
        let now = liveDraft
        lastMove = DraftMove(origin: origin, dest: dest, moved: moved, destBefore: destBefore,
                             afterText: now.text, afterClips: now.clips.map(\.id))
        withAnimation(Motion.snappy) { ui.moveBack = origin }
    }

    /// The move can still be taken back: the island shows its destination as the move left it.
    private var moveFits: Bool {
        guard let m = lastMove, draftOwner == m.dest else { return false }
        let now = liveDraft
        return now.text == m.afterText && now.clips.map(\.id) == m.afterClips
    }

    /// Forgets the move once the draft changed, was sent, or the island went to another chat.
    private func checkMove() {
        guard lastMove != nil, !moveFits else { return }
        lastMove = nil
        withAnimation(Motion.snappy) { ui.moveBack = nil }
    }

    /// ⌘⏎ in the chat list, or its row's button: the whole draft (text and every selection)
    /// goes to that chat, after what waits there. The island goes with it.
    func moveDraft(toRow index: Int) {
        let rows = store.pickerRows(ui.picker)
        guard rows.indices.contains(index), let dest = rows[index]["key"].string else { return }
        moveDraft(to: dest)
    }

    private func moveDraft(to dest: String) {
        let moving = liveDraft
        guard let origin = draftOwner, dest != origin, !moving.isEmpty, store.isDestination(dest),
              // An attachment in T3's own field has no picture here: it cannot go to another chat.
              !moving.clips.contains(where: { $0.t3 != nil }) else { NSSound.beep(); return }
        show(ChatDraft()) // the origin keeps nothing
        withAnimation(Motion.content) {
            store.focusedThreadId = dest
            ui.pickerOpen = false
            ui.picker.query = ""
        }
        let before = liveDraft
        show(moving.after(before))
        noteMove(origin: origin, dest: dest, moved: moving, destBefore: before)
        focusTextField()
    }

    /// Takes the last move back: what went over returns to the chat it came from, after
    /// anything that came there since, and the island goes back to that chat.
    func moveBack() {
        guard moveFits, let m = lastMove else { return }
        lastMove = nil
        withAnimation(Motion.snappy) { ui.moveBack = nil }
        show(m.destBefore)
        withAnimation(Motion.content) { store.focusedThreadId = m.origin }
        guard draftOwner == m.origin else { return }
        show(m.moved.after(liveDraft))
        focusTextField()
    }

    /// Saves the drafts when the island's own changes.
    private func watchDraft() {
        withObservationTracking { _ = (ui.draft, ui.clips.map { [$0.comment, "\($0.offset ?? -1)"] }) } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.shelf.save(live: self.liveDraft, owner: self.draftOwner ?? self.store.focusedThreadId)
                self.checkMove()
                self.watchDraft()
            }
        }
    }

    /// Work that left the island and did not arrive comes back to its chat: into the island
    /// when it shows that chat, or when the island holds nothing else.
    private func bringBack(_ draft: ChatDraft, to key: String) {
        if draftOwner == key || draftOwner == nil {
            draftOwner = key
            show(liveDraft.after(draft))
        } else {
            shelf.put(draft, for: key)
            if liveDraft.isEmpty { store.focusedThreadId = key }
        }
        ui.draftChats = shelf.chats
    }

    // MARK: - Leaving

    private var outsideClickMonitor: Any?

    /// The open island is a temporary thing: a click in another app, another app in front,
    /// another Space, sleep or the lock screen close it. The draft and the selections stay.
    private func watchLeaving() {
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil,
                              queue: .main) { [weak self] note in
            let activated = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let pid = activated?.processIdentifier
            let app = activated?.bundleIdentifier ?? "-"
            MainActor.assumeIsolated {
                guard let self, pid != ProcessInfo.processInfo.processIdentifier,
                      Date() > self.store.showingInT3Until else { return }
                self.keysElsewhere = true
                self.leave(cause: "other app: \(app)")
            }
        }
        workspace.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil,
                              queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.leave(cause: "space change") }
        }
        // Nothing of a chat shows on the lock screen or after a wake, pinned or not.
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                     NSWorkspace.sessionDidResignActiveNotification] {
            workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.leave(always: true, cause: "sleep") }
            }
        }
        // A display went away or changed: the open island goes to a display that is there.
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.ui.mode != .hidden else { return }
                let centre = NSPoint(x: self.panel.frame.midX, y: self.panel.frame.maxY - 1)
                self.place(on: NSScreen.screens.first { NSMouseInRect(centre, $0.frame, false) }
                           ?? NotchGeometry.screenUnderMouse())
            }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.leave(always: true, cause: "screen locked") }
        }
    }

    private func clickedOutside() {
        // A click in the menu bar is not a move to another place: the input menu and the
        // status items sit beside the island.
        let p = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(p, $0.frame, false) }),
           p.y >= screen.frame.maxY - NotchGeometry.forScreen(screen).notchSize.height { return }
        keysElsewhere = true
        // A click this monitor hears went to another app. On the island's own place it means
        // the island let the click through.
        let onIsland = NSScreen.screens.first.flatMap { primary in
            IslandWindow.current.map { $0.rect.contains(CGPoint(x: p.x, y: primary.frame.maxY - p.y)) }
        } ?? false
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "-"
        leave(cause: onIsland ? "click on the island went to \(front)" : "click outside, in \(front)")
    }

    /// Closes the island without taking focus back from where you went. `always`: also a
    /// pinned island and a peek.
    private func leave(always: Bool = false, cause: String) {
        if always {
            guard ui.mode != .hidden, clipper == nil else { return }
        } else {
            guard ui.mode == .expanded, !ui.pinned, ui.onboarding == nil, clipper == nil, !ui.landing,
                  !Store.demo else { return }
        }
        hide(returnFocus: false, cause: cause)
    }

    // MARK: - Requests

    /// The request the island shows, and when it came.
    private var requestSeen: (id: String, at: Date)?
    /// The shown request's item (its questions) had come at the last look. T3 sends the item on
    /// the chat's own stream, so it can come after the request.
    private var requestItemSeen = false
    /// Answers that T3 took, for the request still in view: the card waits for T3 to let it go.
    private var answersTaken: String?

    private func watchRequest() {
        withObservationTracking { _ = (store.pendingRequest?.id, store.pendingRequest?.item != nil) } onChange: { [weak self] in
            Task { @MainActor in
                self?.requestChanged()
                self?.watchRequest()
            }
        }
    }

    private func requestChanged() {
        let id = store.pendingRequest?.id
        let hasItem = store.pendingRequest?.item != nil
        if let id, id == requestSeen?.id {
            // The questions came after the request: the card comes into view now, takes the
            // keys as it would have, and its keys wait a moment from here.
            if hasItem, !requestItemSeen {
                requestSeen = (id, Date())
                if ui.mode == .expanded, panel.isKeyWindow, card != nil, cardMayTakeKeys, ui.cardFocus == .none { enterCard() }
            }
            requestItemSeen = hasItem
            return
        }
        guard id != requestSeen?.id else { return }
        requestSeen = id.map { ($0, Date()) }
        requestItemSeen = hasItem
        if answersTaken != nil {
            // T3 let the answered request go: its answers go with it.
            if let taken = answersTaken { dropAnswers(taken) }
            answersTaken = nil
            ui.answersSending = false
        }
        ui.answersFailed = false
        ui.cardFocus = .none
        autoAdvance?.cancel()
        if let id, let thread = store.targetThreadId { answerThreads[id] = thread }
        // A question takes the keys when its card comes, and the message field takes them when it
        // goes. Not while you write a message: your text keeps the keys.
        if ui.mode == .expanded, panel.isKeyWindow, ui.draft.isEmpty, ui.clips.isEmpty, !ui.pickerOpen {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self, self.store.pendingRequest?.id == id, self.ui.draft.isEmpty, !self.ui.pickerOpen else { return }
                if self.card != nil { self.enterCard() } else { self.focusTextFieldNow() }
            }
        }
        // Handled somewhere else: its peek has nothing more to ask.
        if id == nil, ui.mode == .peek, ui.peekSticky {
            ui.peekSticky = false
            if !ui.hovering { schedulePeekHide(after: 1.5) }
        }
    }

    /// ⌘⏎, ⏎ and the button on the last question: sends the answers to the question the card
    /// shows. They stay in the card until T3 has them.
    private func submitAnswers() {
        guard let card, !ui.answersSending,
              let answers = UserInputQuestion.answers(card.questions, drafts: { self.answerDraft(card.req.id, $0) })
        else { return }
        let request = card.req.id
        ui.answersSending = true
        ui.answersFailed = false
        Task {
            let sent = await store.answer(answers, request: request)
            guard sent else {
                ui.answersSending = false
                withAnimation(Motion.snappy) { ui.answersFailed = true }
                return
            }
            // The card goes: the keys go back to the message field.
            ui.cardFocus = .none
            focusTextField()
            guard store.pendingRequest?.id == request else { ui.answersSending = false; dropAnswers(request); return }
            // T3 took the answers, and the chat still shows the request until T3 says it is
            // done. The card keeps the answers and waits, so it does not show them empty. If T3
            // never lets it go, the card can send again.
            answersTaken = request
            try? await Task.sleep(for: .seconds(10))
            guard answersTaken == request else { return }
            answersTaken = nil
            ui.answersSending = false
        }
    }

    // MARK: - The question card

    /// The question the card shows: one at a time, as in T3
    /// (`apps/web/src/components/chat/ComposerPendingUserInputPanel.tsx`).
    private struct Card {
        let req: Store.PendingRequest
        let questions: [UserInputQuestion]
        let step: Int
        var question: UserInputQuestion { questions[step] }
        var last: Bool { step == questions.count - 1 }
    }

    private var card: Card? {
        guard let req = store.pendingRequest, req.kind == "user_input",
              let items = req.item?["questions"].array, !items.isEmpty else { return nil }
        let questions = items.map(UserInputQuestion.init)
        return Card(req: req, questions: questions, step: min(max(ui.questionStep[req.id] ?? 0, 0), questions.count - 1))
    }

    /// The card may take the keys: no message, selection, list, comment or tour is in the way.
    private var cardMayTakeKeys: Bool {
        ui.draft.isEmpty && ui.clips.isEmpty && !ui.pickerOpen && ui.editingClip == nil && ui.onboarding == nil
    }

    /// The card has been in view long enough that a key on it was meant for it.
    private var cardSeen: Bool {
        requestSeen.map { $0.id == store.pendingRequest?.id && Date().timeIntervalSince($0.at) > 0.3 } == true
    }

    private func answerDraft(_ request: String, _ question: String) -> AnswerDraft {
        ui.answerDrafts[request + "\u{1F}" + question] ?? AnswerDraft()
    }

    /// The places the keys can be in a question, in Tab order: its options, then its field.
    private func stops(_ q: UserInputQuestion) -> [OverlayUIState.CardFocus] {
        (q.options.isEmpty ? [] : [.option(0)]) + (q.allowCustomAnswer ? [.field] : [])
    }

    private func stopIndex(_ stops: [OverlayUIState.CardFocus]) -> Int? {
        switch ui.cardFocus {
        case .option: return stops.firstIndex { if case .option = $0 { true } else { false } }
        case .field: return stops.firstIndex(of: .field)
        case .none: return nil
        }
    }

    /// Puts the keys on a place in the card. On the options, the highlight starts on the
    /// picked one, else on the first.
    private func focus(_ stop: OverlayUIState.CardFocus, in card: Card) {
        switch stop {
        case .option:
            let q = card.question
            let d = answerDraft(card.req.id, q.id)
            ui.cardFocus = .option(q.options.firstIndex { q.isPicked(q.value(of: $0), in: d) } ?? 0)
            // No caret anywhere: Space picks, it does not type.
            panel.makeFirstResponder(nil)
        case .field, .none:
            ui.cardFocus = stop
            focusTextField()
        }
    }

    /// The keys go to the card: its first place, or its last.
    private func enterCard(atEnd: Bool = false) {
        guard let card else { return }
        let stops = stops(card.question)
        guard let stop = atEnd ? stops.last : stops.first else { return }
        focus(stop, in: card)
    }

    private func goToStep(_ step: Int, of card: Card, atEnd: Bool = false) {
        autoAdvance?.cancel()
        withAnimation(Motion.content) { ui.questionStep[card.req.id] = step }
        if cardMayTakeKeys { enterCard(atEnd: atEnd) }
    }

    /// Next, or Send on the last question. As in T3, Next needs this question answered and Send
    /// needs every one. True when it went on.
    @discardableResult
    private func advanceQuestion() -> Bool {
        guard let card, !ui.answersSending else { return false }
        if card.last {
            guard UserInputQuestion.answers(card.questions, drafts: { self.answerDraft(card.req.id, $0) }) != nil
            else { return false }
            submitAnswers()
            return true
        }
        guard card.question.isAnswered(answerDraft(card.req.id, card.question.id)) else { return false }
        goToStep(card.step + 1, of: card)
        return true
    }

    private func previousQuestion() {
        guard let card, card.step > 0 else { return }
        goToStep(card.step - 1, of: card)
    }

    /// Goes on after a single choice is picked, as T3 does.
    private var autoAdvance: Task<Void, Never>?

    /// A click, Space or ⏎ on an option: picks it, or toggles it in a multi-select.
    private func pickOption(_ i: Int) {
        guard let card, card.question.options.indices.contains(i), !ui.answersSending else { return }
        let q = card.question
        let request = card.req.id
        let value = q.value(of: q.options[i])
        withAnimation(Motion.snappy) { ui.answerDrafts[request + "\u{1F}" + q.id] = q.toggling(value, on: answerDraft(request, q.id)) }
        if cardMayTakeKeys {
            ui.cardFocus = .option(i)
            panel.makeFirstResponder(nil)
        }
        // A single choice goes on to the next question a moment after the pick. The last one
        // waits for ⏎ or Send: a pick never sends.
        guard !q.multiSelect, !card.last else { return }
        autoAdvance?.cancel()
        let step = card.step
        autoAdvance = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, let self, let now = self.card, now.req.id == request, now.step == step else { return }
            self.advanceQuestion()
        }
    }

    /// Tab goes to the question's next place, and from its last place to the next question
    /// once this one has an answer. ⇧Tab goes back, to the question before from the first place.
    private func tab(back: Bool, in card: Card) {
        let stops = stops(card.question)
        let at = stopIndex(stops)
        if back {
            if let at, at > 0 { focus(stops[at - 1], in: card) }
            else if at != nil, card.step > 0 { goToStep(card.step - 1, of: card, atEnd: true) }
            else if let stop = stops.last { focus(stop, in: card) }
        } else if let at {
            if at + 1 < stops.count { focus(stops[at + 1], in: card) }
            else if !card.last, card.question.isAnswered(answerDraft(card.req.id, card.question.id)) {
                goToStep(card.step + 1, of: card)
            } else if let stop = stops.first, stops.count > 1 { focus(stop, in: card) }
        } else if let stop = stops.first {
            focus(stop, in: card)
        }
    }

    /// The question card's keys, as in the chat list: ↓ ⌃J ⌃N down, ↑ ⌃K ⌃P up, Space picks,
    /// Tab moves, Esc leaves the card. In the answer field, keys type. Nil when the key is not
    /// the card's.
    private func handleCardKey(_ event: NSEvent) -> Bool? {
        guard ui.mode == .expanded, cardMayTakeKeys, let card else { return nil }
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let q = card.question
        let editor = panel.firstResponder as? NSTextView
        // Only the answer field has a field editor here (the list and the comments are closed).
        let inField = editor?.isFieldEditor == true
        if inField, ui.cardFocus != .field { ui.cardFocus = .field } // a click put the caret there
        let move = Self.vimStep(event) ?? (mods.isEmpty ? [125: 1, 126: -1][event.keyCode] : nil)
        switch event.keyCode {
        case 48 where mods.isEmpty || mods == .shift: // Tab, ⇧Tab
            tab(back: mods == .shift, in: card); return true
        case 53 where mods.isEmpty && ui.cardFocus != .none: // Esc leaves the card; it never answers
            focus(.none, in: card); return true
        case 36 where mods.isEmpty: // ⏎ goes on, or sends on the last question
            // Not a held key, and not before the card was in view.
            guard !event.isARepeat, cardSeen else { return true }
            if advanceQuestion() { return true }
            if case .option(let i) = ui.cardFocus { pickOption(i) } // else ⏎ picks the option
            return true
        default:
            break
        }
        switch ui.cardFocus {
        case .option(let i):
            if let move {
                if i + move >= q.options.count {
                    if q.allowCustomAnswer { focus(.field, in: card) } // past the last option: the field
                } else {
                    ui.cardFocus = .option(max(i + move, 0))
                }
                return true
            }
            if event.keyCode == 49 && mods.isEmpty { // Space
                if cardSeen { pickOption(i) }
                return true
            }
            // A letter goes to the answer field, or to the message field when the question takes no text.
            if mods.subtracting(.shift).isEmpty, let chars = event.characters, !chars.isEmpty,
               chars.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) {
                ui.cardFocus = q.allowCustomAnswer ? .field : .none
                if focusTextFieldNow(), let field = panel.firstResponder as? NSTextView { field.keyDown(with: event) }
                return true
            }
            return nil
        case .field:
            guard inField, let editor, let move else { return nil }
            // Up from the start of the answer, or ⌃K/⌃P in an empty one, goes to the options.
            // Else these are the field's own keys.
            let atStart = editor.selectedRange() == NSRange(location: 0, length: 0)
            if move < 0, !q.options.isEmpty, editor.string.isEmpty || (event.keyCode == 126 && atStart) {
                ui.cardFocus = .option(q.options.count - 1)
                panel.makeFirstResponder(nil)
                return true
            }
            return false
        case .none:
            return nil
        }
    }

    // MARK: - Answers kept on disk

    private let answerShelf = AnswerShelf.standard()
    /// The chat each request with answers belongs to, by request id.
    private var answerThreads: [String: String] = [:]
    var answerRequestsForCheck: Int { answerThreads.count }

    private func startAnswers() {
        for (request, entry) in answerShelf.load() {
            answerThreads[request] = entry.thread
            ui.questionStep[request] = entry.step
            for (question, draft) in entry.drafts { ui.answerDrafts[request + "\u{1F}" + question] = draft }
        }
        watchAnswers()
        watchAnswerRequests()
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.answerShelf.saveNow(self.answerEntries)
            }
        }
    }

    /// The answers being written, grouped by request, for the shelf.
    private var answerEntries: [String: AnswerShelf.Entry] {
        var out: [String: AnswerShelf.Entry] = [:]
        for (key, draft) in ui.answerDrafts where draft != AnswerDraft() {
            let parts = key.split(separator: "\u{1F}", maxSplits: 1).map(String.init)
            guard parts.count == 2, let thread = answerThreads[parts[0]] else { continue }
            out[parts[0], default: .init(thread: thread, step: ui.questionStep[parts[0]] ?? 0, drafts: [:])]
                .drafts[parts[1]] = draft
        }
        return out
    }

    private func watchAnswers() {
        withObservationTracking { _ = (ui.answerDrafts, ui.questionStep) } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.answerShelf.save(self.answerEntries)
                self.watchAnswers()
            }
        }
    }

    private func watchAnswerRequests() {
        withObservationTracking { _ = store.threads } onChange: { [weak self] in
            Task { @MainActor in
                self?.pruneAnswers()
                self?.watchAnswerRequests()
            }
        }
    }

    /// Drops the answers to requests that are gone: their chat no longer waits on them, or the
    /// chat itself is gone from an environment that is loaded.
    private func pruneAnswers() {
        let threads = store.threads
        guard !answerThreads.isEmpty else { return }
        // Only the few chats with answers: this runs on each change to any chat.
        let gone = answerThreads.filter { request, thread in
            if let t = threads[thread] { return t["pendingRuntimeRequest"]["id"].string != request }
            return store.hasRows(in: thread.split(separator: "/").first.map(String.init) ?? "")
        }
        for request in gone.keys { dropAnswers(request) }
    }

    private func dropAnswers(_ request: String) {
        answerThreads[request] = nil
        if ui.questionStep[request] != nil { ui.questionStep[request] = nil }
        let prefix = request + "\u{1F}"
        if ui.answerDrafts.keys.contains(where: { $0.hasPrefix(prefix) }) {
            ui.answerDrafts = ui.answerDrafts.filter { !$0.key.hasPrefix(prefix) }
        }
    }

    var mode: Mode { ui.mode }

    func toggle() {
        if ui.onboarding == .hotkey { onboardingHotkeyPressed(); return }
        ui.mode == .expanded ? hide(cause: "shortcut") : expand(cause: "shortcut")
    }

    /// One line in the log for each open, peek and close, with what caused it, so a burst of
    /// work can be tied to its cause. Without a cause, the line names the caller.
    private func logIsland(_ what: String, _ cause: String?, _ file: String, _ line: Int) {
        let why = cause ?? "\(file.split(separator: "/").last ?? ""):\(line)"
        islandLog.notice("\(what, privacy: .public): \(why, privacy: .public)")
    }

    private let islandLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "dev.t3notch.app", category: "island")

    /// Who has the keyboard: the island's panel, the app, the front app and the field.
    private func logKeyFocus(_ when: String) {
        let key = NSApp.keyWindow.map { $0 === panel ? "island" : String(describing: type(of: $0)) } ?? "none"
        let responder = panel.firstResponder.map { String(describing: type(of: $0)) } ?? "none"
        islandLog.notice("""
            keyboard \(when, privacy: .public): island key \(self.panel.isKeyWindow, privacy: .public), \
            app active \(NSApp.isActive, privacy: .public), key window \(key, privacy: .public), \
            front app \(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "-", privacy: .public), \
            field \(responder, privacy: .public), key tap \(self.keyTap.isRunning, privacy: .public)
            """)
    }

    /// A shortcut the key tap saw while the island is open. The island takes it when it holds
    /// the keyboard (not pinned while you work in another app, and no other window of the app
    /// is key) and uses it; else it goes on to the app in front.
    private func tapKey(_ event: NSEvent, _ name: String) -> Bool {
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "-"
        KeyLog.note(name, "tap saw it: front app \(front), island key \(panel.isKeyWindow), app active \(NSApp.isActive)")
        if let key = NSApp.keyWindow, key !== panel { KeyLog.note(name, "passed on: another window of the app is key"); return false }
        if keysElsewhere { KeyLog.note(name, "passed on: you are in another app"); return false }
        guard ui.mode == .expanded, clipper == nil else { return false }
        return loggedKey(event)
    }

    func expand(cause: String? = nil, file: String = #fileID, line: Int = #line) {
        if ui.mode != .expanded { logIsland("open", cause, file, line) }
        peekHideTask?.cancel()
        composerTargetChanged()
        ui.sendFailed = false
        // A chat opened in T3 while the island held work for another chat.
        store.focusLastOpened()
        store.markReplySeen()
        let wasHidden = ui.mode == .hidden
        if wasHidden { place(on: NotchGeometry.screenUnderMouse()) }
        // A request that waited while the island was away comes into view now: its keys wait a
        // moment from here, so a key meant for something else answers nothing.
        if wasHidden, let id = store.pendingRequest?.id { requestSeen = (id, Date()) }
        rememberFrontApp()
        present()
        panel.makeKey()
        keysElsewhere = false
        logKeyFocus("at open")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, self.ui.mode == .expanded else { return }
            self.logKeyFocus("0.3 s after open")
        }
        animateMode(.expanded, afterLayout: wasHidden)
        startDraftSync()
        // No chat focused: open straight onto the list of chats.
        if store.destination == nil && store.connection == .connected && !ui.pickerOpen && ui.onboarding == nil {
            setPicker(true)
        } else if card != nil, cardMayTakeKeys, ui.cardFocus == .none {
            // A question waits: the keys go to its card.
            enterCard()
        } else {
            focusTextField()
        }
    }

    /// Shows the reply without taking focus; fades after a delay unless hovered.
    func peek(autoHide: Bool, compact: Bool = false, cause: String? = nil, file: String = #fileID, line: Int = #line) {
        // A chat that needs you, while the pointer's small peek shows: show the full one.
        // A finished reply after it: the full peek takes a new time to read.
        if ui.mode == .peek, !compact {
            if ui.peekCompact { logIsland("peek", cause, file, line) }
            if ui.peekCompact { withAnimation(Motion.open) { ui.peekCompact = false } }
            peekHideTask?.cancel()
            ui.peekSticky = !autoHide
            if autoHide { schedulePeekHide(after: 8) }
            return
        }
        guard ui.mode == .hidden else { return }
        logIsland(compact ? "small peek" : "peek", cause, file, line)
        ui.peekCompact = compact
        ui.peekSticky = !autoHide && !compact
        place(on: NotchGeometry.screenUnderMouse())
        present()
        animateMode(.peek, afterLayout: true, with: compact ? Motion.hover : Motion.open)
        if autoHide { schedulePeekHide(after: 8) }
    }

    /// The app that had keyboard focus before the island took it.
    private var previousApp: NSRunningApplication?
    /// Ranks the projects in the new-chat picker (⌘N).
    let newChatRouting = NewChatRouting()
    /// Set by the app delegate: opens the settings window.
    var onOpenSettings: (() -> Void)?

    private func rememberFrontApp() {
        let front = NSWorkspace.shared.frontmostApplication
        if front?.processIdentifier != ProcessInfo.processInfo.processIdentifier { previousApp = front }
    }

    /// Opens the thread in T3 (which takes focus) and hides the island.
    /// Opens the chat in T3 and hands over what is in the island: the draft text fills T3's
    /// chat box and the clips are pasted in as attachments. The island is cleared, since the
    /// draft now lives in T3.
    func openInT3() {
        // T3's field holds attachments of this draft: T3 has the draft, and a hand-over would
        // write its text over them.
        if ui.clips.contains(where: { $0.t3 != nil }) || (syncedDraft != nil && !t3Held.isEmpty) {
            hide(returnFocus: false)
            store.openTargetInT3(prompt: nil)
            return
        }
        let text = ui.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let clips = ui.clips
        hide(returnFocus: false)
        // With clips, the text is pasted after them (see Handoff); without, the link carries it.
        // A paste needs T3 running and Accessibility: without them the selections stay here.
        let pid = store.t3App?.processIdentifier
        let pasteClips = !clips.isEmpty && pid != nil && Permission.accessibility.isGranted
        store.openTargetInT3(prompt: text.isEmpty || pasteClips ? nil : text)
        guard !text.isEmpty || !clips.isEmpty, let chat = store.targetThreadId else { return }
        ui.draft = ""
        ui.clips = pasteClips ? [] : clips.map { clip in
            var clip = clip
            clip.offset = nil
            return clip
        }
        guard pasteClips, let pid else { return }
        Handoff.pasteClips(clips, text: text, into: pid) { [weak self] arrived in
            // T3 never came to the front: nothing was pasted, so it is all still yours.
            if !arrived { self?.bringBack(ChatDraft(text: text, clips: clips), to: chat) }
        }
    }

    /// Gives keyboard focus back to the app you were in, if the island had taken it.
    private func returnFocus() {
        guard panel.isKeyWindow else { return }
        panel.resignKey()
        // Only to the app that is still in front: you may have gone to another one.
        guard !Store.demo, let previous = previousApp, // the demo stage stays in front
              NSWorkspace.shared.frontmostApplication?.processIdentifier == previous.processIdentifier else { return }
        previous.activate()
    }

    /// Hides the island. `returnFocus: false` when another app is about to take focus
    /// anyway (opening the thread in T3), so the two activations don't fight.
    func hide(returnFocus shouldReturn: Bool = true, cause: String? = nil, file: String = #fileID, line: Int = #line) {
        if ui.mode != .hidden { logIsland("close", cause, file, line) }
        peekHideTask?.cancel()
        ui.composer.close()
        stopDraftSync()
        onboardingSelectHidden(selecting: clipper != nil)
        if shouldReturn { returnFocus() } else { panel.resignKey() }
        withAnimation(Motion.close) {
            ui.mode = .hidden
            ui.pickerOpen = false
            ui.picker.query = ""
        }
        ui.peekSticky = false
        ui.sendFailed = false
        ui.overHeaderButton = false
        panel.ignoresMouseEvents = true
        stopMouseTimer()
        store.focusLastOpened() // as in `expand`
        // Take the canvas away once the island has shrunk into the notch.
        orderOutTask?.cancel()
        orderOutTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(450 * Motion.pace)))
            guard let self, !Task.isCancelled, self.ui.mode == .hidden else { return }
            self.panel.orderOut(nil)
        }
    }

    // MARK: - T3's own draft

    private let composer = T3Composer()
    private var draftSyncTimer: Timer?
    private var draftSyncBusy = false
    /// The text of T3's message field when the island and T3 last agreed; nil while they do
    /// not share a draft (T3 shows another chat, or both had their own text).
    private var syncedDraft: String?
    /// The attachments in T3's field when the island and T3 last agreed. While there are some,
    /// the island writes nothing into T3's field: a write replaces all of it and would take
    /// them out. Then T3 also sends the message (see `sendThroughT3`).
    private var t3Held: [T3Attachment] = []
    private let draftLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "dev.t3notch.app", category: "draft")

    /// T3's message field for the island's chat: only while T3's window shows that chat.
    private var composerTarget: (pid: pid_t, title: String, chat: String)? {
        guard Settings.syncDraft, Permission.accessibility.isGranted, ui.onboarding == nil, !Store.demo,
              let id = store.targetThreadId, store.chatShownInT3 == id,
              let title = store.targetTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty,
              let pid = store.t3App?.processIdentifier else { return nil }
        return (pid, title, id)
    }

    /// Two drafts are one when only the white space at the end differs.
    private static func sameDraft(_ a: String, _ b: String) -> Bool {
        func trimmed(_ s: String) -> Substring { s[..<(s.lastIndex(where: { !$0.isWhitespace }).map { s.index(after: $0) } ?? s.startIndex)] }
        return trimmed(a) == trimmed(b)
    }

    /// While the island is open on the chat T3 shows, the island's message and T3's message
    /// field are one draft: what you type in one is in the other within half a second.
    private func startDraftSync() {
        guard draftSyncTimer == nil else { return }
        let timer = Timer(timeInterval: 0.4, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncDraft() }
        }
        RunLoop.main.add(timer, forMode: .common)
        draftSyncTimer = timer
        syncDraft()
    }

    /// The island closes. A draft that T3's field also has leaves the island: it would keep
    /// the island on this chat, and T3 has it.
    private func stopDraftSync() {
        draftSyncTimer?.invalidate()
        draftSyncTimer = nil
        guard let target = composerTarget, syncedDraft != nil, ui.sending == 0 else { syncedDraft = nil; return }
        if !t3Held.isEmpty {
            // T3 has this draft with its attachments: the island lets go of a copy that is T3's
            // draft as it is, and writes nothing.
            if let synced = syncedDraft, Self.sameDraft(ui.draft, synced), ui.clips.allSatisfy({ $0.t3 != nil }) {
                ui.draft = ""
                ui.clips = []
            }
            syncedDraft = nil
            return
        }
        guard ui.clips.isEmpty else { syncedDraft = nil; return }
        let mine = ui.draft, synced = syncedDraft
        syncedDraft = nil
        guard !mine.isEmpty else { return }
        // T3 has it already: no write, which would move the cursor in T3's field.
        if let synced, Self.sameDraft(mine, synced) {
            composer.place(caret: ui.draftCaret, pid: target.pid, chatTitle: target.title)
            ui.draft = ""
            return
        }
        composer.write(mine, caret: ui.draftCaret, pid: target.pid, chatTitle: target.title) { [weak self] now in
            guard let self, let now, Self.sameDraft(now, mine), self.ui.mode != .expanded, self.ui.draft == mine else { return }
            self.ui.draft = ""
            self.store.focusLastOpened()
        }
    }

    /// The message leaves from the island, so T3's field must not keep a copy of it.
    private func draftSent() {
        // Not while T3's field holds attachments: the write would take them out unsent.
        if syncedDraft != nil, t3Held.isEmpty, let target = composerTarget {
            composer.write("", pid: target.pid, chatTitle: target.title)
        }
        syncedDraft = nil
    }

    /// A text that T3's field did not keep as the island wrote it.
    private var refusedDraft: String?

    private func syncDraft() {
        guard !draftSyncBusy else { return }
        guard let target = composerTarget else { syncedDraft = nil; return }
        let mine = ui.draft
        draftSyncBusy = true
        // You typed in the island: T3's field takes it.
        if let synced = syncedDraft, !Self.sameDraft(mine, synced) {
            // T3's field holds attachments, and a write would take them out: the drafts go apart.
            if !t3Held.isEmpty { syncedDraft = nil; draftSyncBusy = false; return }
            // T3 did not keep this text as written: the same write again would not help.
            if let refused = refusedDraft, refused == mine { draftSyncBusy = false; return }
            refusedDraft = nil
            // Look first: text typed in T3 since the last round must not be written over.
            composer.read(pid: target.pid, chatTitle: target.title) { [weak self] theirs in
                guard let self else { return }
                guard let theirs, self.composerTarget?.chat == target.chat, self.ui.draft == mine, theirs.held.isEmpty,
                      Self.sameDraft(theirs.text, synced) || Self.sameDraft(theirs.text, mine) else {
                    // The chat changed, you typed on, both sides changed, or T3's field now holds
                    // an attachment: they stay apart.
                    self.draftSyncBusy = false
                    if self.composerTarget?.chat != target.chat || theirs.map({ !$0.held.isEmpty || !Self.sameDraft($0.text, synced) }) ?? true {
                        self.syncedDraft = nil
                    }
                    return
                }
                self.composer.write(mine, caret: self.ui.draftCaret, pid: target.pid, chatTitle: target.title) { [weak self] now in
                    guard let self else { return }
                    self.draftSyncBusy = false
                    // The answer is for the chat it was written to, not for the one shown now.
                    guard self.composerTarget?.chat == target.chat else { self.syncedDraft = nil; return }
                    self.syncedDraft = now
                    if let now, !Self.sameDraft(now, mine) {
                        self.refusedDraft = mine
                        self.draftLog.notice("T3 keeps the draft differently: wrote \(mine.count, privacy: .public), has \(now.count, privacy: .public)")
                    }
                }
            }
            return
        }
        composer.read(pid: target.pid, chatTitle: target.title) { [weak self] draft in
            guard let self else { return }
            self.draftSyncBusy = false
            // No field, T3 moved to another chat, or you typed while T3 answered.
            guard let draft, self.composerTarget?.chat == target.chat, self.ui.draft == mine else {
                if draft == nil { self.syncedDraft = nil }
                return
            }
            let text = draft.text
            if let synced = self.syncedDraft {
                guard !Self.sameDraft(text, synced) || draft.held != self.t3Held else { return }
                if self.panel.isKeyWindow, !mine.isEmpty, self.t3Held.isEmpty, draft.held.isEmpty {
                    // The island has the keyboard, so you did not type in T3: its editor
                    // changed the text by itself (it can bring back text that a write took
                    // out). What you see in the island stays. The next round writes it again.
                    self.syncedDraft = text
                } else {
                    // You typed in T3, or T3 sent its draft: the island takes it.
                    self.adopt(draft)
                }
            } else if mine.isEmpty || Self.sameDraft(text, mine) {
                // The island had nothing of its own: T3's draft is the draft.
                self.adopt(draft)
            } else if text.isEmpty, draft.held.isEmpty {
                // T3 had nothing: the next round gives it the island's text. Chips of T3's
                // attachments go: T3 sent them or took them out.
                if self.ui.clips.contains(where: { $0.t3 != nil }) { self.ui.clips.removeAll { $0.t3 != nil } }
                self.t3Held = []
                self.syncedDraft = ""
            }
            // Both had their own text: they stay apart, so nothing is lost.
        }
    }

    /// The island takes T3's draft: its text, and a chip for each of T3's attachments at its
    /// place, never their names and sizes as words.
    private func adopt(_ draft: T3Draft) {
        let old = ui.clips.filter { $0.t3 != nil }
        let new = draft.attachments.enumerated().map { i, item in
            // The same attachment at the same place keeps its chip, so the field does not redraw.
            old.indices.contains(i) && old[i].t3 == item.attachment && old[i].offset == item.offset
                ? old[i] : Clip.fromT3(item.attachment, at: item.offset)
        }
        if !Self.sameDraft(draft.text, ui.draft) { ui.draft = draft.text }
        if new.map(\.id) != old.map(\.id) {
            withAnimation(Motion.snappy) { ui.clips = new + ui.clips.filter { $0.t3 == nil } }
        }
        syncedDraft = draft.text
        t3Held = draft.held
    }

    /// The message holds T3's own attachments, whose data the island cannot read. So T3 sends
    /// it: the island presses T3's send button, as a click would, and T3's field empties. Only
    /// while the island's copy is T3's draft as it is: else nothing goes and T3 keeps all.
    private func sendThroughT3() {
        guard ui.sending == 0 else { return }
        guard let target = composerTarget, let synced = syncedDraft, Self.sameDraft(ui.draft, synced),
              ui.clips.allSatisfy({ $0.t3 != nil }), ui.clips.compactMap(\.t3) == t3Held else {
            store.lastSendError = "This message has a picture from T3. Send it from T3, or remove the picture here to send the text."
            return
        }
        store.lastSendError = nil
        ui.sending += 1
        composer.submit(pid: target.pid, chatTitle: target.title) { [weak self] pressed in
            guard let self else { return }
            guard pressed else {
                self.ui.sending -= 1
                self.store.lastSendError = "T3 did not take the message. Send it from T3."
                return
            }
            // T3 empties its field when the message goes, and the next rounds bring that here.
            Task { @MainActor [weak self] in
                for _ in 0..<16 {
                    try? await Task.sleep(for: .milliseconds(250))
                    guard let self, !self.t3Held.isEmpty else { break }
                }
                self?.ui.sending -= 1
            }
        }
    }

    private func present() {
        orderOutTask?.cancel()
        panel.orderFrontRegardless()
        startMouseTimer()
    }

    private func startMouseTimer() {
        guard mouseTimer == nil else { return }
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.ui.mode != .hidden else { return }
                self.updateMouse()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        mouseTimer = timer
    }

    private func stopMouseTimer() {
        mouseTimer?.invalidate()
        mouseTimer = nil
    }

    /// Sets the mode with the open spring. From hidden, wait one runloop turn so the
    /// collapsed island is on screen first and the spring has somewhere to start from.
    /// The content lays out for the new mode first, unseen and with no animation, so the
    /// island's frame has its open size before the spring starts and only the shape moves.
    private func animateMode(_ mode: Mode, afterLayout: Bool, with animation: Animation = Motion.open) {
        if mode != .hidden, ui.mode == .hidden, ui.layoutMode != mode {
            var quiet = Transaction()
            quiet.disablesAnimations = true
            withTransaction(quiet) { ui.layoutMode = mode }
        }
        let apply: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            withAnimation(animation) {
                self.ui.mode = mode
                if mode != .hidden { self.ui.layoutMode = mode }
                if mode == .expanded { self.ui.peekCompact = false }
            }
            if mode != .hidden { self.wrongControl.hide() } // the open island has no notice
            self.updateMouse()
        }
        if afterLayout { DispatchQueue.main.async(execute: apply) } else { apply() }
    }

    private func schedulePeekHide(after seconds: Double) {
        peekHideTask?.cancel()
        peekHideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, !Task.isCancelled, self.ui.mode == .peek, !self.ui.hovering else { return }
            self.hide(cause: "peek timeout")
        }
    }

    private func place(on screen: NSScreen) {
        geometry = NotchGeometry.forScreen(screen)
        ui.notchSize = geometry.notchSize
        ui.hasRealNotch = geometry.hasRealNotch
        let onDotScreen = screen.frame == StatusDotController.dotScreen.frame
        if ui.islandOnDotScreen != onDotScreen { ui.islandOnDotScreen = onDotScreen }
        ui.maxReplyHeight = screen.frame.height * 0.4
        // Room for the widest island, its shadow, and the tallest content.
        let w: CGFloat = 760
        let h = min(screen.frame.height, geometry.notchSize.height + ui.maxReplyHeight + 380)
        panel.setFrame(NSRect(x: geometry.screenFrame.midX - w / 2, y: geometry.screenFrame.maxY - h, width: w, height: h),
                       display: true)
    }

    // MARK: - Mouse

    /// The island's rectangle in screen coordinates.
    private var islandScreenRect: NSRect {
        let r = ui.islandFrame // SwiftUI global space: top-left origin, in the hosting view
        let f = panel.frame
        return NSRect(x: f.minX + r.minX, y: f.maxY - r.maxY, width: r.width, height: r.height)
    }

    /// Tells select mode where the island is, so it can be picked as any app can.
    private func publishIsland() {
        guard ui.mode != .hidden, let primary = NSScreen.screens.first else { IslandWindow.current = nil; return }
        let r = islandScreenRect
        (NSApp as? NotchApplication)?.island = panel
        IslandWindow.current = (CGWindowID(panel.windowNumber),
                                CGRect(x: r.minX, y: primary.frame.maxY - r.maxY, width: r.width, height: r.height))
    }

    /// Lets clicks through the transparent canvas, tracks hover over the island, and
    /// peeks when the pointer rests on the notch while an agent works.
    private func updateMouse() {
        let p = NSEvent.mouseLocation
        if ui.mode == .hidden {
            // Runs often (the island's own monitors and timer): only what changes reaches AppKit.
            if IslandWindow.current != nil { publishIsland() }
            if !panel.ignoresMouseEvents { panel.ignoresMouseEvents = true }
            setHovering(false)
            checkNotchHover(p)
            return
        }
        publishIsland()
        let inside = NSMouseInRect(p, islandScreenRect.insetBy(dx: -4, dy: -4), false)
        if panel.ignoresMouseEvents == inside { panel.ignoresMouseEvents = !inside }
        setHovering(inside)
    }

    // MARK: - Global monitors

    /// A global monitor wakes the app for each event of its kinds in every app: each move of
    /// the pointer, each click. So each runs only while the island shows: moves for its hover,
    /// clicks because a click elsewhere closes it. While it is closed, the hover sensor hears a
    /// pointer that rests on the notch (`NotchHoverSensor`).
    private func watchMouseMonitors() {
        hoverSensor.onPointer = { [weak self] in
            guard let self else { return }
            // On the dot's notch, the ear says what the dot means, at once (`EarView.spec`).
            let p = NSEvent.mouseLocation
            let onNotch = self.hoverSensor.active && NotchHoverSensor.rect(for: StatusDotController.dotScreen)
                .map { NSMouseInRect(p, $0, false) } == true
            if self.ui.ear.onNotch != onNotch { self.ui.ear.onNotch = onNotch }
            guard self.ui.mode == .hidden else { return }
            self.checkNotchHover(p)
        }
        hoverSensor.onClick = { [weak self] in
            guard let self, self.ui.mode == .hidden else { return }
            self.expand(cause: "click on notch")
        }
        observeMouseMonitors()
    }

    private func observeMouseMonitors() {
        withObservationTracking { updateMouseMonitors() } onChange: { [weak self] in
            Task { @MainActor in self?.observeMouseMonitors() }
        }
    }

    private var globalMouseMask: NSEvent.EventTypeMask = []
    /// A global mouse monitor runs now (for `--idle-check`).
    var mouseMonitorForCheck: Bool { globalMouseMonitor != nil }
    private var watchingSettings: NSObjectProtocol?

    private func updateMouseMonitors() {
        let open = ui.mode != .hidden
        keyTap.setRunning(ui.mode == .expanded)
        let hover = !open && Settings.expandOnHover && store.targetThreadId != nil && !ui.notchScreenFullscreen
        let mask: NSEvent.EventTypeMask = open ? [.mouseMoved, .leftMouseDragged] : []
        hoverSensor.setActive(hover)
        if !hover, ui.ear.onNotch { ui.ear.onNotch = false }
        if mask != globalMouseMask {
            if let m = globalMouseMonitor { NSEvent.removeMonitor(m) }
            globalMouseMonitor = mask.isEmpty ? nil : NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] _ in
                IdleCheck.globalMouseEvents &+= 1
                MainActor.assumeIsolated { self?.updateMouse() }
            }
            globalMouseMask = mask
        }
        if open, outsideClickMonitor == nil {
            outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
                MainActor.assumeIsolated { self?.clickedOutside() }
            }
        } else if !open, let m = outsideClickMonitor {
            NSEvent.removeMonitor(m)
            outsideClickMonitor = nil
        }
        // Not on every change while closed: the ear's hover words change state here too.
        if !hover { hoverDwell?.cancel(); hoverDwell = nil }
        // "Open on hover" is not observable: its window and `t3notch` both say when it changes.
        if watchingSettings == nil {
            watchingSettings = SettingsSync.observe { [weak self] _ in self?.updateMouseMonitors() }
            NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil,
                                                   queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateMouseMonitors() }
            }
        }
    }

    private func setHovering(_ hovering: Bool) {
        guard ui.hovering != hovering else { return }
        ui.hovering = hovering
        // A request's peek stays until the request is handled or you fold it away.
        let waits = ui.peekSticky && (store.pendingRequest != nil || ui.sendFailed)
        if ui.mode == .peek, !hovering, !waits { schedulePeekHide(after: Self.peekLeaveDelay) }
        if hovering { peekHideTask?.cancel() }
    }

    /// How long a peek stays after the pointer leaves it: long enough to forgive a pointer
    /// that slips off the edge and comes back, short enough to feel like it follows you.
    private static let peekLeaveDelay = 0.6

    private func checkNotchHover(_ p: NSPoint) {
        // Setting on: any focused chat, not over a fullscreen app.
        guard Settings.expandOnHover, store.targetThread != nil, !ui.notchScreenFullscreen else { return }
        let g = NotchGeometry.forScreen(NotchGeometry.screenUnderMouse())
        let rect = g.notchRect.insetBy(dx: -8, dy: 0)
        // A pointer that passes on its way to a tab or a menu, or that drags something, is
        // not asking: the pointer must rest on the notch. Each move of more than a few points
        // starts the wait again, so a slow pass over the notch never peeks.
        guard NSMouseInRect(p, rect, false), NSEvent.pressedMouseButtons == 0 else {
            hoverDwell?.cancel()
            hoverDwell = nil
            return
        }
        if hoverDwell != nil, abs(p.x - hoverRestAt.x) <= Self.hoverRestSlop, abs(p.y - hoverRestAt.y) <= Self.hoverRestSlop {
            return
        }
        hoverDwell?.cancel()
        hoverRestAt = p
        hoverDwell = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Self.hoverRestMs))
            guard let self, !Task.isCancelled else { return }
            self.hoverDwell = nil
            let now = NSEvent.mouseLocation
            guard self.ui.mode == .hidden, NSEvent.pressedMouseButtons == 0, NSMouseInRect(now, rect, false),
                  abs(now.x - p.x) <= Self.hoverRestSlop, abs(now.y - p.y) <= Self.hoverRestSlop else { return }
            self.peek(autoHide: false, compact: true, cause: "hover")
            self.schedulePeekHide(after: 1.5) // stays while hovered
        }
    }

    private var hoverDwell: Task<Void, Never>?
    /// Where the pointer came to rest on the notch.
    private var hoverRestAt = NSPoint.zero
    /// How long and how still the pointer rests before the island peeks.
    static let hoverRestMs = 350
    static let hoverRestSlop: CGFloat = 4

    // MARK: - Keyboard

    /// SwiftUI's FocusState is unreliable in a non-activating panel, so focus the one
    /// visible text field through AppKit once SwiftUI has mounted it.
    private func focusTextField() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            _ = self?.focusTextFieldNow()
        }
    }

    /// The text cursor shows (in the accent colour) only while there is text, so the
    /// collapsed input has no stray cursor and the open one always has a visible one.
    private func updateCursor() {
        guard let editor = panel.firstResponder as? NSTextView else { return }
        // A field editor is a one-line field's own editor (an answer, the chat search): it is
        // always in view. Only the message field can be collapsed.
        let showing = editor.isFieldEditor || ui.pickerOpen || ui.inputShows
        editor.insertionPointColor = showing ? .controlAccentColor : .clear
        editor.updateInsertionPointStateAndRestartTimer(true)
    }

    /// Focuses the visible text field; returns false when there is none.
    @discardableResult
    private func focusTextFieldNow() -> Bool {
        guard let fields = panel.contentView?.editableTexts, !fields.isEmpty else { return false }
        // Lowest first. The message field is the lowest; a selection's comment sits just above
        // it, and a question's answer field above both. A comment that just closed can still be
        // in the view while it fades: then the message field, the lowest, is the one.
        let byHeight = fields.sorted { $0.convert($0.bounds, to: nil).midY < $1.convert($1.bounds, to: nil).midY }
        var target = byHeight[0]
        if ui.editingClip != nil, byHeight.count > 1 {
            target = byHeight[1]
        } else if card != nil, cardMayTakeKeys {
            switch ui.cardFocus {
            case .option: // the keys are on an option: no caret
                panel.makeFirstResponder(nil)
                return true
            case .field: target = byHeight[byHeight.count - 1]
            case .none: break
            }
        }
        let ok = panel.makeFirstResponder(target)
        updateCursor()
        return ok
    }

    /// True while a text field is being edited (its field editor is first responder).
    private var isEditingText: Bool {
        (panel.firstResponder as? NSTextView)?.isEditable == true
    }

    /// Overlay shortcuts. Returns true when the key was handled.
    /// `handleKey`, with a `keys` log line for a named shortcut (`KeyLog`).
    private func loggedKey(_ event: NSEvent) -> Bool {
        keyNote = nil
        let used = handleKey(event)
        if let name = KeyLog.shortcut(event) {
            KeyLog.note(name, (used ? "handled" : "passed on") + (keyNote.map { ": " + $0 } ?? ""))
        }
        return used
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        if handleOnboardingKey(event) { keyNote = "the tour has the keys"; return true }
        // An input method is composing: every key is its own until the text is in.
        if (panel.firstResponder as? NSTextView)?.hasMarkedText() == true { keyNote = "an input method is composing"; return false }
        if ui.composer.isOpen, panel.firstResponder is DraftTextView, let used = handleComposerKey(event) {
            keyNote = "the composer's list has the keys"; return used
        }
        if let used = handleCardKey(event) { keyNote = "the question card has the keys"; return used }
        // ⌃N, ⌃P and ⌃K are text keys while there is text to move in.
        if let step = Self.vimStep(event), ui.pickerOpen || (ui.draft.isEmpty && ui.editingClip == nil) {
            if ui.pickerOpen { movePicker(by: step) } else { scrollReply(by: step) }
            return true
        }
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let cmd = mods.contains(.command)
        let request = store.pendingRequest
        let approval = request.map { $0.kind != "user_input" } ?? false
        // The chat list's shortcut is rebindable (⌘K by default).
        if Settings.showChatsKey.matches(event) {
            setPicker(!ui.pickerOpen); return true
        }
        if Settings.openInT3Key?.matches(event) == true { // ⌘O by default: open in T3, hide the island
            openInT3(); return true
        }
        // A selection's comment is open: ⏎ is that field's key, not the approval's.
        let commenting = ui.editingClip.map { id in ui.clips.contains { $0.id == id } } ?? false
        if commenting, event.keyCode == 36 && !cmd { return false }
        // The approval's keys answer the agent only when nothing else can be meant: no
        // message, no selection, no list, no comment, and time to have seen the card.
        let answers = approval && !ui.pickerOpen && !commenting && ui.draft.isEmpty && ui.clips.isEmpty
            && mods.subtracting(.command).isEmpty
            && requestSeen.map { $0.id == request?.id && Date().timeIntervalSince($0.at) > 0.3 } == true
        switch event.keyCode {
        case 53: // Esc backs out one level, then closes. It never answers the agent.
            if ui.pickerOpen { closePickerLevel(); return true }
            if let open = ui.editingClip { // back to the message
                withAnimation(Motion.content) { ui.editingClip = nil }
                if ui.clips.contains(where: { $0.id == open }) { focusTextField(); return true }
            }
            if ui.reveal > 0 { ui.returnToReply(); return true } // back from the history
            hide(cause: "Esc"); return true
        case 45 where mods == .command: // ⌘N: a new chat, in the project you pick (T3's `chat.new`)
            showNewChatPicker(); return true
        case 51 where ui.pickerOpen && ui.picker.projects && ui.picker.query.isEmpty && mods.isEmpty:
            backToChats(); return true // ⌫ in an empty search goes back to the chats, as in T3
        case 13 where mods == .command: // ⌘W
            hide(cause: "Cmd-W"); return true
        case 6 where mods == .command && moveFits: // ⌘Z right after a move takes it back
            moveBack(); return true
        case 36 where ui.pickerOpen && mods == .command: // ⌘⏎ in the list moves the draft to that chat
            moveDraft(toRow: ui.picker.index); return true
        case 51 where cmd && answers: // ⌘⌫
            Task { await store.respond(decision: "decline", request: request?.id) }; return true
        case 116: // Page Up
            scrollReply(by: -4); return true
        case 121: // Page Down
            scrollReply(by: 4); return true
        case 43 where cmd: // ⌘, opens settings
            onOpenSettings?(); return true
        case 35 where cmd: // ⌘P starts select mode, as a tap of the select keys does
            selectTap(); return true
        case 47 where cmd: // ⌘.
            Task { await store.interruptRun() }; return true
        case 36 where cmd && answers: // ⌘⏎
            Task { await store.respond(decision: "acceptForSession", request: request?.id) }; return true
        case 36 where cmd && request?.kind == "user_input" && !ui.pickerOpen
            && ui.draft.isEmpty && ui.clips.isEmpty: // ⌘⏎ on a question sends its answers
            submitAnswers(); return true
        case 36 where cmd && !ui.pickerOpen: // ⌘⏎ does what ⏎ does not: queue or steer
            sendDraft(steer: !Settings.enterSteers); return true
        case 36 where answers: // ⏎
            Task { await store.respond(decision: "accept", request: request?.id) }; return true
        case 36 where ui.pickerOpen && mods.isEmpty: // ⏎ opens the highlighted chat, whatever holds the keys
            pickHighlighted(); return true
        case 125 where ui.pickerOpen: // ↓
            movePicker(by: 1); return true
        case 126 where ui.pickerOpen: // ↑
            movePicker(by: -1); return true
        default:
            // Typing with no field focused (e.g. after clearing collapsed the input):
            // focus the field and give it this key, so no character is lost.
            let plain = event.modifierFlags.intersection([.command, .control]).isEmpty
            if plain, !isEditingText, let chars = event.characters, !chars.isEmpty,
               chars.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }),
               focusTextFieldNow(), let editor = panel.firstResponder as? NSTextView {
                editor.keyDown(with: event)
                return true
            }
            return false
        }
    }

    /// The keys of the composer's list while it is open: ↑ ↓ ⌃J ⌃K ⌃N ⌃P move, ⏎ and Tab
    /// take the row, Esc closes the list and nothing more. Nil for a key that is the field's.
    private func handleComposerKey(_ event: NSEvent) -> Bool? {
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if let step = Self.vimStep(event) { ui.composer.picker.move(by: step); return true }
        guard mods.isEmpty else { return nil }
        switch event.keyCode {
        case 125: ui.composer.picker.move(by: 1); return true   // ↓
        case 126: ui.composer.picker.move(by: -1); return true  // ↑
        case 36, 76, 48: ui.composer.accept(); return true      // ⏎, keypad ⏎, Tab
        case 53: ui.composer.dismiss(); return true             // Esc
        default: return nil
        }
    }

    /// A row that does more than write text: `/model` opens its list, a model or `/clear` acts
    /// on the chat, a pull request keeps its record for the send. True when the row wrote
    /// nothing; false lets the list write the row's text (empty for a command) as usual.
    private func composerAction(_ item: ComposerItem) -> Bool {
        guard let action = item.action, let key = store.destination else { return false }
        switch action {
        case .models:
            let rows = composerCandidates.modelChoices(for: key)
            guard !rows.isEmpty else { store.showNotice("No models to switch to"); return false }
            ui.composer.push(rows)
            return true
        case .setModel(let instance, let slug, let name):
            Task { await store.setModel(of: key, instance: instance, slug: slug, name: name) }
        case .clear:
            store.armFreshSession(key)
        case .pullRequest(let pr):
            let reference = ComposerSyntax.pullRequestReference(pr)
            if let id = reference.record["contextId"].string { store.pullRequestRecords[id] = reference.record }
        case .pairAgain(let environmentId):
            composerCandidates.pairAgain(environmentId)
            store.showNotice("Pairing again for files")
            ui.composer.close()
            return true
        }
        return false
    }

    /// `/clear` written out and sent arms a fresh session, as in T3. `/side` that T3 would not
    /// start stays in the field with a notice. True when the draft does not go out as a message.
    private func handledChatCommand(_ text: String, clips: [Clip], to key: String) -> Bool {
        if ComposerSyntax.isClearCommand(text), clips.isEmpty, composerCandidates.canClear(key) {
            store.armFreshSession(key)
            withAnimation(Motion.content) { ui.draft = "" }
            return true
        }
        guard let prompt = ComposerSyntax.sideChatCommand(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        if !composerCandidates.canSideChat(key) { store.showNotice("Side chat not started: not offered for this chat"); return true }
        if prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, clips.isEmpty {
            store.showNotice("Write the question after the command")
            return true
        }
        return false
    }

    /// The message goes to another chat (or the island opens): the list's rows and the chip
    /// names follow that chat.
    private func composerTargetChanged() {
        ui.composer.close()
        composerCandidates.prepare(for: store.destination)
        refreshComposerVocabulary()
    }

    private func refreshComposerVocabulary() {
        let vocabulary = composerCandidates.vocabulary(for: store.destination)
        if ui.composer.vocabulary != vocabulary { ui.composer.vocabulary = vocabulary }
    }

    /// ⌃J / ⌃N move down, ⌃K / ⌃P move up. Returns nil for any other key.
    private static func vimStep(_ event: NSEvent) -> Int? {
        let mods = event.modifierFlags.intersection([.control, .command, .option, .shift])
        guard mods == .control else { return nil }
        switch event.keyCode {
        case 38, 45: return 1   // j, n
        case 40, 35: return -1  // k, p
        default: return nil
        }
    }

    func movePicker(by step: Int) {
        ui.picker.move(by: step)
    }

    /// Scrolls the reply by about four lines per press.
    private func scrollReply(by step: Int) {
        let y = min(max(ui.replyOffset + CGFloat(step) * 64, 0), ui.replyMaxOffset)
        ui.leaveEnd()
        ui.scrollReply(to: .y(y), animation: Motion.snappy)
    }

    private var lastSteer = false

    /// ⏎ and ⌘⏎: the message leaves and the island closes. A message that cannot go now
    /// stays where it is, with the reason under it.
    func sendDraft(steer: Bool) {
        let text = ui.draft
        let clips = ui.clips
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !clips.isEmpty else { return }
        if ui.reveal > 0 { ui.returnToReply() } // what you send shows under the newest
        // T3's own attachments go only with T3's own send: never the text without them.
        if clips.contains(where: { $0.t3 != nil }) { sendThroughT3(); return }
        // Keep the draft when the selections cannot go in one message.
        guard Store.clipPlan(clips) != nil else {
            store.lastSendError = "Too many or too large selections for one message. Remove some and send again."
            return
        }
        lastSteer = steer
        if let to = store.destination, handledChatCommand(text, clips: clips, to: to) { return }
        guard let to = store.destination, store.canReach(to) else {
            Task { _ = await store.send(text, steer: steer, clips: clips, to: store.destination) } // says why
            return
        }
        draftSent()
        withAnimation(Motion.content) { ui.draft = ""; ui.clips = []; ui.clipDepth = 0 }
        ui.sending += 1
        Task {
            let sent = await store.send(text, steer: steer, clips: clips, to: to)
            ui.sending -= 1
            // Not sent: the message and its selections come back to their chat. The island
            // shows it without taking the keyboard from where you are now.
            if !sent {
                bringBack(ChatDraft(text: text, clips: clips), to: to)
                if ui.mode != .expanded {
                    ui.sendFailed = true
                    peek(autoHide: false)
                }
            }
            // The open island stays on the chat you wrote to.
            if ui.mode != .expanded { store.focusLastOpened() }
        }
        // The island stays open: you see your message and the answer come in, and can write on.
        focusTextField()
    }

    private func retrySend() {
        expand()
        sendDraft(steer: lastSteer)
    }

    // MARK: - Clipping

    private var clipper: ClipController? {
        didSet {
            ui.selecting = clipper != nil
            store.holdsT3Opens = clipper != nil
        }
    }

    /// The scripted demo's clip mode (⌘P in the island now starts select mode): hide the
    /// island at once (so it is not in the frozen frame), clip, then come back. Without
    /// Screen Recording, show the permission buttons and start on its own once it is granted. Without Accessibility, clip anyway (hover picks whole windows) and
    /// offer that button afterwards.
    func startClipping() {
        guard clipper == nil else { return }
        guard Permission.screenRecording.isGranted else {
            clipWhenAllowed = true
            showMissingPermissions()
            return
        }
        clipWhenAllowed = false
        orderOutTask?.cancel()
        ui.mode = .hidden
        ui.pickerOpen = false
        panel.ignoresMouseEvents = true
        panel.orderOut(nil)
        clipper = ClipController.start(depth: ui.clipDepth) { [weak self] clips, depth in
            guard let self else { return }
            self.clipper = nil
            self.ui.clipDepth = depth
            self.ui.clips += clips
            self.expand()
            self.showMissingPermissions()
        }
    }

    /// Set by the app delegate: select mode ended by itself, and ⌃⌥ may still be down.
    var onSelectEnded: (() -> Void)?
    /// `--select-dry`, for checking select mode: ⏎ sends nothing.
    var selectSendsNothing = false { didSet { RouteLearning.dry = selectSendsNothing } }
    private let selectLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "dev.t3notch.app", category: "select")

    /// ⌃⌥ is held in any app, or no longer. While held, select mode shows what is under the
    /// pointer and the island stays as it is. A click opens a comment field, and ⏎ there sends
    /// the selection and the comment to the last opened session.
    func selectHold(_ held: Bool) {
        guard held else {
            clipper?.holdEnded()
            return
        }
        guard clipper == nil else { return }
        // The tour's Select step, with the island in view: the hold is the lesson.
        let inTour = ui.onboarding == .select && ui.mode == .expanded
        if inTour, !Onboarding.canSelect {
            onboardingSelectHeld(started: false)
            return
        }
        guard Permission.accessibility.isGranted else {
            expand()
            showMissingPermissions()
            return
        }
        store.focusLastOpened()
        // Routing asks a decision model for the chat, unless the draft that would get the
        // selection already holds one: the next selection goes with it.
        route?.cancel()
        route = inTour || !ui.clips.isEmpty || landingRoute != nil ? nil : store.routerSession()
        if route == nil {
            let why = inTour ? "tour" : !ui.clips.isEmpty ? "a selection waits in the draft"
                : landingRoute != nil ? "the last selection still lands" : store.routeUnavailable() ?? "one chat"
            Routing.log.notice("no routing for this select: \(why, privacy: .public)")
        }
        route?.warmUp()
        if let route, let last = store.targetThreadId {
            // The router's state shows on the comment card: where the selection goes, and the other chat.
            let stay = CardRoute.Chat(key: last, title: store.targetTitle ?? "Untitled")
            route.onState = { [weak self] state in
                guard let self else { return }
                let titles = { (key: String) in self.store.title(of: key) ?? "Untitled" }
                let card = CardRoute.from(state, lastOpened: stay, title: titles)
                Routing.log.notice("""
                    card \(card.map { $0.toModel ? "moved" : "suggested" } ?? "nothing", privacy: .public) \
                    chat=\(Router.short(card?.model.key), privacy: .public) \
                    open=\(self.clipper != nil, privacy: .public)
                    """)
                self.clipper?.showRoute(card)
            }
            route.onPrior = { [weak self] p in self?.clipper?.offerPrior(p) }
        }
        let islandHadKeys = panel.isKeyWindow
        var select = ClipController.Select(
            title: { [weak self] in self?.store.destinationTitle },
            target: { [weak self] in self?.store.destination },
            cycle: { [weak self] step in
                self?.store.cycleTarget(step)
                self?.route?.choose(self?.store.destination, how: "cycle") // a chat chosen by hand is not routed
            },
            store: store,
            choose: { [weak self] id in
                self?.route?.choose(id, how: "list")
                self?.store.focusedThreadId = id
            },
            onEnd: { [weak self] end in self?.selectEnded(end, islandHadKeys: islandHadKeys, inTour: inTour) })
        if inTour { select.onScroll = { [weak self] in self?.onboardingSelectScrolled() } }
        select.onPick = { [weak self] image, rect, comment, now in self?.picked(image, rect, comment, now: now) }
        select.onCapture = { [weak self] image, app, window, host, path, element, pickedBy, devContext, sourceFile, pickedText in
            guard let self else { return }
            // The app's bundle id, for the footprints (the chat that built or launched it).
            let bundle = app.flatMap { name in NSWorkspace.shared.runningApplications.first { $0.localizedName == name }?.bundleIdentifier }
            self.route?.capture(RouterCapture(image: image, app: app, window: window, host: host, path: path, element: element,
                                              pickedBy: pickedBy, shownChat: self.store.routeShownChat(app: app, window: window),
                                              devContext: devContext, sourceFile: sourceFile, bundleID: bundle,
                                              pickedText: pickedText))
        }
        // A swap on the card's chip is the user's choice: as a chat picked by hand.
        select.chooseRoute = { [weak self] id in
            self?.route?.choose(id, how: "tab")
            self?.store.focusedThreadId = id
        }
        select.noteChanged = { [weak self] text in self?.route?.noteChanged(text) }
        select.prior = { [weak self] in self?.route?.prior }
        select.routing = route != nil || SelectRouteCheck.kind != nil
        // `--select-route`: a forced answer for the card, with no key and no T3.
        if let forced = SelectRouteCheck.kind {
            SelectRouteCheck.arm(forced, select: &select, panel: self) { [weak self] r in self?.clipper?.showRoute(r) }
        }
        clipper = ClipController.startSelecting(select)
        if inTour { onboardingSelectHeld(started: clipper != nil) }
    }

    /// A short tap of ⌃⌥: select mode stays on with your hands free, until Esc, a sent
    /// comment or a second tap. Ignored while annotating or collecting picks so a quick
    /// modifier-assisted click cannot accidentally toggle latch.
    func selectTap() {
        if let clipper {
            if clipper.canUnlatchOnTap { clipper.unlatch() }
            return
        }
        selectHold(true)
        clipper?.latch()
    }

    /// The selection's routing, from the hold until ⏎.
    private var route: RouterSession?
    /// What routing found for the selection being sent, for the send log.
    private var sendTrace: (trace: RouteTrace, how: String)?
    /// The last selection sent at once, for the wrong-route shortcut.
    private(set) var lastSend: RouteLearning.Send?
    /// The wrong-route shortcut opened the chat list: a pick sends the note there.
    private var wrongRoutePending: (send: RouteLearning.Send, failure: URL?)?
    /// Hands the island's shortcuts to it while it is open (`IslandKeyTap`).
    let keyTap = IslandKeyTap()
    /// The open island is pinned and you went to another app: its keys are that app's.
    private var keysElsewhere = false
    /// What the `keys` log adds to the shortcut that is being handled (`loggedKey`).
    private var keyNote: String?
    private let wrongControl = WrongRouteControl()
    var wrongControlForCheck: WrongRouteControl { wrongControl }
    var pickerOpenForCheck: Bool { ui.pickerOpen }
    var clipperForCheck: ClipController? { clipper }
    /// A key as the island's key monitor gets it, for a check whose window cannot become key.
    func keyForCheck(_ event: NSEvent) -> Bool { loggedKey(event) }
    var notchRectForCheck: NSRect { geometry.notchRect }
    /// ⏎ was pressed and routing decides where the selection lands; the landing waits for it.
    private var landingRoute: Task<Void, Never>?
    /// Routing moved the selection away from this chat (the last opened one).
    private var routedFrom: String?
    /// A selection is sent now while the island is closed: the island stays closed, and the
    /// notch shows where it went once the send succeeded.
    private var sendsQuietly = false

    /// A pick: ⏎ or ⌘⏎ in the comment card, or the click when there is no card. With routing,
    /// the selection waits for the router's verdict (at most 1.5 s), and the island goes to
    /// the chat it names before the picture flies.
    private func picked(_ image: NSImage, _ rect: CGRect, _ comment: String, now: Bool) {
        guard let route, !route.manual else {
            // Chosen by hand: routing learns from the choice.
            if let route, let dest = store.destination { store.routeLanded(route.landed(at: dest, note: comment), at: dest) }
            sendTrace = route?.trace.map { ($0, route?.how ?? "chosen") }
            self.route = nil
            land(image, from: rect, now: now)
            return
        }
        self.route = nil
        let verdict = route.send(note: comment)
        let from = route.lastOpened
        landingRoute = Task { [weak self] in
            let to = await verdict.value
            guard let self else { return }
            self.store.routeLanded(route.landed(at: to ?? from), at: to ?? from)
            self.sendTrace = route.trace.map { ($0, route.how) }
            if let to, self.store.targetThreadId == from, self.store.isDestination(to) {
                self.routedFrom = from
                withAnimation(Motion.content) { self.store.focusedThreadId = to }
                self.showRouted(to)
            }
            self.land(image, from: rect, now: now)
        }
    }

    /// A selection was sent while the island was closed: the closed notch widens for about
    /// 2 s with its picture and the chat's name, in the accent colour when routing chose it.
    func showSent(_ image: NSImage, to key: String, routed: Bool, wrongRoute: Bool? = nil) {
        guard ui.mode == .hidden else { return } // opened meanwhile: the island shows the chat
        let notice = SentNotice(thumbnail: image, title: store.title(of: key) ?? "Chat", routed: routed,
                                newChat: ChatKey.isNewChat(key), wrongRoute: wrongRoute ?? (lastSend?.routed == true),
                                wrongKeys: Settings.wrongRouteKey?.label)
        // The closed island has no canvas on screen: show it, without taking clicks. The
        // notice comes after a layout pass, so it grows out of the notch.
        orderOutTask?.cancel()
        if !panel.isVisible { place(on: NotchGeometry.screenUnderMouse()) }
        panel.ignoresMouseEvents = true
        panel.orderFrontRegardless()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.ui.mode == .hidden else { return }
            self.ui.sentNotice = notice // OverlayView animates it in
            if notice.wrongRoute { self.showWrongControl() }
        }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            // While the pointer is on "Wrong?", the notice stays.
            while let self, self.wrongControl.hovering, self.ui.sentNotice?.id == notice.id {
                try? await Task.sleep(for: .milliseconds(300))
            }
            guard let self, self.ui.sentNotice?.id == notice.id else { return }
            self.wrongControl.hide()
            self.ui.sentNotice = nil
            // Once it has shrunk back into the notch, the canvas goes, as after a collapse.
            self.orderOutTask?.cancel()
            self.orderOutTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(Int(450 * Motion.pace)))
                guard let self, !Task.isCancelled, self.ui.mode == .hidden, self.ui.sentNotice == nil else { return }
                self.panel.orderOut(nil)
            }
        }
    }

    /// The sent notice's "Wrong?" control: a click marks the send as the wrong chat.
    private func showWrongControl() {
        wrongControl.onHover = { [weak self] on in self?.ui.sentNotice?.hover = on }
        wrongControl.onClick = { [weak self] in
            guard let self else { return }
            self.wrongControl.hide()
            self.ui.sentNotice = nil
            self.markWrongRoute()
        }
        wrongControl.show(over: WrongRouteControl.rect(notch: geometry.notchRect))
    }

    /// Routing chose the chat (not the user): the title shows the accent arrow for about 2 s.
    // MARK: Learning from sends

    /// A selection went out at once: the send log keeps it, so a wrong route can be marked.
    private func noteSend(_ draft: ChatDraft, to dest: String) {
        defer { sendTrace = nil }
        guard let (trace, how) = sendTrace, !selectSendsNothing else { return }
        let isNew = ChatKey.isNewChat(dest)
        let chat = isNew ? store.awaitingThreadId ?? dest : dest
        let titles = Dictionary(trace.chats.map { ($0.key, $0.title) }, uniquingKeysWith: { a, _ in a })
        lastSend = RouteLearning.logSend(trace, to: chat, title: store.title(of: chat) ?? titles[dest] ?? "Chat",
                                         messageId: isNew ? nil : store.lastSentMessageId, how: how,
                                         draft: draft, titles: titles)
    }

    /// The wrong-route shortcut (or `t3notch route wrong`): the last send is saved as a failure
    /// case, and the chat list opens on the model's next choice. A pick there sends the note
    /// to that chat and takes it back from the wrong one (`RouteCorrection`).
    func markWrongRoute() {
        guard let send = lastSend ?? RouteLearning.sends().first else { NSSound.beep(); return }
        let failure = RouteLearning.saveFailure(send, should: nil, why: nil, by: "shortcut")
        if ui.mode != .expanded { expand() }
        setPicker(true)
        wrongRoutePending = (send, failure)
        let rows = store.pickerRows(query: "")
        if let next = send.next?.key, let i = rows.firstIndex(where: { $0["key"].string == next }) {
            ui.picker.reset(to: i)
        }
    }

    /// `t3notch route wrong --should`: sends a logged note to `target`, a chat key, a thread id
    /// or `new:<project title>`. Returns what was done.
    func correctRoute(_ send: RouteLearning.Send, to target: String) async -> String {
        var dest = target
        if ChatKey.isNewChat(target), store.newChatProject(target) == nil {
            let title = String(target.dropFirst(ChatKey.newChatPrefix.count))
            guard let key = store.projects.first(where: { $0.value["title"].string?.caseInsensitiveCompare(title) == .orderedSame })?.key
            else { return "no project named \(title): the note was not sent again" }
            dest = ChatKey.newChat(project: key)
        } else if store.threads[dest] == nil, let key = store.threads.keys.first(where: { $0.hasSuffix("/" + target) }) {
            dest = key
        }
        guard store.isDestination(dest) else { return "no chat \(target) in T3: the note was not sent again" }
        guard dest != send.chat else { return "that is the chat it went to: nothing sent" }
        let out = await RouteCorrection.correct(send, to: dest, store: store)
        if lastSend?.id == send.id { lastSend = nil }
        return out.summary
    }

    private func correctRoute(_ pending: (send: RouteLearning.Send, failure: URL?), to dest: String) async {
        let send = pending.send
        guard dest != send.chat else { return }
        let out = await RouteCorrection.correct(send, to: dest, store: store)
        let expect = ChatKey.isNewChat(dest) ? "new:" + (store.title(of: dest) ?? "") : dest
        if let f = pending.failure { RouteLearning.setShould(f, expect) }
        RouteLearning.relabel(sentAt: send.at, to: expect)
        if lastSend?.id == send.id { lastSend = nil }
        if out.resent {
            withAnimation(Motion.content) { store.focusedThreadId = ChatKey.isNewChat(dest) ? store.awaitingThreadId ?? dest : dest }
        }
    }

    func showRouted(_ key: String) {
        withAnimation(Motion.snappy) { ui.routedTo = key }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, self.ui.routedTo == key else { return }
            withAnimation(Motion.content) { self.ui.routedTo = nil }
        }
    }

    private func selectEnded(_ end: ClipController.SelectEnd, islandHadKeys: Bool, inTour: Bool) {
        clipper = nil
        if case .send = end {} else {
            if route != nil { Routing.log.notice("select ended with no send: \(end.isRelease ? "released" : "cancelled", privacy: .public)") }
            route?.cancel(); route = nil
        }
        // The tour moves on after a click, and asks again after a hold without one.
        defer { if inTour { onboardingSelectEnded(clicked: !end.isRelease) } }
        switch end {
        case .released:
            return // the hold trigger knows: it reported the end, or gets the same key event
        case .cancelled:
            ui.landing = false
        case let .send(clips, comment, now, to):
            guard let first = clips.first else { onSelectEnded?(); return }
            let size = first.thumbnail.size
            selectLog.notice("""
                send count=\(clips.count, privacy: .public) \(Int(size.width), privacy: .public)x\(Int(size.height), privacy: .public) \
                app=\(first.context?.appName ?? "none", privacy: .public) \
                element=\(first.context?.element?.role ?? "none", privacy: .public) \
                page=\(first.context?.page != nil, privacy: .public) comment=\(comment.count, privacy: .public)
                """)
            // `--select-dry` keeps the picture(s), so a check can look at what was captured.
            if selectSendsNothing {
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent("t3notch-select-check")
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                for (i, clip) in clips.enumerated() {
                    let name = i == 0 ? "last.png" : "last-\(i + 1).png"
                    try? clip.png.write(to: dir.appendingPathComponent(name))
                }
            }
            // Sent now: all selections and their shared comment go to the chat as one message.
            if now, !selectSendsNothing, ui.onboarding != .select, let to, Store.clipPlan(clips) != nil {
                let waiting = landingRoute
                Task { [weak self] in
                    await waiting?.value
                    guard let self else { return }
                    self.landingRoute = nil
                    let dest = self.routedFrom != nil ? self.store.destination ?? to : to
                    let quiet = self.sendsQuietly
                    self.sendsQuietly = false
                    self.routedFrom = nil
                    self.ui.landing = false
                    // The model chose the chat: the agent there learns how to report a wrong route.
                    self.store.agentNote = ["model", "local"].contains(self.sendTrace?.how) ? RouteLearning.agentNote : nil
                    let sent = await self.store.send(comment, steer: Settings.enterSteers, clips: clips, to: dest)
                    self.store.agentNote = nil
                    if !sent {
                        self.keep(clips, comment)
                    } else {
                        self.noteSend(ChatDraft(text: comment, clips: clips), to: dest)
                        if quiet { self.showSent(first.thumbnail, to: dest, routed: self.ui.routedTo == dest) }
                    }
                }
                onSelectEnded?()
                return
            }
            // Added: the selection(s) are context for the chat's next message. Put the shared
            // comment on the last clip only so outgoing text serializes it once after the group.
            sendsQuietly = false
            var queued = clips
            let trimmed = comment.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, !queued.isEmpty { queued[queued.count - 1].comment = trimmed }
            let arrive = { [weak self] in
                guard let self else { return }
                self.landingRoute = nil
                let before = self.liveDraft
                withAnimation(Motion.snappy) { self.ui.landing = false; self.ui.clips.append(contentsOf: queued) }
                // Routing sent it away from the last opened chat: one click or ⌘Z sends it back.
                if let from = self.routedFrom, let dest = self.draftOwner, dest != from {
                    self.noteMove(origin: from, dest: dest, moved: ChatDraft(clips: queued), destBefore: before)
                }
                self.routedFrom = nil
                if self.ui.mode != .expanded { self.expand() } else { self.panel.makeKey(); self.focusTextField() }
                // Select mode hands the keyboard back to the app you were in, and that can land
                // after the island took it. The selection is in the island's field: ⏎ must send it.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    guard let self, self.clipper == nil, self.ui.mode == .expanded, !self.panel.isKeyWindow else { return }
                    self.panel.makeKey()
                    self.focusTextField()
                }
            }
            // The landing waits for routing's verdict; without routing it comes at once.
            if let waiting = landingRoute {
                Task { await waiting.value; arrive() }
            } else {
                arrive()
            }
            onSelectEnded?()
            return
        case let .kept(clips, comment, missing):
            var queued = clips
            let trimmed = comment.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, !queued.isEmpty { queued[queued.count - 1].comment = trimmed }
            ui.landing = false
            ui.clips.append(contentsOf: queued) // the mark beside the notch shows that they wait
            if let text = ClipController.SelectEnd.missingText(missing, of: missing + clips.count) { store.lastSendError = text }
            onSelectEnded?()
            return
        case let .unsent(clips, comment, missing):
            ui.landing = false
            keep(clips, comment)
            if let text = ClipController.SelectEnd.missingText(missing, of: missing + clips.count) { store.lastSendError = text }
            showMissingPermissions()
            return
        }
        // The comment field had the keyboard; the island gets it back if it had it before.
        if islandHadKeys, ui.mode == .expanded {
            panel.makeKey()
            focusTextField()
        }
        onSelectEnded?()
    }

    /// A click in select mode picked something. Its picture flies from where it is on screen
    /// into the notch, and the island opens on the chat it is for, so you see where it went.
    /// Sent now with the island closed, the island stays closed: the picture flies to its place
    /// in the notch's notice (`showSent`).
    private func land(_ image: NSImage, from rect: CGRect, now: Bool) {
        ui.landingSlot = nil
        sendsQuietly = now && ui.mode != .expanded && !selectSendsNothing && ui.onboarding != .select
            && store.destination != nil
        if !sendsQuietly {
            ui.landing = true
            if ui.mode != .expanded { expand() }
        } else if !panel.isVisible {
            place(on: NotchGeometry.screenUnderMouse()) // the flight ends at this screen's notch
        }
        let quiet = sendsQuietly
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let primary = NSScreen.screens.first?.frame.height else { return }
        let start = NSRect(x: rect.minX, y: primary - rect.maxY, width: rect.width, height: rect.height)
        let window = NSPanel(contentRect: start, styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.level = .screenSaver
        window.ignoresMouseEvents = true
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        window.isReleasedWhenClosed = false
        let view = NSImageView(image: image)
        view.imageScaling = .scaleAxesIndependently
        view.wantsLayer = true
        view.layer?.cornerRadius = 8
        view.layer?.cornerCurve = .continuous
        view.layer?.masksToBounds = true
        view.layer?.borderWidth = 1
        view.layer?.borderColor = NSColor.white.withAlphaComponent(0.25).cgColor
        window.contentView = view
        window.orderFrontRegardless()
        Task { [weak self] in
            // The island lays out the free place in its row of selections: wait for it, a
            // few frames at most. It reports where the place ends up, also while it opens.
            for _ in 0..<12 where !quiet && self?.ui.landingSlot == nil { try? await Task.sleep(for: .milliseconds(16)) }
            guard let self else { window.orderOut(nil); return }
            // It ends in that place, or just under the notch when the island has none. Sent
            // quietly, it ends where the notice shows its picture, left of the notch.
            var slot: NSRect
            if quiet {
                let notch = self.geometry.notchRect
                let size = SentNoticeView.thumbSize(notchHeight: notch.height)
                slot = NSRect(x: notch.minX - SentNoticeView.wing + SentNoticeView.thumbInset,
                              y: notch.midY - size.height / 2, width: size.width, height: size.height)
            } else if let s = self.ui.landingSlot {
                let frame = self.panel.frame
                slot = NSRect(x: frame.minX + s.minX, y: frame.maxY - s.maxY, width: s.width, height: s.height)
            } else {
                let notch = self.geometry.notchRect
                slot = NSRect(x: notch.midX - 32, y: notch.minY - 58, width: 64, height: 44)
            }
            let scale = min(slot.width / max(rect.width, 1), slot.height / max(rect.height, 1), 1)
            let size = CGSize(width: max(rect.width * scale, 12), height: max(rect.height * scale, 12))
            let end = NSRect(x: slot.midX - size.width / 2, y: slot.midY - size.height / 2,
                             width: size.width, height: size.height)
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.44
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.32, 0, 0.12, 1)
                window.animator().setFrame(end, display: true)
            }, completionHandler: nil)
            // It fades as it arrives, while the chip comes in under it.
            try? await Task.sleep(for: .milliseconds(340))
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.16
                window.animator().alphaValue = 0
            }, completionHandler: { MainActor.assumeIsolated { window.orderOut(nil) } })
        }
    }

    /// Puts selection(s) and their comment in the island and opens it, so nothing is lost.
    private func keep(_ clips: [Clip], _ comment: String) {
        if !clips.isEmpty { ui.clips.append(contentsOf: clips) }
        if !comment.isEmpty { ui.draft = ui.draft.isEmpty ? comment : ui.draft + "\n" + comment }
        expand()
    }

    // MARK: - Permissions

    private var clipWhenAllowed = false
    private var permissionTimer: Timer?
    private let permissionGuide = PermissionGuide()

    /// Walks through granting `first` and any other missing permission.
    func grantPermissions(startingWith first: Permission) { permissionGuide.start(first) }

    /// Shows a button per missing permission and watches for grants while any are missing.
    private func showMissingPermissions() {
        withAnimation(Motion.content) { ui.missingPermissions = Permission.missing }
        guard !ui.missingPermissions.isEmpty, permissionTimer == nil else { return }
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkPermissions() }
        }
    }

    private func checkPermissions() {
        if ui.missingPermissions.contains(.screenRecording) {
            Task { await Permission.confirmScreenRecordingLive() }
        }
        let missing = Permission.missing
        if missing != ui.missingPermissions {
            withAnimation(Motion.content) { ui.missingPermissions = missing }
        }
        if Permission.screenRecording.isGranted, clipWhenAllowed {
            clipWhenAllowed = false
            if ui.mode == .expanded { startClipping() }
        }
        if missing.isEmpty {
            permissionTimer?.invalidate()
            permissionTimer = nil
        }
    }

    /// Picks the highlighted chat in the open list (what ⏎ does there).
    func pickHighlighted() {
        let rows = store.pickerRows(ui.picker)
        guard rows.indices.contains(ui.picker.index) else { return }
        if let pending = wrongRoutePending, let dest = rows[ui.picker.index]["key"].string {
            setPicker(false)
            Task { await correctRoute(pending, to: dest) }
            return
        }
        withAnimation(Motion.content) {
            store.focusedThreadId = rows[ui.picker.index]["key"].string.map(store.chatToOpen)
            ui.pickerOpen = false
            ui.picker.query = ""
        }
        focusTextField()
    }

    /// ⌘N, as T3's `chat.new`: the list shows the projects, likeliest first and highlighted
    /// (`NewChatRouting`), so ⏎ starts the new chat where it most likely belongs. The list always
    /// opens, also with one project or none: with none it says why in one line
    /// (`Store.newChatEmptyReason`) and fills in as the projects load.
    func showNewChatPicker() {
        let count = store.newChatProjects.count
        keyNote = count == 0 ? "no projects: " + store.newChatEmptyReason(query: "") : "\(count) projects"
        if ui.pickerOpen && ui.picker.projects { keyNote = "the projects already show"; return }
        let fromList = ui.pickerOpen
        ui.composer.close()
        withAnimation(Motion.content) {
            ui.pickerOpen = true
            ui.picker.showProjects(fromList: fromList)
            newChatRouting.start(store: store, picker: ui.picker, draft: ui.draft, clips: ui.clips, frontApp: previousApp)
        }
        focusTextField()
    }

    /// Esc in the list: from the projects back to the chats when they came from there, else
    /// the list closes.
    private func closePickerLevel() {
        if ui.picker.projects && ui.picker.projectsFromList { backToChats() } else { setPicker(false) }
    }

    private func backToChats() {
        withAnimation(Motion.content) { ui.picker.reset(on: store) }
    }

    func setPicker(_ open: Bool) {
        if open { ui.composer.close() } else { wrongRoutePending = nil }
        withAnimation(Motion.content) {
            ui.pickerOpen = open
            // Start on the focused chat, so ⏎ keeps it.
            ui.picker.clearPrior()
            ui.picker.reset(on: store)
        }
        if open { store.offerFrontPrior(to: ui.picker, frontApp: previousApp) }
        focusTextField()
    }
}

extension NSView {
    /// Every visible text field inside this view that can be typed in.
    var editableTexts: [NSView] {
        subviews.flatMap { sub -> [NSView] in
            if let tf = sub as? NSTextField, tf.isEditable, !tf.isHidden { return [tf] }
            if let tv = sub as? NSTextView, tv.isEditable, !tv.isHidden { return [tv] }
            return sub.editableTexts
        }
    }

    /// The first visible text field inside this view that can be typed in.
    var firstEditableText: NSView? {
        for sub in subviews {
            if let tf = sub as? NSTextField, tf.isEditable, !tf.isHidden { return tf }
            if let tv = sub as? NSTextView, tv.isEditable, !tv.isHidden { return tv }
            if let found = sub.firstEditableText { return found }
        }
        return nil
    }
}

