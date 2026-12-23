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
    // MARK: Reading

    /// A saved selection's picker state: its element chain, level, dragged text/box and
    /// captured screens, independent of what the pointer hovers next.
    struct PickSnapshot {
        let id: UUID
        var probe: ElementChain
        var chain: [CGRect]
        var chainElements: [AXUIElement?]
        var chainDOM: [DOMNode?]
        var chainPicture: [Bool]
        var chainTexts: [String?]
        var chainParts: [[CGRect]?]
        var chainLabels: [String?]
        var preferred: Int?
        var depth: Int
        var anchor: CGRect?
        var region: CGRect?
        var textRun: TextRun?
        var preset: ElementChain?
        var dragChain: ElementChain?
        var frozen: [FrozenScreen]
        var frozenWindows: [CGWindowID: CGRect]
        /// Its capture ended. `frozen` holds what came, which can be no picture.
        var captured: Bool

        var level: Int {
            if let anchor, let i = chain.firstIndex(where: { $0.isSame(as: anchor) }) { return i }
            if anchor == nil, depth == 0, let p = preferred { return p }
            return min(max(depth, 0), max(chain.count - 1, 0))
        }

        var frame: CGRect? {
            if let textRun { return textRun.bounds }
            if let region { return region }
            if let first = preset?.frames.first { return first }
            let l = level
            return l < 0 ? chain.last : chain.indices.contains(l) ? chain[l] : nil
        }

        var label: String? {
            if let textRun { return "Text · " + ScreenPicker.excerpt(textRun.text) }
            guard region == nil else { return nil }
            if preset != nil { return "Selected text" }
            guard let h = frame, let i = index(of: h) else { return nil }
            return chainLabels[i]
        }

        var textLines: [CGRect]? {
            guard let raw = textRun?.lines, !raw.isEmpty else { return nil }
            return TextSelection.fragments(raw)
        }

        var outlines: [CGRect]? {
            guard textRun == nil, region == nil, preset == nil,
                  let h = frame, let i = index(of: h),
                  chainParts.indices.contains(i) else { return nil }
            return chainParts[i]
        }

        var isRegion: Bool { region != nil }
        var hasRegion: Bool { region != nil || textRun != nil }

        func index(of rect: CGRect) -> Int? { chain.firstIndex(where: { $0.isSame(as: rect) }) }
        func element(for rect: CGRect) -> AXUIElement? { index(of: rect).flatMap { chainElements[$0] } }
        func dom(for rect: CGRect) -> DOMNode? { index(of: rect).flatMap { chainDOM[$0] } }
        func label(for rect: CGRect) -> String? { index(of: rect).flatMap { chainLabels[$0] } }

        func source(at i: Int) -> PickSource {
            if chainDOM.indices.contains(i), chainDOM[i] != nil { return .dom }
            if chainElements.indices.contains(i), chainElements[i] != nil { return .ax }
            if chainPicture.indices.contains(i), chainPicture[i] {
                return chainTexts.indices.contains(i) && chainTexts[i] != nil ? .ocr : .vision
            }
            return .window
        }

        func pickedBy(_ rect: CGRect) -> PickSource {
            if textRun != nil, textRun?.bounds.isSame(as: rect) == true { return .text }
            if region != nil, region?.isSame(as: rect) == true { return .region }
            if preset != nil, preset?.frames.first?.isSame(as: rect) == true { return .text }
            return index(of: rect).map(source(at:)) ?? .region
        }
    }

    /// Snapshots the picker's current selection so hovering or adding another item leaves it intact.
    func snapshot(id: UUID = UUID(), region rect: CGRect? = nil) -> PickSnapshot? {
        let snap = PickSnapshot(
            id: id,
            probe: probe,
            chain: chain,
            chainElements: chainElements,
            chainDOM: chainDOM,
            chainPicture: chainPicture,
            chainTexts: chainTexts,
            chainParts: chainParts,
            chainLabels: chainLabels,
            preferred: preferred,
            depth: depth,
            anchor: anchor,
            region: rect ?? (textRun != nil ? nil : region),
            textRun: rect == nil ? textRun : nil,
            preset: rect == nil ? preset : nil,
            dragChain: rect == nil ? dragChain : nil,
            frozen: isFrozen ? frozen : [],
            frozenWindows: isFrozen ? frozenWindows : [:],
            captured: isFrozen
        )
        return snap.frame != nil ? snap : nil
    }

    /// Restores a saved snapshot as the picker's active selection (for scrolling or keyboard
    /// hierarchy steps after picking).
    func restore(_ snap: PickSnapshot) {
        probe = snap.probe
        chain = snap.chain
        chainElements = snap.chainElements
        chainDOM = snap.chainDOM
        chainPicture = snap.chainPicture
        chainTexts = snap.chainTexts
        chainParts = snap.chainParts
        chainLabels = snap.chainLabels
        preferred = snap.preferred
        depth = snap.depth
        anchor = snap.anchor
        region = snap.region
        textRun = snap.textRun
        preset = snap.preset
        dragChain = snap.dragChain
        if !snap.frozen.isEmpty, !isFrozen {
            frozen = snap.frozen
            frozenWindows = snap.frozenWindows
        }
    }

    /// Copies the picker's current chain and level back into a saved snapshot while preserving
    /// its id and captured screens.
    func sync(_ snap: inout PickSnapshot) {
        snap.probe = probe
        snap.chain = chain
        snap.chainElements = chainElements
        snap.chainDOM = chainDOM
        snap.chainPicture = chainPicture
        snap.chainTexts = chainTexts
        snap.chainParts = chainParts
        snap.chainLabels = chainLabels
        snap.preferred = preferred
        snap.depth = depth
        snap.anchor = anchor
        snap.region = region
        snap.textRun = textRun
        snap.preset = preset
        snap.dragChain = dragChain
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

    /// Applies an `ElementChain` result onto a snapshot (used after `probeWindow` for a dragged box).
    func applyChain(_ result: ElementChain, to snap: inout PickSnapshot) {
        let built = buildChain(result)
        snap.probe = result
        snap.chain = built.frames
        snap.chainElements = built.elements
        snap.chainLabels = built.labels
        snap.chainDOM = built.dom
        snap.chainPicture = built.picture
        snap.chainTexts = built.texts
        snap.chainParts = built.parts
        snap.preferred = built.preferred
    }

    /// Crops `snap` out of its own captured screens, as a clip. Nil when its capture gave no
    /// picture: the picker's screens can be another pick's.
    func clip(of snap: PickSnapshot) -> Clip? {
        guard let rect = snap.frame else { return nil }
        guard let (cropped, r) = cropped(rect, in: snap.frozen),
              let png = NSBitmapImageRep(cgImage: cropped).representation(using: .png, properties: [:]),
              png.count <= 10 * 1024 * 1024 else { return nil }
        let thumb = NSImage(cgImage: cropped, size: NSSize(width: r.width, height: r.height))
        return Clip(png: png, thumbnail: thumb)
    }

    /// Reads what the agent should know about a saved snapshot off the main thread.
    func context(of snap: PickSnapshot, _ done: @escaping @MainActor (PickContext) -> Void) -> Bool {
        guard let rect = snap.frame else { return false }
        let words = snap.textRun.flatMap { $0.bounds.isSame(as: rect) ? $0 : nil }
        let p = (words != nil ? snap.dragChain : nil)
            ?? snap.preset.flatMap { $0.frames.first?.isSame(as: rect) == true ? $0 : nil } ?? snap.probe
        let inWindow = !p.window.isNull && p.window.contains(CGPoint(x: rect.midX, y: rect.midY))
        guard inWindow, p.pid != 0 else { return false }
        if let id = p.windowID {
            guard let then = snap.frozenWindows[id], then.isSame(as: p.window) else { return false }
        }
        let node = p.frames.first?.isSame(as: rect) == true ? p.dom(at: 0) : snap.dom(for: rect)
        let element = words.map { $0.fromPicture ? nil : p.elements.first ?? nil }?.map(AXRef.init)
            ?? (node != nil ? p.webAreaElement.map(AXRef.init)
            : (p.frames.first?.isSame(as: rect) == true ? p.elements.first ?? nil : snap.element(for: rect)).map(AXRef.init))
        let shot = snap.frozen.max(by: { area($0.rect.intersection(rect)) < area($1.rect.intersection(rect)) })
        let shotImage = shot.flatMap { $0.image.map(SendableImage.init) }, shotRect = shot?.rect ?? .null
        let pickedBy = snap.pickedBy(rect)
        let text = words?.text ?? snap.index(of: rect).flatMap { snap.chainTexts.indices.contains($0) ? snap.chainTexts[$0] : nil }
        queue.run({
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

    /// The snapshot's picture and what routing may know of it.
    func facts(of snap: PickSnapshot, quick: Bool, _ done: @escaping @MainActor (CGImage, PickFacts) -> Void) {
        guard let rect = snap.frame, let image = cropped(rect, in: snap.frozen)?.0 else { return }
        let p = snap.probe
        let inWindow = p.pid != 0 && !p.window.isNull && p.window.contains(CGPoint(x: rect.midX, y: rect.midY))
        let base = PickFacts(app: inWindow ? NSRunningApplication(processIdentifier: p.pid)?.localizedName : nil,
                             window: inWindow ? PickReader.windowTitle(p.windowID) : nil,
                             pickedBy: snap.pickedBy(rect).rawValue)
        if quick {
            done(image, base)
            return
        }
        let web = inWindow ? p.webAreaElement.map(AXRef.init) : nil
        let pageHost = inWindow ? p.pageHost : nil
        let picture = SendableImage(image)
        let node = inWindow ? snap.dom(for: rect) : nil
        let label = inWindow ? snap.label(for: rect) : nil
        let seen = SeenText()
        let ocr = DispatchGroup()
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
    func clearRegion() {
        region = nil
        textRun = nil
        preset = nil
    }

    /// Clears the current hover chain and region when transitioning from commenting back into
    /// collecting so a fast click cannot accidentally match the stale previous pick.
    func clearHover() {
        cancelPending()
        probe = ElementChain()
        chain = []
        chainElements = []
        chainDOM = []
        chainPicture = []
        chainTexts = []
        chainParts = []
        chainLabels = []
        preferred = nil
        anchor = nil
        depth = 0
        region = nil
        textRun = nil
        preset = nil
        dragChain = nil
    }

    /// What is picked now, nil before the first answer.
    var current: Pick? {
        guard let frame = selection else { return nil }
        if textRun != nil { return Pick(frame: frame, label: label, source: .text) }
        if region != nil { return Pick(frame: frame, label: nil, source: .region) }
        if preset != nil { return Pick(frame: frame, label: label, source: .text) }
        return Pick(frame: frame, label: label, source: index(of: frame).map(source(at:)) ?? .window)
    }

    /// The frame picked now: words dragged over, a dragged region, selected text, or the
    /// element at the level shown.
    var selection: CGRect? {
        textRun?.bounds ?? region ?? preset?.frames.first ?? rect(at: level)
    }

    /// A short "role · name" label for the pick. None for a dragged region.
    var label: String? {
        if let textRun { return "Text · " + Self.excerpt(textRun.text) }
        guard region == nil else { return nil }
        if preset != nil { return "Selected text" }
        guard let h = selection, let i = index(of: h) else { return nil }
        return chainLabels[i]
    }

    /// Every level under the pointer, smallest first: what a scroll moves through.
    var levels: [Pick] {
        chain.indices.map { i in
            Pick(frame: chain[i], label: chainLabels[i], source: source(at: i))
        }
    }

    /// A dragged region or dragged words are the pick: they have no levels.
    var hasRegion: Bool { region != nil || textRun != nil }
    private(set) var region: CGRect?
    /// The words a drag over text selects (while it goes on, and as the pick after it).
    private(set) var textRun: TextRun?

    /// The screens froze when picking began: picks are cut from that picture.
    private(set) var isFrozen = false

    /// Every screen's frame. The level above a window is the screen it is on.
    var screens: [CGRect] = []

    /// The level you want: how many steps up the chain, −1 for the whole window. It is kept
    /// as you move between elements and can be past the end of a short chain.
    var depth = 0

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
        preset = textSelection.flatMap { $0.frames.first?.insetBy(dx: -6, dy: -6).contains(p) == true ? $0 : nil }
    }

    /// Picks what is under `p`, when `accept` still says yes as the answer comes. `changed`
    /// says whether the pick is another element now.
    func point(at p: CGPoint, accept: @escaping @MainActor () -> Bool, changed: @escaping @MainActor (Bool) -> Void) {
        lastPoint = p
        if dragStart == nil { textRun = nil } // the pointer moves on from words it dragged over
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
            self.region = nil
            self.textRun = nil
            self.preset = nil
            self.textSelection = nil
            self.resetLevel()
            self.setChain(result)
            then()
        }
    }

    /// A dragged rectangle is the pick. Its window is looked up for the agent's context.
    func select(region rect: CGRect, accept: @escaping @MainActor () -> Bool) {
        guard rect.width >= 4, rect.height >= 4 else { return }
        cancelPending()
        let g = generation
        preset = nil
        region = rect
        textRun = nil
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
            textRun = nil
            cancelPending()
            let g = generation
            dragNext = q
            dragBusy = true
            dragFlow = nil
            queue.run({ [queue] in queue.beginTextDrag(at: start) }) { [weak self] begun in
                guard let self, self.generation == g, self.dragStart == start else { return }
                self.dragChain = begun?.chain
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
        if dragsText != true { textRun = nil }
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
            if let run = answer.0 { self.textRun = run }
            if let flow = answer.1, self.dragStart != nil { self.dragFlow = flow }
            self.extendDrag()
        }
    }

    /// The pick's line boxes when it is a unit that wraps over lines (a link, a mention): the
    /// overlay outlines these in place of the frame. Words dragged over are a `textRun`.
    var lines: [CGRect]? {
        guard textRun == nil, region == nil, preset == nil, let h = selection, let i = index(of: h) else { return nil }
        return chainParts.indices.contains(i) ? chainParts[i] : nil
    }

    /// The text of the level at `frame` (the read text or the link's URL), for `--pick-check`.
    func text(of frame: CGRect) -> String? {
        index(of: frame).flatMap { chainTexts.indices.contains($0) ? chainTexts[$0] : nil }
    }

    /// The dragged words' text and line boxes (for `--pick-check`).
    var dragText: String? { textRun?.text }
    var dragLines: [CGRect] { textRun?.lines ?? [] }
    /// Whether the dragged words came from the picture.
    var dragFromPicture: Bool { textRun?.fromPicture ?? false }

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
        let base = probe
        if let node = dom(for: h) {
            onNavigate()
            cancelPending()
            let g = generation
            queue.run({ [page = queue.page] in page.sibling(of: node, direction: direction, base: base) }) { [weak self] result in
                self?.arrive(result, generation: g, direction: direction)
            }
            return
        }
        guard let element = element(for: h).map(AXRef.init) else { return }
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
        if preset != nil { _ = leaveText(onNavigate); return }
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

    /// Moves one level up (+1) or down (−1) from the level shown. Levels: −1 is the window
    /// (its own level, below the smallest element), then 0 … top from the smallest element
    /// outwards. It stops at both ends, and at a level that would show the same frame.
    func step(_ step: Int) {
        guard step != 0, !chain.isEmpty else { return }
        // Dragged words: one level up is the smallest level that holds them (the line, the
        // paragraph, an element); there is nothing smaller.
        if let run = textRun, region == nil {
            let words = run.bounds.insetBy(dx: 2, dy: 2)
            guard step > 0, let i = chain.indices.first(where: { rect(at: $0)?.contains(words) == true }), let next = rect(at: i) else {
                haptics.limit(step > 0 ? .top : .bottom)
                return
            }
            textRun = nil
            depth = i
            anchor = next
            haptics.step(depth: i)
            return
        }
        let current = level
        let target = min(max(current + step, 0), chain.count - 1)
        guard let now = rect(at: current), let next = rect(at: target), !next.isSame(as: now) else {
            haptics.limit(step > 0 ? .top : .bottom)
            return
        }
        depth = target
        // An element you scroll to stays picked while it is under the pointer. Level −1 means
        // "the window" wherever you point; before any scroll, level 0 is the smallest element.
        anchor = target >= 0 ? next : nil
        haptics.step(depth: target)
    }

    /// Starts again at the element you most likely mean, as before any scroll.
    func resetLevel() {
        anchor = nil
        depth = 0
    }

    /// A scripted chain of frames (the demo), as if found under the pointer.
    func setFrames(_ frames: [CGRect]) {
        setChain(ElementChain(frames: frames, elements: frames.map { _ in nil }))
    }

    // MARK: Pictures and context

    /// Captures the screens again, for a pick made after the first click. The island is in
    /// the picture when `rect` touches it. `newWindows` notes where the windows are now.
    func capture(around rect: CGRect?, newWindows: Bool) async {
        if newWindows { frozenWindows = ScreenSpace.windowFrames() }
        let island = Self.islandInPicture(rect)
        let frozen = await ScreenCapture.screens(await shareable?.value, island: island)
        if !frozen.isEmpty { self.frozen = frozen }
    }

    /// The picture of `rect` from the frozen screens, as a clip.
    func clip(of rect: CGRect) -> Clip? {
        guard let (cropped, r) = cropped(rect),
              let png = NSBitmapImageRep(cgImage: cropped).representation(using: .png, properties: [:]),
              png.count <= 10 * 1024 * 1024 else { return nil }
        let thumb = NSImage(cgImage: cropped, size: NSSize(width: r.width, height: r.height))
        return Clip(png: png, thumbnail: thumb)
    }

    /// Reads what the agent should know about the pick at `rect` (app, window, element, the
    /// window's picture) off the main thread. False when there is nothing to read: then
    /// `done` never comes.
    func context(of rect: CGRect, _ done: @escaping @MainActor (PickContext) -> Void) -> Bool {
        // Selected text and dragged words have their own window; else the window under the pointer.
        let words = textRun.flatMap { $0.bounds.isSame(as: rect) ? $0 : nil }
        let p = (words != nil ? dragChain : nil)
            ?? preset.flatMap { $0.frames.first?.isSame(as: rect) == true ? $0 : nil } ?? probe
        // A dragged rectangle or a stale probe: use the window under the rectangle's centre.
        let inWindow = !p.window.isNull && p.window.contains(CGPoint(x: rect.midX, y: rect.midY))
        guard inWindow, p.pid != 0 else { return false }
        // The window must be where it was when the screens froze, or its frame would crop
        // other pixels out of the frozen image.
        if let id = p.windowID {
            guard let then = frozenWindows[id], then.isSame(as: p.window) else { return false }
        }
        // A page element: read the accessibility path to the web area, then ask the extension.
        let node = p.frames.first?.isSame(as: rect) == true ? p.dom(at: 0) : dom(for: rect)
        let element = words.map { $0.fromPicture ? nil : p.elements.first ?? nil }?.map(AXRef.init)
            ?? (node != nil ? p.webAreaElement.map(AXRef.init)
            : (p.frames.first?.isSame(as: rect) == true ? p.elements.first ?? nil : self.element(for: rect)).map(AXRef.init))
        // The screen with the pick, so the window image always shows it (a window that spans
        // screens is cut to this one).
        let shot = frozen.max(by: { area($0.rect.intersection(rect)) < area($1.rect.intersection(rect)) })
        let shotImage = shot.flatMap { $0.image.map(SendableImage.init) }, shotRect = shot?.rect ?? .null
        let pickedBy = pickedBy(rect)
        let text = words?.text ?? index(of: rect).flatMap { chainTexts.indices.contains($0) ? chainTexts[$0] : nil }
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

    /// How the part at `rect` was picked: the current pick's source, a level's, or a region.
    private func pickedBy(_ rect: CGRect) -> PickSource {
        current.flatMap { $0.frame.isSame(as: rect) ? $0.source : nil } ?? index(of: rect).map(source(at:)) ?? .region
    }

    /// The pick's picture and what routing may know of it. The page's address is read off the
    /// main thread: the app may not answer. `quick` answers at once, without the address.
    /// Nothing comes when there is no pick or no picture.
    func facts(quick: Bool, _ done: @escaping @MainActor (CGImage, PickFacts) -> Void) {
        guard let rect = selection, let image = cropped(rect)?.0 else { return }
        let p = probe
        let inWindow = p.pid != 0 && !p.window.isNull && p.window.contains(CGPoint(x: rect.midX, y: rect.midY))
        let base = PickFacts(app: inWindow ? NSRunningApplication(processIdentifier: p.pid)?.localizedName : nil,
                             window: inWindow ? PickReader.windowTitle(p.windowID) : nil,
                             pickedBy: pickedBy(rect).rawValue)
        if quick {
            done(image, base)
            return
        }
        let web = inWindow ? p.webAreaElement.map(AXRef.init) : nil
        let pageHost = inWindow ? p.pageHost : nil
        let picture = SendableImage(image)
        // For routing: the page element's label, nearest components and source file (no page text).
        let node = inWindow ? dom(for: rect) : nil
        let label = inWindow ? label(for: rect) : nil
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

    // MARK: - Inside

    private var frozen: [FrozenScreen] = []
    @ObservationIgnored private var frozenWindows: [CGWindowID: CGRect] = [:]
    @ObservationIgnored private var shareable: Task<ScreenCapture.Content?, Never>?
    /// The last point the pointer asked about.
    @ObservationIgnored private var lastPoint: CGPoint?
    /// Text selected in the app in front, and that text while the pointer is on it.
    @ObservationIgnored private var textSelection: ElementChain?
    private var preset: ElementChain?
    /// Element frames under the pointer, smallest first, each one different from the others.
    private var chain: [CGRect] = []
    /// The element you scrolled to. It stays picked while it is under the pointer, even when
    /// the chain below it gets longer or shorter. None before the first scroll.
    private var anchor: CGRect?
    /// The last answer, for the clip's context: the element behind each `chain` frame.
    @ObservationIgnored private var probe = ElementChain()
    @ObservationIgnored private var chainElements: [AXUIElement?] = []
    @ObservationIgnored private var chainDOM: [DOMNode?] = []
    /// Which levels are parts of the picture, not elements.
    @ObservationIgnored private var chainPicture: [Bool] = []
    /// The text read from the picture at each level (nil where none was read).
    @ObservationIgnored private var chainTexts: [String?] = []
    /// The line boxes of each level that wraps (a link over two lines), nil elsewhere.
    private var chainParts: [[CGRect]?] = []
    /// The drag over text: where it started, the newest point not yet asked about, whether an
    /// answer is on its way, and the chain where it started (for the pick's context).
    @ObservationIgnored private var dragStart: CGPoint?
    @ObservationIgnored private var dragNext: CGPoint?
    @ObservationIgnored private var dragBusy = false
    @ObservationIgnored private var dragChain: ElementChain?
    private var chainLabels: [String?] = []
    /// The chain index of the answer's preferred element, if any.
    private var preferred: Int?
    /// Bumped by every action that replaces a result still on its way.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var scrollAccumulator: CGFloat = 0
    @ObservationIgnored private var scrollThreshold: CGFloat = 40
    @ObservationIgnored private let haptics = ClipHaptics()
    @ObservationIgnored private let queue = ProbeQueue()

    /// The level shown, always inside the chain: the anchored element while it is under the
    /// pointer, else `depth` clamped to the chain.
    private var level: Int {
        if let anchor, let i = chain.firstIndex(where: { $0.isSame(as: anchor) }) { return i }
        // Before any scroll, start at the element you most likely mean, not the smallest.
        if anchor == nil, depth == 0, let p = preferred { return p }
        return min(max(depth, 0), max(chain.count - 1, 0))
    }

    private func rect(at level: Int) -> CGRect? {
        level < 0 ? chain.last : chain.indices.contains(level) ? chain[level] : nil
    }

    private func index(of rect: CGRect) -> Int? { chain.firstIndex(where: { $0.isSame(as: rect) }) }
    private func element(for rect: CGRect) -> AXUIElement? { index(of: rect).flatMap { chainElements[$0] } }
    private func dom(for rect: CGRect) -> DOMNode? { index(of: rect).flatMap { chainDOM[$0] } }
    private func label(for rect: CGRect) -> String? { index(of: rect).flatMap { chainLabels[$0] } }

    /// Takes an answer. A frame that comes again further out is dropped (the outer one stays,
    /// so the window is always last): each level then looks different.
    /// How the level at `i` was found.
    private func source(at i: Int) -> PickSource {
        if chainDOM.indices.contains(i), chainDOM[i] != nil { return .dom }
        if chainElements.indices.contains(i), chainElements[i] != nil { return .ax }
        if chainPicture.indices.contains(i), chainPicture[i] {
            return chainTexts.indices.contains(i) && chainTexts[i] != nil ? .ocr : .vision
        }
        return .window
    }

    private func buildChain(_ result: ElementChain) -> (frames: [CGRect], elements: [AXUIElement?], labels: [String?], dom: [DOMNode?], picture: [Bool], texts: [String?], parts: [[CGRect]?], preferred: Int?) {
        let labels = result.labels.count == result.frames.count ? result.labels : result.frames.map { _ in nil }
        var unique: [(CGRect, AXUIElement?, String?, DOMNode?, Bool, String?, [CGRect]?)] = []
        for (i, r) in result.frames.enumerated().reversed() where !unique.contains(where: { $0.0.isSame(as: r) }) {
            unique.append((r, result.elements.indices.contains(i) ? result.elements[i] : nil, labels[i], result.dom(at: i),
                           result.isPicture(at: i), result.text(at: i), result.parts(at: i)))
        }
        unique.reverse()
        // One level above the window: the whole screen it is on.
        if let outer = unique.last?.0,
           let screen = screens.max(by: { area($0.intersection(outer)) < area($1.intersection(outer)) }),
           !unique.contains(where: { $0.0.isSame(as: screen) }) {
            unique.append((screen, nil, "Screen", nil, false, nil, nil))
        }
        let frames = unique.map(\.0)
        let pref = result.preferred.flatMap { p in
            result.frames.indices.contains(p) ? frames.firstIndex(where: { $0.isSame(as: result.frames[p]) }) : nil
        }
        return (frames, unique.map(\.1), unique.map(\.2), unique.map(\.3), unique.map(\.4), unique.map(\.5), unique.map(\.6), pref)
    }

    private func setChain(_ result: ElementChain) {
        probe = result
        let built = buildChain(result)
        chain = built.frames
        chainElements = built.elements
        chainLabels = built.labels
        chainDOM = built.dom
        chainPicture = built.picture
        chainTexts = built.texts
        chainParts = built.parts
        preferred = built.preferred
    }

    /// Picks a frame of the chain, as a scroll to it would.
    private func anchor(_ frame: CGRect) {
        guard let i = index(of: frame) else { return }
        anchor = chain[i]
        depth = i
    }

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
        setChain(result)
        anchor(first)
        onArrive?()
    }

    /// From selected text, navigation first goes to the element that holds the text, with
    /// its chain. True when it did that. Selected text no longer shows after any navigation.
    private func leaveText(_ onNavigate: () -> Void) -> Bool {
        guard let preset, let element = (preset.elements.first ?? nil).map(AXRef.init) else {
            self.preset = nil
            textSelection = nil
            return false
        }
        onNavigate()
        cancelPending()
        let g = generation
        self.preset = nil
        textSelection = nil
        queue.run({ [ax = queue.ax] in
            AXUIElementSetMessagingTimeout(element.element, 0.08)
            return ax.chain(from: element.element, pid: preset.pid, windowID: preset.windowID, window: preset.window)
        }) { [weak self] result in
            self?.arrive(result, generation: g)
        }
        return true
    }

    private func cropped(_ rect: CGRect) -> (CGImage, CGRect)? {
        cropped(rect, in: frozen)
    }

    private func cropped(_ rect: CGRect, in shots: [FrozenScreen]) -> (CGImage, CGRect)? {
        guard let f = shots.max(by: { area($0.rect.intersection(rect)) < area($1.rect.intersection(rect)) }),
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

    private func area(_ r: CGRect) -> CGFloat { r.isNull ? 0 : r.width * r.height }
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
