import NotchSelection
import AppKit
import ApplicationServices

/// The screen's picture under the point, for what the element tree does not show: a canvas, a
/// video, a page whose tree is off, text in an image, an app with no tree. It runs last and adds
/// levels only inside a coarse pick: no element (a large window), a large container (a group, a
/// scroll area, a web area of 150x100 pt or more), or an unknown element. Text that
/// Accessibility knows (static text, a link, a button, a menu bar item) is never coarse, whatever
/// its size. Keep the original element as an outer level.
///
/// The shared screenshot picker ranks text, controls and containers. Native
/// images and embedded screenshots keep the whole image as an outer level.
///
/// Scored by `--select-eval` (see `SelectEval.swift`).
final class ImageSource: ChainSource, @unchecked Sendable {
    private var screens: [FrozenScreen] = []
    private var selections: [Int: ScreenshotSelection] = [:]
    private typealias EdgeMap = ScreenshotSelection.EdgeMap

    // Text. `fullText` and `generation` are shared with the text queue, under `textLock`; the
    // rest is used on the probe queue only.
    private let textQueue = DispatchQueue(label: "t3notch.screen-text", qos: .userInitiated)
    private let textLock = NSLock()
    private var fullText: [Int: [ScreenText.Line]] = [:]
    private var generation = 0
    private var regionText: [(screen: Int, region: CGRect, lines: [ScreenText.Line])] = []
    /// Waits for the whole screen's text before a pick (the eval: the same answer each run).
    var waitsForText = false
    /// Reads only the fast pass around the pointer (the eval of the first answer).
    var fastOnly = false
    /// Comes on the text queue when a screen's text is read, so a pending pick can ask again.
    var onText: (@Sendable () -> Void)?

    /// The pictures to cut parts from (taken when picking began). Their text is read at once,
    /// off the probe queue.
    func use(_ screens: [FrozenScreen]) {
        self.screens = screens
        selections = [:]
        fullRuns = [:]
        regionText = []
        textLock.lock()
        generation += 1
        let g = generation
        fullText = [:]
        textLock.unlock()
        guard !fastOnly else { return }
        for (i, screen) in screens.enumerated() {
            guard let image = screen.image else { continue }
            textQueue.async { [weak self] in
                let lines = ScreenText.lines(in: image, screen: screen.rect)
                guard let self else { return }
                self.textLock.lock()
                let current = self.generation == g
                if current { self.fullText[i] = lines }
                self.textLock.unlock()
                if current { self.onText?() }
            }
        }
    }

    func refine(_ chain: ElementChain, at p: CGPoint) -> ElementChain {
        guard chain.pid != 0, !chain.frames.isEmpty,
              let i = screens.firstIndex(where: { $0.rect.contains(p) }) else { return chain }
        if let node = chain.dom(at: 0) {
            // The DOM stops at the bitmap. Keep real HTML controls and small
            // icons intact, including icons inside links and buttons.
            guard node.tag == "img" || node.tag == "canvas",
                  Self.canContainScreenshot(chain.frames[0]) else { return chain }
            return picture(chain, at: p, screen: i, preserveImage: true)
        }
        switch kind(of: chain) {
        case .element:
            return linkAround(chain, at: p, screen: i) ?? pillAround(chain, screen: i)
        case .image:
            return picture(chain, at: p, screen: i, preserveImage: true)
        case .coarse:
            return picture(chain, at: p, screen: i, preserveImage: false)
        }
    }

    private static func canContainScreenshot(_ rect: CGRect) -> Bool {
        rect.width >= 180 && rect.height >= 120
    }

    private enum Kind { case element, image, coarse }

    /// Roles that hold other elements and no text of their own.
    static let containerRoles: Set<String> = [
        "AXGroup", "AXScrollArea", "AXWebArea", "AXSplitGroup", "AXList", "AXOutline", "AXTable", "AXBrowser",
        "AXWindow", "AXLayoutItem", "AXMenuBar", "AXTabGroup", "AXSheet", "AXDrawer",
    ]

    /// Whether the pick stops at something the picture can split.
    private func kind(of chain: ElementChain) -> Kind {
        let f = chain.frames[0]
        let large = f.width * f.height >= 150 * 100
        let role = chain.role(at: 0)
        guard chain.axHit, (chain.elements.first ?? nil) != nil || role != nil else {
            // No element: the window. A small one (a status item, T3 Notch's ear) is the unit.
            return large ? .coarse : .element
        }
        switch role ?? "" {
        case "AXImage": return .image
        case "AXUnknown", "AXLayoutArea": return .coarse
        case let r where Self.containerRoles.contains(r): return large ? .coarse : .element
        default: return .element
        }
    }

    // MARK: Text

    /// The text near `p`: the whole screen's, once read, else a fast pass over a band of the
    /// screen around the pointer (and the answer is pending). The band spans the screen's width,
    /// so no line is cut short at its sides; lines it cuts at its top or bottom are left out.
    private func text(near p: CGPoint, screen i: Int) -> (lines: [ScreenText.Line], pending: Bool) {
        let screen = screens[i].rect
        let region = CGRect(x: screen.minX, y: p.y - 150, width: screen.width, height: 300)
        if waitsForText, !fastOnly { textQueue.sync {} }
        textLock.lock()
        let full = fullText[i]
        textLock.unlock()
        if let full { return (full.filter { $0.frame.intersects(region) }, false) }
        if let known = regionText.first(where: { $0.screen == i && $0.region.insetBy(dx: 0, dy: 70).contains(p) }) {
            return (known.lines, !fastOnly)
        }
        guard let image = screens[i].image else { return ([], false) }
        let band = region.intersection(screen)
        let lines = ScreenText.lines(in: image, screen: screen, fast: true, region: band)
            .filter { $0.frame.minY > band.minY + 1 || band.minY <= screen.minY }
            .filter { $0.frame.maxY < band.maxY - 1 || band.maxY >= screen.maxY }
        regionText.append((i, band, lines))
        return (lines, !fastOnly)
    }

    /// The picture's text near `p` as runs of words tightened to their ink, for a drag over text.
    func textRuns(near p: CGPoint) -> [ScreenText.Line] {
        guard let i = screens.firstIndex(where: { $0.rect.contains(p) }) else { return [] }
        return runs(text(near: p, screen: i).lines, screen: i)
    }

    // MARK: Text flow

    /// Controls that hold one label: a drag that starts on one selects in it alone.
    static let controlRoles: Set<String> = [
        "AXButton", "AXRadioButton", "AXCheckBox", "AXPopUpButton", "AXMenuButton", "AXMenuBarItem",
        "AXMenuItem", "AXTab", "AXDisclosureTriangle",
    ]

    /// The runs of each screen's whole text, once read (`fullText` through `TextLayout.runs`).
    private var fullRuns: [Int: (generation: Int, lines: [ScreenText.Line])] = [:]

    /// The text flow a drag from `p` selects in, and its lines (`DragSwitch` rule 1): the
    /// line under `p` and every line joined to it, where two lines join when they are in
    /// `window`, their spans overlap, the gap between them is at most `DragSwitch.flowGap`
    /// line heights, and nothing that is not text (an image, a button, a field, a divider:
    /// any edge in the picture) is between them. A control (`control`, from Accessibility) or
    /// a pill drawn around the line is a flow of its own and joins nothing. The lines in
    /// `container` (the Accessibility element around the press that holds only text) are in
    /// the flow too, whatever the gaps between them. The lines are the whole screen's, once
    /// read; until then `known` (the bands read near the drag).
    func textFlow(from p: CGPoint, window: CGRect, control: CGRect?, container: TextContainer.Found?,
                  known: [ScreenText.Line]) -> (flow: TextFlow, lines: [ScreenText.Line])? {
        guard let i = screens.firstIndex(where: { $0.rect.contains(p) }), let m = selection(at: i)?.map else { return nil }
        var all = known
        textLock.lock()
        let full = fullText[i], g = generation
        textLock.unlock()
        if let full {
            if let cached = fullRuns[i], cached.generation == g {
                all = cached.lines
            } else {
                all = runs(full, screen: i)
                fullRuns[i] = (g, all)
            }
        }
        let lines = all.filter { window.isNull || window.insetBy(dx: -2, dy: -2).contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
        guard let k = TextLayout.line(at: p, in: lines) else { return nil }
        let start = lines[k]
        // The word as tall as its line: a word with no ascenders still has the line's height.
        let word = TextLayout.word(at: p, in: start).map { start.words[$0] }
            .map { CGRect(x: $0.minX, y: min($0.minY, start.frame.minY), width: $0.width, height: max($0.maxY, start.frame.maxY) - min($0.minY, start.frame.minY)) }
        // A control or a pill: its own flow.
        if let unit = control ?? selection(at: i)?.pill(around: start.frame, map: m) {
            let inside = lines.filter { unit.insetBy(dx: -2, dy: -2).contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
            let bounds = inside.reduce(unit) { $0.union($1.frame) }
            return (TextFlow(bounds: bounds, startWord: word), inside.isEmpty ? [start] : inside)
        }
        var isPill: [Int: Bool] = [:]
        func pillLine(_ j: Int) -> Bool {
            if let known = isPill[j] { return known }
            let v = selection(at: i)?.pill(around: lines[j].frame, map: m) != nil
            isPill[j] = v
            return v
        }
        var inFlow: Set<Int> = [k]
        var todo = [k]
        while let a = todo.popLast() {
            for b in lines.indices where !inFlow.contains(b) {
                guard joins(lines[a].frame, lines[b].frame, map: m), !pillLine(b) else { continue }
                inFlow.insert(b)
                todo.append(b)
            }
        }
        // The container's text: the lines mostly inside it.
        if let c = container?.frame.insetBy(dx: -2, dy: -2) {
            for j in lines.indices {
                let f = lines[j].frame, part = f.intersection(c)
                if !part.isNull, part.width * part.height >= 0.6 * f.width * f.height { inFlow.insert(j) }
            }
        }
        let flowLines = inFlow.sorted().map { lines[$0] }
        let bounds = flowLines.reduce(CGRect.null) { $0.union($1.frame) }
        // Prose: more than one row of text.
        let prose = flowLines.contains { abs($0.frame.midY - start.frame.midY) > start.frame.height / 2 }
        return (TextFlow(bounds: bounds, startWord: word, prose: prose, markers: container?.markers ?? []), flowLines)
    }

    /// Two lines of one flow: one above the other, spans that overlap, a gap of at most
    /// `DragSwitch.flowGap` line heights, and no edge in the picture between them.
    private func joins(_ a: CGRect, _ b: CGRect, map m: EdgeMap) -> Bool {
        let (u, l) = a.midY <= b.midY ? (a, b) : (b, a)
        let h = min(u.height, l.height)
        let gap = l.minY - u.maxY
        guard gap > -h / 2, gap <= DragSwitch.flowGap * h,
              min(u.maxX, l.maxX) > max(u.minX, l.minX) else { return false }
        // The band between them, over their shared span, clear of the glyphs' own edges.
        let x0 = Int(max(u.minX, l.minX) - m.rect.minX) + 1, x1 = Int(min(u.maxX, l.maxX) - m.rect.minX) - 1
        let y0 = Int(u.maxY - m.rect.minY) + 3, y1 = Int(l.minY - m.rect.minY) - 3
        guard x1 > x0, y1 >= y0 else { return true }
        var edges = 0
        for y in max(0, y0)...min(m.h - 1, y1) {
            for x in max(0, x0)...min(m.w - 1, x1) where m.edge[y * m.w + x] { edges += 1 }
        }
        return edges <= max(4, (x1 - x0) / 10)
    }

    /// The lines near `p` as runs of text tightened to their ink (`TextLayout.runs`).
    private func runs(_ lines: [ScreenText.Line], screen i: Int) -> [ScreenText.Line] {
        TextLayout.runs(lines, ink: selection(at: i)?.ink)
    }

    /// A link (`AXLink`, at the pointer or just above it) wins whole. When it wraps, its frame
    /// covers other text, so its parts are the lines of the unit the picture's text finds there,
    /// and its text is that unit's (the full URL).
    private func linkAround(_ chain: ElementChain, at p: CGPoint, screen i: Int) -> ElementChain? {
        guard let li = (0..<min(3, chain.frames.count)).first(where: { chain.role(at: $0) == "AXLink" }) else { return nil }
        var r = chain
        r.preferred = li
        let link = chain.frames[li]
        let (lines, pending) = text(near: p, screen: i)
        r.textPending = pending
        let inside = runs(lines.filter { link.insetBy(dx: -3, dy: -3).intersects($0.frame) }, screen: i)
        guard let k = TextLayout.line(at: p, in: inside), let w = TextLayout.word(at: p, in: inside[k]),
              let picker = selection(at: i),
              let unit = TextLayout.inlineUnit(at: k, word: w, in: inside, color: { picker.inkColor(in: $0, map: picker.map) }),
              unit.parts.allSatisfy({ link.insetBy(dx: -3, dy: -3).contains($0) }) else { return r }
        while r.parts.count < r.frames.count { r.parts.append(nil) }
        while r.texts.count < r.frames.count { r.texts.append(nil) }
        if unit.parts.count > 1 { r.parts[li] = unit.parts }
        r.texts[li] = unit.text
        return r
    }

    /// An element's text drawn on a pill or button: the ancestor that is the pill wins.
    private func pillAround(_ chain: ElementChain, screen i: Int) -> ElementChain {
        guard chain.role(at: 0) == "AXStaticText", (chain.preferred ?? 0) == 0, chain.frames.count > 1,
              let picker = selection(at: i), let pill = picker.pill(around: chain.frames[0], map: picker.map),
              let i = chain.frames.indices.dropFirst().first(where: { SelectGeometry.iou(chain.frames[$0], pill) >= 0.6 })
        else { return chain }
        var r = chain
        r.preferred = i
        return r
    }

    private func picture(_ chain: ElementChain, at p: CGPoint, screen i: Int, preserveImage: Bool) -> ElementChain {
        let (lines, pending) = text(near: p, screen: i)
        var r = chain
        r.textPending = pending
        let outer = chain.frames[0]
        guard let result = selection(at: i)?.pick(at: p, within: outer, lines: lines) else { return r }
        let levels = result.levels
        let n = chain.frames.count
        r.frames = levels.map(\.frame) + chain.frames
        r.elements = levels.map { _ in nil } + chain.elements
        let labels: [String?] = levels.map { level in
            guard let text = level.text else { return level.kind.rawValue }
            let title = text.count > 40 ? String(text.prefix(39)) + "…" : text
            return "\(level.kind.rawValue) · \(title)"
        }
        r.labels = labels + (chain.labels.count == n ? chain.labels : chain.frames.map { _ in nil })
        r.dom = levels.map { _ in nil } + (0..<n).map { chain.dom(at: $0) }
        r.roles = levels.map { _ in nil } + (0..<n).map { chain.role(at: $0) }
        r.texts = levels.map(\.text) + (0..<n).map { chain.text(at: $0) }
        r.fromPicture = levels.map { _ in true } + (0..<n).map { chain.isPicture(at: $0) }
        r.parts = levels.map(\.parts) + (0..<n).map { chain.parts(at: $0) }
        // The shared picker may identify a control by its text and surrounding
        // pill. A generic region alone is too weak to override a photo.
        let nested = Self.canContainScreenshot(outer) && result.selected.kind != .area
        r.preferred = preserveImage && !nested ? levels.count + (chain.preferred ?? 0) : result.preferred
        return r
    }

    // MARK: The picture

    private func selection(at i: Int) -> ScreenshotSelection? {
        if let known = selections[i] { return known }
        guard let image = screens[i].image,
              let made = ScreenshotSelection(image: image, bounds: screens[i].rect, lines: []) else { return nil }
        selections[i] = made
        return made
    }
}
