import NotchSelection
import AppKit
import ApplicationServices
import SwiftUI

// MARK: - Interface

/// How a pick's frame was found. It goes to the agent with the selection.
enum PickSource: String, Sendable {
    /// An element of the accessibility tree.
    case ax
    /// A page element, from the browser extension.
    case dom
    /// Text selected in the app in front, or words dragged over in select mode.
    case text
    /// A rectangle the user dragged.
    case region
    /// A window or a whole screen, from the window server.
    case window
    /// A part of the screen's picture (its edges and flat areas), where no element was found.
    case vision
    /// Text read from the screen's picture (a word, a line, a paragraph, a pill around it),
    /// where no element holds it.
    case ocr
}

/// What the picker has picked: where it is, what it is called, and how it was found.
struct Pick: Equatable {
    /// Global points, top-left origin.
    var frame: CGRect
    /// A short "role · name", when the source knows one.
    var label: String?
    var source: PickSource
}

/// The text Vision read off a pick's picture, handed across threads once (`PickFacts.pickedText`).
private final class SeenText: @unchecked Sendable { var text: String? }

/// What routing may know about a pick before its call. The model gets no page text beyond a
/// label; the selected text (`pickedText`) stays on this Mac.
struct PickFacts: Sendable {
    var app: String?
    var window: String?
    var host: String?
    var path: String?
    var element: String?
    /// Optional `T3DevContext v1` emitted by a dev-instrumented page.
    var devContext: DevContext?
    /// Raw source file path (`file:line:col`) from framework dev hooks, if present.
    var sourceFile: String?
    /// The selected text, read on this Mac: the page element's text from the extension, else
    /// Vision on the picture. For content origin (`RouteOrigin`) only: never sent.
    var pickedText: String?
    /// How the pick was made (`PickSource`'s raw value).
    var pickedBy: String?
    /// How long the page address took to read; nil when it was not read.
    var read: Duration?
}

/// Picks a part of the screen: the element at a point, its parents and children, a dragged
/// region or selected text, and the picture of it. This is the only way into picking: the
/// sources (window server, Accessibility, the browser extension) and their order, timeouts and
/// fallbacks are inside, and callers read only `current`, `frame` and the pictures.
///
/// The mode that drives it calls `begin` when it starts and `end` when it stops, `point(at:)`
/// as the pointer moves, `move` and `sibling` for the level keys and `scroll` for the wheel.
/// Results come off the main thread; a result that a newer action replaced is dropped.
///
/// Rects are global and top-left-origin (CoreGraphics and Accessibility space) throughout.
@Observable
@MainActor
final class ScreenPicker {
    // MARK: Saved picks

    /// A saved pick: what was picked and the screens captured for it, independent of what the
    /// pointer hovers next.
    struct PickSnapshot {
        let id: UUID
        var selection: PickSelection
        var frozen: [FrozenScreen] = []
        var frozenWindows: [CGWindowID: CGRect] = [:]
        /// Its capture ended. `frozen` holds what came, which can be no picture.
        var captured = false

        var frame: CGRect? { selection.frame }
    }

    /// Saves the current selection, or the box `rect` in its place, so hovering or adding
    /// another item leaves it intact.
    func snapshot(id: UUID = UUID(), region rect: CGRect? = nil) -> PickSnapshot? {
        var selection = picked
        if let rect { selection.choose(region: rect) } else if selection.textRun != nil { selection.region = nil }
        guard selection.frame != nil else { return nil }
        guard isFrozen else { return PickSnapshot(id: id, selection: selection) }
        return PickSnapshot(id: id, selection: selection, frozen: frozen, frozenWindows: frozenWindows, captured: true)
    }

    /// Makes a saved pick the active selection again (for scrolling or keyboard hierarchy steps
    /// after picking).
    func restore(_ snap: PickSnapshot) {
        picked = snap.selection
        if !snap.frozen.isEmpty, !isFrozen {
            frozen = snap.frozen
            frozenWindows = snap.frozenWindows
        }
    }

    /// Looks up the window under `rect`'s centre without changing the live hover chain,
    /// for a dragged box added while collecting.
    func probeWindow(for rect: CGRect, accept: @escaping @MainActor () -> Bool, then: @escaping @MainActor (ElementChain) -> Void) {
        OwnPointerWindows.update()
        queue.probe(at: CGPoint(x: rect.midX, y: rect.midY)) { result in
            guard accept() else { return }
            then(result)
        }
    }

    /// Captures the screens for one saved pick and returns the shots and window frames. Also
    /// updates `frozen` on a live screen so single-pick helpers stay in sync.
    func captureForPick(around rect: CGRect?) async -> (frozen: [FrozenScreen], windows: [CGWindowID: CGRect]) {
        if isFrozen { return (frozen, frozenWindows) }
        let windows = ScreenSpace.windowFrames()
        let shots: [FrozenScreen]
        if let capturesForCheck { shots = await capturesForCheck(rect) } else {
            shots = await ScreenCapture.screens(await shareable?.value, island: Self.islandInPicture(rect))
        }
        if !shots.isEmpty {
            frozen = shots
            frozenWindows = windows
        }
        return (shots, windows)
    }

    /// A check's screens in place of a real capture: slow, or with no picture.
    @ObservationIgnored var capturesForCheck: ((CGRect?) async -> [FrozenScreen])?

    // MARK: Pictures and context

    /// Crops `snap` out of its own captured screens, as a clip. Nil when its capture gave no
    /// picture: the picker's screens can be another pick's.
    func clip(of snap: PickSnapshot) -> Clip? { snap.frame.flatMap { clip(of: $0, in: snap.frozen) } }

    /// The picture of `rect` from the frozen screens, as a clip (clip mode).
    func clip(of rect: CGRect) -> Clip? { clip(of: rect, in: frozen) }

    private func clip(of rect: CGRect, in shots: [FrozenScreen]) -> Clip? {
        guard let (cropped, r) = cropped(rect, in: shots),
              let png = NSBitmapImageRep(cgImage: cropped).representation(using: .png, properties: [:]),
              png.count <= 10 * 1024 * 1024 else { return nil }
        let thumb = NSImage(cgImage: cropped, size: NSSize(width: r.width, height: r.height))
        return Clip(png: png, thumbnail: thumb)
    }

    /// Reads what the agent should know about a saved pick (app, window, element, the window's
    /// picture) off the main thread. False when there is nothing to read: then `done` never comes.
    func context(of snap: PickSnapshot, _ done: @escaping @MainActor (PickContext) -> Void) -> Bool {
        snap.frame.map { context(of: $0, in: snap, done) } ?? false
    }

    /// The same for the part at `rect` of the frozen screens (clip mode).
    func context(of rect: CGRect, _ done: @escaping @MainActor (PickContext) -> Void) -> Bool {
        context(of: rect, in: PickSnapshot(id: UUID(), selection: picked, frozen: frozen, frozenWindows: frozenWindows), done)
    }

    private func context(of rect: CGRect, in snap: PickSnapshot, _ done: @escaping @MainActor (PickContext) -> Void) -> Bool {
        let s = snap.selection
        // Selected text and dragged words have their own window; else the window under the pointer.
        let words = s.textRun.flatMap { $0.bounds.isSame(as: rect) ? $0 : nil }
        let p = (words != nil ? s.dragChain : nil)
            ?? s.preset.flatMap { $0.frames.first?.isSame(as: rect) == true ? $0 : nil } ?? s.probe
        // A dragged rectangle or a stale probe: use the window under the rectangle's centre.
        let inWindow = !p.window.isNull && p.window.contains(CGPoint(x: rect.midX, y: rect.midY))
        guard inWindow, p.pid != 0 else { return false }
        // The window must be where it was when the screens froze, or its frame would crop
        // other pixels out of the frozen image.
        if let id = p.windowID {
            guard let then = snap.frozenWindows[id], then.isSame(as: p.window) else { return false }
        }
        // A page element: read the accessibility path to the web area, then ask the extension.
        let node = p.frames.first?.isSame(as: rect) == true ? p.dom(at: 0) : s.level(at: rect)?.dom
        let element = words.map { $0.fromPicture ? nil : p.elements.first ?? nil }?.map(AXRef.init)
            ?? (node != nil ? p.webAreaElement.map(AXRef.init)
            : (p.frames.first?.isSame(as: rect) == true ? p.elements.first ?? nil : s.level(at: rect)?.element).map(AXRef.init))
        // The screen with the pick, so the window image always shows it (a window that spans
        // screens is cut to this one).
        let shot = Self.shot(of: rect, in: snap.frozen)
        let shotImage = shot.flatMap { $0.image.map(SendableImage.init) }, shotRect = shot?.rect ?? .null
        let pickedBy = s.source(of: rect)
        let text = words?.text ?? s.level(at: rect)?.text
        queue.run({
            // A pick on the island reads T3 Notch's own elements: on the main thread (`OwnAccessibility`).
            var ctx = OwnAccessibility.run(pid: p.pid) {
                PickReader.read(pid: p.pid, windowID: p.windowID, windowFrame: p.window, clipFrame: rect,
                                element: element?.element, subtree: node == nil,
                                screenshot: shotImage?.image, screenshotRect: shotRect)
            }
            ctx.pickedBy = pickedBy.rawValue
            ctx.pickedText = text.map { PickContext.clip($0, 4000) }
            if let node, let d = BrowserBridge.shared.describe(node) { ctx.applyPage(d) }
            return ctx
        }, done)
        return true
    }

    /// A saved pick's picture and what routing may know of it. The page's address is read off the
    /// main thread: the app may not answer. `quick` answers at once, without the address.
    /// Nothing comes when there is no pick or no picture.
    func facts(of snap: PickSnapshot, quick: Bool, _ done: @escaping @MainActor (CGImage, PickFacts) -> Void) {
        guard let rect = snap.frame, let image = cropped(rect, in: snap.frozen)?.0 else { return }
        let p = snap.selection.probe
        let inWindow = p.pid != 0 && !p.window.isNull && p.window.contains(CGPoint(x: rect.midX, y: rect.midY))
        let base = PickFacts(app: inWindow ? NSRunningApplication(processIdentifier: p.pid)?.localizedName : nil,
                             window: inWindow ? PickReader.windowTitle(p.windowID) : nil,
                             pickedBy: snap.selection.source(of: rect).rawValue)
        if quick {
            done(image, base)
            return
        }
        let web = inWindow ? p.webAreaElement.map(AXRef.init) : nil
        let pageHost = inWindow ? p.pageHost : nil
        let picture = SendableImage(image)
        // For routing: the page element's label, nearest components and source file (no page text).
        let node = inWindow ? snap.selection.level(at: rect)?.dom : nil
        let label = inWindow ? snap.selection.level(at: rect)?.label : nil
        // The selected text, for content origin: Vision on the picture (this Mac only, 50 to 100 ms
        // on a note-sized selection), beside the address read. The page's own text wins when the
        // extension gives it.
        let seen = SeenText()
        let ocr = DispatchGroup()
        // A picture of more than 4 megapixels is a window or more, not one piece of text.
        if image.width * image.height <= 4_000_000 {
            DispatchQueue.global(qos: .userInitiated).async(group: ocr) { seen.text = ScreenText.text(in: picture.image) }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let reading = ContinuousClock.now
            let url = web.flatMap { ref -> URL? in
                AXUIElementSetMessagingTimeout(ref.element, 0.2)
                return OwnAccessibility.run(pid: p.pid) { PickReader.urlValue(ref.element, kAXURLAttribute) }.flatMap(URL.init(string:))
            }
            let page = node.flatMap { BrowserBridge.shared.describe($0) }
            let pageURL = url ?? (page?["url"] as? String).flatMap(URL.init(string:))
            var facts = base
            facts.host = pageHost ?? pageURL.flatMap { u in u.host.map { h in u.port.map { "\(h):\($0)" } ?? h } }
            facts.read = ContinuousClock.now - reading
            facts.path = RouteSignals.path(of: pageURL)
            facts.element = RouteSignals.excerpt(label: RouteSignals.pageLabel(page) ?? label,
                                                 components: page?["components"] as? [String] ?? [],
                                                 source: page?["source"] as? String)
            facts.devContext = DevContext.parse(page?["devContext"])
            facts.sourceFile = page?["source"] as? String
            let own = (page?["text"] as? String).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
            facts.pickedText = own ?? (ocr.wait(timeout: .now() + 0.3) == .success ? seen.text : nil)
            let answer = facts
            DispatchQueue.main.async { MainActor.assumeIsolated { done(picture.image, answer) } }
        }
    }

    /// Clears a dragged region or dragged text so hover probing can resume cleanly.
    func clearRegion() { change { $0.clearRegion() } }

    /// Clears the current hover chain and region when transitioning from commenting back into
    /// collecting so a fast click cannot accidentally match the stale previous pick.
    func clearHover() {
        cancelPending()
        picked = PickSelection()
    }

    // MARK: Reading

    /// What is picked now. A saved pick keeps its own copy (`PickSnapshot`).
    private(set) var picked = PickSelection()

    /// Changes the pick. The views draw again only when something in it is different.
    private func change(_ edit: (inout PickSelection) -> Void) {
        var next = picked
        edit(&next)
        if next != picked { picked = next }
    }

    /// What is picked now, nil before the first answer.
    var current: Pick? { selection.map { Pick(frame: $0, label: label, source: picked.source(of: $0)) } }

    /// The frame picked now: words dragged over, a dragged region, selected text, or the
    /// element at the level shown.
    var selection: CGRect? { picked.frame }

    /// A short "role · name" label for the pick. None for a dragged region.
    var label: String? { picked.label }

    /// Every level under the pointer, smallest first: what a scroll moves through.
    var levels: [Pick] { picked.levels.map { Pick(frame: $0.frame, label: $0.label, source: $0.source) } }

    /// A dragged region or dragged words are the pick: they have no levels.
    var hasRegion: Bool { picked.hasRegion }
    var region: CGRect? { picked.region }
    /// The words a drag over text selects (while it goes on, and as the pick after it).
    var textRun: TextRun? { picked.textRun }

    /// The pick's line boxes when it is a unit that wraps over lines (a link, a mention): the
    /// overlay outlines these in place of the frame. Words dragged over are a `textRun`.
    var lines: [CGRect]? { picked.outlines }

    /// The screens froze when picking began: picks are cut from that picture.
    private(set) var isFrozen = false

    /// Every screen's frame. The level above a window is the screen it is on.
    var screens: [CGRect] = []

    /// The level you want: how many steps up the chain. It is kept as you move between
    /// elements and can be past the end of a short chain.
    var depth: Int {
        get { picked.depth }
        set { change { $0.depth = newValue } }
    }

    /// The frozen picture of one screen, once it is captured.
    func image(for screen: CGRect) -> CGImage? {
        frozen.first { $0.rect == screen }?.image
    }

    /// The newest picture of one screen: the frozen one, else the one taken when select mode
    /// began (picks are read from it). A text pick draws its glyphs again from it.
    func picture(for screen: CGRect) -> CGImage? {
        image(for: screen) ?? startShots.first { $0.rect == screen }?.image
    }
    @ObservationIgnored private var startShots: [FrozenScreen] = []

    // MARK: Starting and ending

    /// Select mode starts: asks for the screen content ahead of the click, freezes the screens
    /// when `freeze` is on, and reads the text selected in the app in front. `accept` says
    /// whether a late result is still wanted; `textFound` comes when selected text was found.
    func begin(freeze: Bool, accept: @escaping @MainActor () -> Bool, textFound: @escaping @MainActor () -> Void) {
        let canCapture = Permission.screenRecording.isGranted
        if canCapture { shareable = Task { await ScreenCapture.content() } }
        if canCapture {
            // The picture at the start: where no element is found, parts of it are picked, and
            // with `freeze` the screens show it. Every window of T3 Notch but the overlays is in
            // it (the island, the status dot), so none of them vanishes under a frozen screen.
            let windows = ScreenSpace.windowFrames()
            Task { [weak self, shareable, queue] in
                let shots = await ScreenCapture.screens(await shareable?.value, island: true)
                guard let self, accept(), !shots.isEmpty else { return }
                queue.run({ queue.image.use(shots) }) { _ in }
                self.startShots = shots
                guard freeze else { return }
                self.frozenWindows = windows
                withAnimation(Motion.hold) {
                    self.frozen = shots
                    self.isFrozen = true
                }
            }
        }
        // Text selected in the app in front is the pick while the pointer is on it. Read off
        // the main thread: the app may not answer.
        queue.run({ AXSource.selectionNow() }) { [weak self] found in
            guard let self, let found, accept() else { return }
            self.textSelection = found
            textFound()
        }
    }

    /// Clip mode starts: every screen is captured as it is, and picks are cut from that.
    func beginFrozen() async {
        frozenWindows = ScreenSpace.windowFrames()
        frozen = await ScreenCapture.everything()
        queue.run({ [queue, frozen] in queue.image.use(frozen) }) { _ in }
    }

    /// Windows drawn over the screen while picking (the overlays): never picked, never in a
    /// picture. Every other window of T3 Notch is picked as any app's.
    func hide(_ overlays: [NSWindow]) {
        OwnOverlays.ids.formUnion(overlays.map { CGWindowID($0.windowNumber) })
    }

    /// The overlays are off the screen.
    func forget(_ overlays: [NSWindow]) {
        OwnOverlays.ids.subtract(overlays.map { CGWindowID($0.windowNumber) })
    }

    /// Picking ends.
    func end() {
        startShots = []
        shareable?.cancel()
        cancelPending()
        lastPoint = nil // no more asking again while a tree builds
        queue.run({ [queue] in
            queue.ax.restoreTrees()
            queue.image.use([])
        }) { _ in }
    }

    /// Drops every result still on its way.
    func cancelPending() { generation += 1 }

    // MARK: The pointer

    /// The pointer is at `p`: selected text is the pick while the pointer is on it.
    func track(_ p: CGPoint) {
        let text = textSelection.flatMap { $0.frames.first?.insetBy(dx: -6, dy: -6).contains(p) == true ? $0 : nil }
        change { $0.preset = text }
    }

    /// Picks what is under `p`, when `accept` still says yes as the answer comes. `changed`
    /// says whether the pick is another element now.
    func point(at p: CGPoint, accept: @escaping @MainActor () -> Bool, changed: @escaping @MainActor (Bool) -> Void) {
        lastPoint = p
        if dragStart == nil { change { $0.textRun = nil } } // the pointer moves on from words it dragged over
        OwnPointerWindows.update()
        queue.probe(at: p, hover: true) { [weak self] result in
            guard let self, accept() else { return }
            let before = self.selection
            self.setChain(result)
            changed(self.selection.map { now in before.map { !$0.isSame(as: now) } ?? true } ?? false)
            // The app builds its element tree now (up to about 1 s), or the screen's text is
            // still being read (about 0.2 s): a still pointer gets the finer pick as it comes.
            if result.treeBuilding || result.textPending {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    guard let self, let last = self.lastPoint, accept() else { return }
                    self.point(at: last, accept: accept, changed: changed)
                }
            }
        }
    }

    /// Picks what is under `p` for a click that came before any answer. `then` comes after.
    func pickNow(at p: CGPoint, accept: @escaping @MainActor () -> Bool, then: @escaping @MainActor () -> Void) {
        OwnPointerWindows.update()
        queue.probe(at: p) { [weak self] result in
            guard let self, accept() else { return }
            self.setChain(result)
            then()
        }
    }

    /// A new pick at `p` after the click: the region and selected text go, and the level starts
    /// again. Nothing changes when nothing is there.
    func repick(at p: CGPoint, accept: @escaping @MainActor () -> Bool, then: @escaping @MainActor () -> Void) {
        cancelPending()
        let g = generation
        OwnPointerWindows.update()
        queue.probe(at: p) { [weak self] result in
            guard let self, self.generation == g, accept(), !result.frames.isEmpty else { return }
            self.textSelection = nil
            self.change { $0.clearRegion(); $0.resetLevel() }
            self.setChain(result)
            then()
        }
    }

    /// A dragged rectangle is the pick. Its window is looked up for the agent's context.
    func select(region rect: CGRect, accept: @escaping @MainActor () -> Bool) {
        guard rect.width >= 4, rect.height >= 4 else { return }
        cancelPending()
        let g = generation
        change { $0.choose(region: rect) }
        OwnPointerWindows.update()
        queue.probe(at: CGPoint(x: rect.midX, y: rect.midY)) { [weak self] result in
            guard let self, self.generation == g, accept() else { return }
            self.setChain(result)
        }
    }

    // MARK: Dragging over text

    /// A drag goes from `start` to `q`. When text is under `start`, the drag selects its words
    /// (`textRun`, and `dragsText` is true); else it stays a rectangle (`dragsText` false).
    /// Nil until the first answer.
    private(set) var dragsText: Bool?

    func drag(from start: CGPoint, to q: CGPoint) {
        if dragStart != start {
            dragStart = start
            dragsText = nil
            change { $0.textRun = nil }
            cancelPending()
            let g = generation
            dragNext = q
            dragBusy = true
            dragFlow = nil
            queue.run({ [queue] in queue.beginTextDrag(at: start) }) { [weak self] begun in
                guard let self, self.generation == g, self.dragStart == start else { return }
                self.change { $0.dragChain = begun?.chain }
                self.dragFlow = begun?.flow
                self.dragsText = begun != nil
                self.dragBusy = false
                self.extendDrag()
            }
            return
        }
        dragNext = q
        extendDrag()
    }

    /// The text flow under the drag's start (`DragSwitch`), once known; it grows as more of
    /// the screen's text is read. Nil off text.
    private(set) var dragFlow: TextFlow?

    /// The drag ended. The words stay the pick when it went over text; else nothing is kept.
    func endDrag() {
        dragStart = nil
        dragNext = nil
        dragFlow = nil
        if dragsText != true { change { $0.textRun = nil } }
        queue.run({ [queue] in queue.textDrag.end() }) { _ in }
    }

    /// One answer at a time; the newest point waits.
    private func extendDrag() {
        guard dragsText == true, !dragBusy, let q = dragNext else { return }
        dragNext = nil
        dragBusy = true
        let start = dragStart
        queue.run({ [queue] in (queue.textDrag.extend(to: q), queue.textDrag.flow) }) { [weak self] answer in
            guard let self else { return }
            self.dragBusy = false
            guard self.dragStart == start || start == nil else { return }
            if let run = answer.0 { self.change { $0.textRun = run } }
            if let flow = answer.1, self.dragStart != nil { self.dragFlow = flow }
            self.extendDrag()
        }
    }

    nonisolated static func excerpt(_ s: String) -> String {
        let flat = s.split(whereSeparator: \.isNewline).joined(separator: " ")
        return flat.count > 40 ? "“" + flat.prefix(39) + "…”" : "“" + flat + "”"
    }

    // MARK: Levels

    /// A level key: one level out (+1) or in (−1). From selected text, it first goes to the
    /// element that holds the text. `onNavigate` comes as the move starts.
    func move(_ n: Int, onNavigate: () -> Void) {
        guard !hasRegion else { return }
        if leaveText(onNavigate) { return }
        onNavigate()
        cancelPending()
        step(n)
    }

    /// The previous (−1) or next (+1) sibling of the pick. `onNavigate` comes when there is a
    /// sibling to look for.
    func sibling(_ direction: Int, onNavigate: () -> Void) {
        guard !hasRegion else { return }
        if leaveText(onNavigate) { return }
        guard let h = selection else { return }
        let base = picked.probe, level = picked.level(at: h)
        if let node = level?.dom {
            onNavigate()
            cancelPending()
            let g = generation
            queue.run({ [page = queue.page] in page.sibling(of: node, direction: direction, base: base) }) { [weak self] result in
                self?.arrive(result, generation: g, direction: direction)
            }
            return
        }
        guard let element = level?.element.map(AXRef.init) else { return }
        onNavigate()
        cancelPending()
        let g = generation
        queue.run({ [ax = queue.ax] in
            ax.siblingChain(of: element.element, direction: direction, pid: base.pid, windowID: base.windowID, window: base.window)
        }) { [weak self] result in
            self?.arrive(result, generation: g, direction: direction)
        }
    }

    /// The wheel. A mouse wheel moves one level per tick. A trackpad moves one level after
    /// 16pt of travel and then one per 40pt, so a short swipe always counts and a long one
    /// does not skip levels. Its momentum is ignored. From selected text, it first goes to the
    /// element that holds the text (and calls `onNavigate`).
    func scroll(_ e: NSEvent, onNavigate: () -> Void) {
        if picked.preset != nil { _ = leaveText(onNavigate); return }
        guard e.hasPreciseScrollingDeltas else {
            if e.scrollingDeltaY != 0 { step(e.scrollingDeltaY > 0 ? 1 : -1) }
            return
        }
        guard e.momentumPhase.isEmpty else { return }
        if e.phase == .began {
            scrollAccumulator = 0
            scrollThreshold = 16
        }
        let delta = e.scrollingDeltaY
        guard delta != 0 else { return }
        // A turn starts from zero: travel the other way must not cancel it. Devices that
        // send no phases never get the reset above.
        if (delta > 0) != (scrollAccumulator > 0) { scrollAccumulator = 0 }
        scrollAccumulator += delta
        guard abs(scrollAccumulator) >= scrollThreshold else { return }
        step(scrollAccumulator > 0 ? 1 : -1)
        scrollAccumulator = 0
        scrollThreshold = 40
    }

    /// Moves one level up (+1) or down (−1) from the level shown (`PickSelection.step`).
    func step(_ step: Int) {
        guard step != 0, !picked.levels.isEmpty else { return }
        var shown: Int?
        change { shown = $0.step(step) }
        if let shown { haptics.step(depth: shown) } else { haptics.limit(step > 0 ? .top : .bottom) }
    }

    /// Starts again at the element you most likely mean, as before any scroll.
    func resetLevel() { change { $0.resetLevel() } }

    /// A scripted chain of frames (the demo), as if found under the pointer.
    func setFrames(_ frames: [CGRect]) {
        setChain(ElementChain(frames: frames, elements: frames.map { _ in nil }))
    }

    // MARK: - Inside

    private var frozen: [FrozenScreen] = []
    @ObservationIgnored private var frozenWindows: [CGWindowID: CGRect] = [:]
    @ObservationIgnored private var shareable: Task<ScreenCapture.Content?, Never>?
    /// The last point the pointer asked about.
    @ObservationIgnored private var lastPoint: CGPoint?
    /// Text selected in the app in front.
    @ObservationIgnored private var textSelection: ElementChain?
    /// The drag over text: where it started, the newest point not yet asked about and whether an
    /// answer is on its way.
    @ObservationIgnored private var dragStart: CGPoint?
    @ObservationIgnored private var dragNext: CGPoint?
    @ObservationIgnored private var dragBusy = false
    /// Bumped by every action that replaces a result still on its way.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var scrollAccumulator: CGFloat = 0
    @ObservationIgnored private var scrollThreshold: CGFloat = 40
    @ObservationIgnored private let haptics = ClipHaptics()
    @ObservationIgnored private let queue = ProbeQueue()

    private func setChain(_ result: ElementChain) { change { $0.take(result, screens: screens) } }

    /// Called after an asynchronous sibling navigation updates the chain.
    @ObservationIgnored var onArrive: (() -> Void)?

    /// A navigation's answer: the new chain, anchored at its first frame. No answer means no
    /// sibling that way.
    private func arrive(_ result: ElementChain?, generation g: Int, direction: Int? = nil) {
        guard generation == g else { return }
        guard let result, let first = result.frames.first else {
            if let direction { haptics.limit(direction > 0 ? .last : .first) }
            return
        }
        change {
            $0.take(result, screens: screens)
            $0.show(first)
        }
        onArrive?()
    }

    /// From selected text, navigation first goes to the element that holds the text, with
    /// its chain. True when it did that. Selected text no longer shows after any navigation.
    private func leaveText(_ onNavigate: () -> Void) -> Bool {
        guard let preset = picked.preset, let element = (preset.elements.first ?? nil).map(AXRef.init) else {
            change { $0.preset = nil }
            textSelection = nil
            return false
        }
        onNavigate()
        cancelPending()
        let g = generation
        change { $0.preset = nil }
        textSelection = nil
        queue.run({ [ax = queue.ax] in
            AXUIElementSetMessagingTimeout(element.element, 0.08)
            return ax.chain(from: element.element, pid: preset.pid, windowID: preset.windowID, window: preset.window)
        }) { [weak self] result in
            self?.arrive(result, generation: g)
        }
        return true
    }

    /// The screen with most of `rect` in it.
    private static func shot(of rect: CGRect, in shots: [FrozenScreen]) -> FrozenScreen? {
        shots.max { $0.rect.shared(with: rect) < $1.rect.shared(with: rect) }
    }

    private func cropped(_ rect: CGRect, in shots: [FrozenScreen]) -> (CGImage, CGRect)? {
        guard let f = Self.shot(of: rect, in: shots),
              let image = f.image else { return nil }
        let r = rect.intersection(f.rect)
        guard !r.isNull, r.width >= 2, r.height >= 2 else { return nil }
        let scale = CGFloat(image.width) / f.rect.width
        let px = CGRect(x: (r.minX - f.rect.minX) * scale, y: (r.minY - f.rect.minY) * scale,
                        width: r.width * scale, height: r.height * scale).integral
        return image.cropping(to: px).map { ($0, r) }
    }

    /// The island is in the picture when the pick touches it, by a click in it or a drag over
    /// it: you saw it there. Decided by place, not by the answer, which comes for a drag only
    /// after the capture has started.
    private static func islandInPicture(_ selection: CGRect?) -> Bool {
        guard let selection, let island = IslandWindow.current else { return false }
        return island.rect.intersects(selection)
    }
}

// MARK: - The queue

/// Runs the sources off the main thread, one request at a time, so a source never races
/// another request to the same app. Hovers coalesce: while one runs, only the newest is kept.
/// Every other probe (a click, a dragged box) is answered, in order.
final class ProbeQueue: @unchecked Sendable {
    private let queue = DispatchQueue(label: "t3notch.element-probe", qos: .userInteractive)
    private let lock = NSLock()
    private var running = false
    private typealias Request = (point: CGPoint, done: @MainActor (ElementChain) -> Void)
    private var asked: [Request] = []
    /// The newest hover, which came after all of `asked`.
    private var hover: Request?
    // The sources, in order. Only touched on `queue`.
    let ax = AXSource()
    let page = PageSource()
    let image = ImageSource()
    private let sources: [ChainSource]
    /// The newest point and its answer's callback, to ask again when the screen's text is read.
    private var last: Request?

    /// `sources` replaces the real ones in a test.
    init(sources: [ChainSource]? = nil) {
        self.sources = sources ?? [WindowSource(), ax, page, image]
        image.onText = { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let again = self.last
            self.lock.unlock()
            if let again { self.probe(at: again.point, hover: true, again.done) }
        }
    }

    /// Probes `point`. With `hover`, it probes the newest such point again when the screen's
    /// text is read.
    func probe(at point: CGPoint, hover isHover: Bool = false, _ done: @escaping @MainActor (ElementChain) -> Void) {
        lock.lock()
        // Either way a hover that still waits is out of date.
        hover = isHover ? (point, done) : nil
        last = hover
        if !isHover { asked.append((point, done)) }
        let start = !running
        running = true
        lock.unlock()
        guard start else { return }
        queue.async { [self] in
            while true {
                lock.lock()
                let request: Request
                if !asked.isEmpty { request = asked.removeFirst() }
                else if let newest = hover { request = newest; hover = nil }
                else { running = false; lock.unlock(); return }
                lock.unlock()
                let chain = sources.reduce(ElementChain()) { $1.refine($0, at: request.point) }
                DispatchQueue.main.async { MainActor.assumeIsolated { request.done(chain) } }
            }
        }
    }

    let textDrag = TextDrag()

    /// Starts a drag over text at `p`, on the queue: the chain there and the text flow from
    /// `p` when text is under it.
    func beginTextDrag(at p: CGPoint) -> (chain: ElementChain, flow: TextFlow?)? {
        let chain = sources.reduce(ElementChain()) { $1.refine($0, at: p) }
        guard chain.pid != 0 else { return nil }
        let control = ImageSource.controlRoles.contains(chain.role(at: 0) ?? "") ? chain.frames.first : nil
        let container = control == nil ? TextContainer.find(chain, at: p) : nil
        let window = chain.window
        let started = textDrag.begin(at: p, chain: chain, container: container?.frame, lines: { [image] q in image.textRuns(near: q) },
                                     flow: { [image] start, known in
                                         image.textFlow(from: start, window: window, control: control, container: container, known: known)
                                     })
        return started ? (chain, textDrag.flow) : nil
    }

    /// Runs `work` on the queue and hands its result to `done` on the main thread.
    func run<T: Sendable>(_ work: @escaping @Sendable () -> T, _ done: @escaping @MainActor (T) -> Void) {
        queue.async {
            let result = work()
            DispatchQueue.main.async { MainActor.assumeIsolated { done(result) } }
        }
    }
}
