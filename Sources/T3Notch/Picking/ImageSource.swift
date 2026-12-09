import AppKit
import ApplicationServices

/// The screen's picture under the point, for what the element tree does not show: a canvas, a
/// video, a page whose tree is off, text in an image, an app with no tree. It runs last and adds
/// levels only inside a coarse pick: no element (a large window), a large container (a group, a
/// scroll area, a web area of 150x100 pt or more), or an unknown element. Text that
/// Accessibility knows (static text, a link, a button, a menu bar item) is never coarse, whatever
/// its size. It never replaces an element or a page element.
///
/// Text first: Vision reads the picture's text (the whole screen once, in the background, when
/// picking begins; a fast pass over the region around the pointer until then). On text, the
/// levels are the word, the line, the paragraph and a pill or button drawn around a line, and the
/// paragraph (or the pill) wins. Elsewhere the levels are the picture's parts: the box of the
/// edges near the point, where edges up to 1, 2, 3, 4, 6 or 9 pt apart count as one part, or
/// the flat area of one color around the point. A part whose edge runs through a word is never
/// offered. An image element keeps the pick; the text in it comes as smaller levels.
///
/// Scored by `--select-eval` (see `SelectEval.swift`).
final class ImageSource: ChainSource, @unchecked Sendable {
    /// One screen's picture at one pixel per point: colors and where the color steps.
    private struct EdgeMap {
        let rect: CGRect
        let w: Int
        let h: Int
        let rgb: [UInt8]
        let edge: [Bool]
    }

    private var screens: [FrozenScreen] = []
    private var maps: [Int: EdgeMap] = [:]
    private var inks: [Int: InkMap] = [:]
    /// A visit mark per pixel, so a search needs no set. Sized for the largest screen.
    private var seen: [UInt32] = []
    private var mark: UInt32 = 0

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
        maps = [:]
        fullRuns = [:]
        inks = [:]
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
        guard chain.pid != 0, !chain.frames.isEmpty, !chain.dom.contains(where: { $0 != nil }),
              let i = screens.firstIndex(where: { $0.rect.contains(p) }), let map = map(at: i) else { return chain }
        switch kind(of: chain) {
        case .element: return textLines(in: linkAround(chain, at: p, screen: i, map: map) ?? pillAround(chain, map: map), at: p, screen: i)
        case .image: return textInImage(chain, at: p, screen: i)
        case .coarse: return coarse(chain, at: p, screen: i, map: map)
        }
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
    /// `remember` false reads a band without keeping it, so the drawing's reads (`textLines`)
    /// leave what later picks find as it was.
    private func text(near p: CGPoint, screen i: Int, remember: Bool = true) -> (lines: [ScreenText.Line], pending: Bool) {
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
        if remember { regionText.append((i, band, lines)) }
        return (lines, !fastOnly)
    }

    private func ink(_ i: Int) -> InkMap? {
        if let known = inks[i] { return known }
        guard let image = screens[i].image, let made = InkMap(image, screen: screens[i].rect) else { return nil }
        inks[i] = made
        return made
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
    /// a pill drawn around the line is a flow of its own and joins nothing. The lines are the
    /// whole screen's, once read; until then `known` (the bands read near the drag).
    func textFlow(from p: CGPoint, window: CGRect, control: CGRect?, known: [ScreenText.Line])
        -> (flow: TextFlow, lines: [ScreenText.Line])? {
        guard let i = screens.firstIndex(where: { $0.rect.contains(p) }), let m = map(at: i) else { return nil }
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
        if let unit = control ?? pill(around: start.frame, map: m) {
            let inside = lines.filter { unit.insetBy(dx: -2, dy: -2).contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
            let bounds = inside.reduce(unit) { $0.union($1.frame) }
            return (TextFlow(bounds: bounds, startWord: word), inside.isEmpty ? [start] : inside)
        }
        var isPill: [Int: Bool] = [:]
        func pillLine(_ j: Int) -> Bool {
            if let known = isPill[j] { return known }
            let v = pill(around: lines[j].frame, map: m) != nil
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
        let flowLines = inFlow.sorted().map { lines[$0] }
        let bounds = flowLines.reduce(CGRect.null) { $0.union($1.frame) }
        return (TextFlow(bounds: bounds, startWord: word), flowLines)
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
        TextLayout.runs(lines, ink: ink(i))
    }

    /// The text unit under `p` in a coarse pick: the word, the line, the paragraph and a pill
    /// around the line, smallest first, and the one that wins. Nil when no text is under `p`.
    private func textLevels(at p: CGPoint, lines: [ScreenText.Line], within outer: CGRect, screen i: Int,
                            map: EdgeMap) -> (levels: [(CGRect, String)], preferred: Int, parts: [Int: [CGRect]], lines: [Int: [CGRect]])? {
        let inside = runs(lines.filter { outer.insetBy(dx: -2, dy: -2).contains($0.frame) }, screen: i)
        guard let k = TextLayout.line(at: p, in: inside) else { return nil }
        let line = inside[k]
        let boxes = line.words
        var levels: [(CGRect, String)] = []
        var parts: [Int: [CGRect]] = [:]
        // The text line fragments of each level that is text (not of a pill, a control).
        var textLines: [Int: [CGRect]] = [:]
        let w = TextLayout.word(at: p, in: line)
        if let w, boxes.indices.contains(w), boxes.count > 1 {
            levels.append((boxes[w].insetBy(dx: -1, dy: -1), line.wordTexts.indices.contains(w) ? line.wordTexts[w] : line.text))
        }
        // A link or another inline unit wins whole, also when it wraps over lines.
        var unitLevel: Int?
        if let w, let unit = TextLayout.inlineUnit(at: k, word: w, in: inside, color: { self.inkColor(in: $0, map: map) }) {
            let bounds = unit.parts.reduce(CGRect.null) { $0.union($1) }
            if let last = levels.last, unit.parts.count == 1, last.0.isSame(as: bounds) {
                unitLevel = levels.count - 1
            } else if unit.parts.count > 1 || !bounds.isSame(as: line.frame.insetBy(dx: -1, dy: -1)) {
                levels.append((bounds, unit.text))
                if unit.parts.count > 1 { parts[levels.count - 1] = unit.parts }
                textLines[levels.count - 1] = unit.parts
                unitLevel = levels.count - 1
            }
        }
        func box(of l: ScreenText.Line) -> CGRect { l.frame.insetBy(dx: -1, dy: -1) }
        let lineBox = box(of: line)
        levels.append((lineBox, line.text))
        for l in levels.indices where textLines[l] == nil { textLines[l] = [levels[l].0] }
        var preferred = levels.count - 1
        let para = TextLayout.paragraph(around: k, in: inside) { self.inkColor(in: $0, map: map) }
        if para.count > 1 {
            levels.append((para.map { box(of: inside[$0]) }.reduce(CGRect.null) { $0.union($1) },
                           para.map { inside[$0].text }.joined(separator: " ")))
            textLines[levels.count - 1] = para.map { box(of: inside[$0]) }
            preferred = levels.count - 1
        } else if let pill = pill(around: lineBox, map: map), outer.insetBy(dx: -1, dy: -1).contains(pill) {
            levels.append((pill, line.text))
            preferred = levels.count - 1
        }
        return (levels, unitLevel ?? preferred, parts, textLines)
    }

    /// The average color of the ink in `r`, at one pixel per point: the pixels most unlike the
    /// background (the most common color along the box's edge), so thin and bold glyphs of
    /// one color match.
    private func inkColor(in r: CGRect, map m: EdgeMap) -> [Int]? {
        let x0 = max(0, Int(r.minX - m.rect.minX)), x1 = min(m.w - 1, Int(r.maxX - m.rect.minX))
        let y0 = max(0, Int(r.minY - m.rect.minY)), y1 = min(m.h - 1, Int(r.maxY - m.rect.minY))
        guard x1 > x0, y1 > y0 else { return nil }
        func color(_ x: Int, _ y: Int) -> [Int] { let j = (y * m.w + x) * 4; return [Int(m.rgb[j]), Int(m.rgb[j + 1]), Int(m.rgb[j + 2])] }
        var counts: [Int: Int] = [:]
        func key(_ c: [Int]) -> Int { (c[0] >> 4) << 8 | (c[1] >> 4) << 4 | (c[2] >> 4) }
        for x in x0...x1 { counts[key(color(x, y0)), default: 0] += 1; counts[key(color(x, y1)), default: 0] += 1 }
        for y in y0...y1 { counts[key(color(x0, y)), default: 0] += 1; counts[key(color(x1, y)), default: 0] += 1 }
        guard let k = counts.max(by: { $0.value < $1.value })?.key else { return nil }
        let bg = [(k >> 8 & 15) * 16 + 8, (k >> 4 & 15) * 16 + 8, (k & 15) * 16 + 8]
        var far = 0
        var pixels: [([Int], Int)] = []
        for y in y0...y1 {
            for x in x0...x1 {
                let c = color(x, y)
                let d = zip(c, bg).map { abs($0 - $1) }.reduce(0, +)
                far = max(far, d)
                pixels.append((c, d))
            }
        }
        guard far > 60 else { return nil }
        var sum = [0, 0, 0], n = 0
        for (c, d) in pixels where d * 10 >= far * 7 {
            for i in 0..<3 { sum[i] += c[i] }
            n += 1
        }
        return n > 0 ? sum.map { $0 / n } : nil
    }

    /// A pill or button drawn around `r` (a line of text, an element's text): the flat area
    /// beside the text, when it also reaches the other side, holds the text and stays near it.
    private func pill(around r: CGRect, map m: EdgeMap) -> CGRect? {
        guard r.height <= 40 else { return nil }
        let dx = max(16, min(48, r.height * 2.5)), dy = min(16, max(10, r.height))
        let l = r.offsetBy(dx: -m.rect.minX, dy: -m.rect.minY)
        let limit = (x0: max(0, Int(l.minX - dx)), y0: max(0, Int(l.minY - dy)),
                     x1: min(m.w - 1, Int(l.maxX + dx)), y1: min(m.h - 1, Int(l.maxY + dy)))
        let sx = Int(l.minX) - 3, sy = Int(l.midY), ex = Int(l.maxX) + 3
        guard sx >= limit.x0, ex <= limit.x1 else { return nil }
        let (box, count) = flood(m, sx, sy, limit: limit)
        // It runs into the search's edge: the text sits on a panel or the page, not a pill.
        guard Int(box.minX) > limit.x0, Int(box.maxX) - 1 < limit.x1, Int(box.minY) > limit.y0 || limit.y0 == 0,
              Int(box.maxY) - 1 < limit.y1 || limit.y1 == m.h - 1,
              box.contains(CGPoint(x: ex, y: sy)), box.insetBy(dx: -1, dy: -1).contains(l),
              Double(count) >= 0.5 * Double(box.width * box.height - l.width * l.height) else { return nil }
        return box.offsetBy(dx: m.rect.minX, dy: m.rect.minY)
    }

    /// A link (`AXLink`, at the pointer or just above it) wins whole. When it wraps, its frame
    /// covers other text, so its parts are the lines of the unit the picture's text finds there,
    /// and its text is that unit's (the full URL).
    private func linkAround(_ chain: ElementChain, at p: CGPoint, screen i: Int, map: EdgeMap) -> ElementChain? {
        guard let li = (0..<min(3, chain.frames.count)).first(where: { chain.role(at: $0) == "AXLink" }) else { return nil }
        var r = chain
        r.preferred = li
        let link = chain.frames[li]
        let (lines, pending) = text(near: p, screen: i)
        r.textPending = pending
        let inside = runs(lines.filter { link.insetBy(dx: -3, dy: -3).intersects($0.frame) }, screen: i)
        guard let k = TextLayout.line(at: p, in: inside), let w = TextLayout.word(at: p, in: inside[k]),
              let unit = TextLayout.inlineUnit(at: k, word: w, in: inside, color: { self.inkColor(in: $0, map: map) }),
              unit.parts.allSatisfy({ link.insetBy(dx: -3, dy: -3).contains($0) }) else { return r }
        while r.parts.count < r.frames.count { r.parts.append(nil) }
        while r.texts.count < r.frames.count { r.texts.append(nil) }
        if unit.parts.count > 1 { r.parts[li] = unit.parts }
        r.texts[li] = unit.text
        return r
    }

    /// Roles of elements that are text: the overlay draws them as a text selection.
    static let textRoles: Set<String> = ["AXStaticText", "AXLink"]

    /// The text line fragments of the chain's text elements (`textRoles`, among the three
    /// smallest): the picture's lines inside each one, cut to its frame, or its wrapped parts.
    /// Only the drawing uses them.
    private func textLines(in chain: ElementChain, at p: CGPoint, screen i: Int) -> ElementChain {
        let text = (0..<min(3, chain.frames.count)).filter { Self.textRoles.contains(chain.role(at: $0) ?? "") }
        guard !text.isEmpty else { return chain }
        var r = chain
        let (read, pending) = self.text(near: p, screen: i, remember: false)
        if pending { r.textPending = true }
        let lines = runs(read, screen: i)
        while r.lines.count < r.frames.count { r.lines.append(nil) }
        for l in text {
            if let parts = chain.parts(at: l) { r.lines[l] = parts; continue }
            let f = chain.frames[l]
            let inside = lines.filter { f.insetBy(dx: -3, dy: -3).contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
                .map { $0.frame.insetBy(dx: -1, dy: -1).intersection(f.insetBy(dx: -1, dy: -1)) }
                .filter { !$0.isNull && $0.width > 1 }
            r.lines[l] = inside.isEmpty ? [f] : inside
        }
        return r
    }

    /// An element's text drawn on a pill or button: the ancestor that is the pill wins.
    private func pillAround(_ chain: ElementChain, map: EdgeMap) -> ElementChain {
        guard chain.role(at: 0) == "AXStaticText", (chain.preferred ?? 0) == 0, chain.frames.count > 1,
              let pill = pill(around: chain.frames[0], map: map),
              let i = chain.frames.indices.dropFirst().first(where: { SelectGeometry.iou(chain.frames[$0], pill) >= 0.6 })
        else { return chain }
        var r = chain
        r.preferred = i
        return r
    }

    /// An image element keeps the pick; the line and the word under the pointer come as levels
    /// inside it.
    private func textInImage(_ chain: ElementChain, at p: CGPoint, screen i: Int) -> ElementChain {
        let (lines, pending) = text(near: p, screen: i)
        let outer = chain.frames[0]
        let inside = runs(lines.filter { outer.insetBy(dx: -2, dy: -2).contains($0.frame) }, screen: i)
        var r = chain
        r.textPending = pending
        guard let k = TextLayout.line(at: p, in: inside) else { return r }
        let line = inside[k]
        let boxes = line.words
        var levels: [(CGRect, String)] = []
        if let w = TextLayout.word(at: p, in: line), boxes.indices.contains(w), boxes.count > 1 {
            levels.append((boxes[w].insetBy(dx: -1, dy: -1), line.wordTexts.indices.contains(w) ? line.wordTexts[w] : line.text))
        }
        levels.append(((boxes.isEmpty ? line.frame : boxes.reduce(CGRect.null) { $0.union($1) }).insetBy(dx: -1, dy: -1), line.text))
        r = adding(levels, picture: true, to: chain, preferred: levels.count + (chain.preferred ?? 0),
                   lines: Dictionary(uniqueKeysWithValues: levels.indices.map { ($0, [levels[$0].0]) }))
        r.textPending = pending
        return r
    }

    /// A coarse pick: the text unit under the pointer, else the picture's parts that cut no word.
    private func coarse(_ chain: ElementChain, at p: CGPoint, screen i: Int, map: EdgeMap) -> ElementChain {
        let outer = chain.frames[0]
        let (lines, pending) = text(near: p, screen: i)
        if let text = textLevels(at: p, lines: lines, within: outer, screen: i, map: map) {
            var r = adding(text.levels, picture: true, to: chain, preferred: text.preferred, parts: text.parts, lines: text.lines)
            r.textPending = pending
            return r
        }
        let words = runs(lines.filter { $0.frame.insetBy(dx: -40, dy: -40).contains(p) }, screen: i).flatMap(\.words)
        let local = CGPoint(x: p.x - map.rect.minX, y: p.y - map.rect.minY)
        let parts = self.parts(in: map, at: local)
            .map { $0.offsetBy(dx: map.rect.minX, dy: map.rect.minY) }
            .filter { part in
                outer.insetBy(dx: -1, dy: -1).contains(part) && area(part) < area(outer) * 0.6
                    && !words.contains { SelectGeometry.cuts(part, $0) }
            }
        var r = chain
        r.textPending = pending
        guard !parts.isEmpty else { return r }
        // The first part with both sides at least 14 pt: about a control.
        r = adding(parts.map { ($0, "Area") }, picture: false, to: chain,
                   preferred: parts.firstIndex { min($0.width, $0.height) >= 14 } ?? parts.count - 1)
        r.textPending = pending
        return r
    }

    /// `chain` with `levels` (smallest first) put in front. `picture` marks them as read text.
    private func adding(_ levels: [(CGRect, String)], picture text: Bool, to chain: ElementChain, preferred: Int,
                        parts: [Int: [CGRect]] = [:], lines: [Int: [CGRect]] = [:]) -> ElementChain {
        var r = chain
        let n = chain.frames.count
        r.frames = levels.map(\.0) + chain.frames
        r.elements = levels.map { _ in nil } + chain.elements
        let label: (String) -> String = { s in
            let t = s.count > 40 ? String(s.prefix(39)) + "…" : s
            return text ? "Text · \(t)" : t
        }
        r.labels = levels.map { label($0.1) } + (chain.labels.count == n ? chain.labels : chain.frames.map { _ in nil })
        r.dom = levels.map { _ in nil } + (0..<n).map { chain.dom(at: $0) }
        r.roles = levels.map { _ in nil } + (0..<n).map { chain.role(at: $0) }
        r.texts = levels.map { text ? $0.1 : nil } + (0..<n).map { chain.text(at: $0) }
        r.fromPicture = levels.map { _ in true } + (0..<n).map { chain.isPicture(at: $0) }
        r.parts = levels.indices.map { parts[$0] } + (0..<n).map { chain.parts(at: $0) }
        r.lines = levels.indices.map { lines[$0] } + (0..<n).map { chain.lines(at: $0) }
        r.preferred = preferred
        return r
    }

    // MARK: The picture

    private func map(at i: Int) -> EdgeMap? {
        if let known = maps[i] { return known }
        guard let image = screens[i].image, let made = Self.edgeMap(image, rect: screens[i].rect) else { return nil }
        maps[i] = made
        if seen.count < made.w * made.h { seen = [UInt32](repeating: 0, count: made.w * made.h); mark = 0 }
        return made
    }

    /// The picture at one pixel per point, and where any color channel steps by more than 18
    /// to the next pixel right or below.
    private static func edgeMap(_ image: CGImage, rect: CGRect) -> EdgeMap? {
        let w = Int(rect.width), h = Int(rect.height)
        guard w > 2, h > 2 else { return nil }
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let drawn = px.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        var edge = [Bool](repeating: false, count: w * h)
        px.withUnsafeBufferPointer { c in
            for y in 0..<(h - 1) {
                for x in 0..<(w - 1) {
                    let i = (y * w + x) * 4, right = i + 4, below = i + w * 4
                    var step = 0
                    for k in 0..<3 {
                        let v = Int(c[i + k])
                        step = max(step, abs(v - Int(c[right + k])), abs(v - Int(c[below + k])))
                    }
                    if step > 18 { edge[y * w + x] = true }
                }
            }
        }
        return EdgeMap(rect: rect, w: w, h: h, rgb: px, edge: edge)
    }

    // MARK: Parts

    /// The parts at `p` (screen-local points), smallest first, without repeats.
    private func parts(in m: EdgeMap, at p: CGPoint) -> [CGRect] {
        let x = Int(p.x), y = Int(p.y)
        guard x >= 0, y >= 0, x < m.w, y < m.h else { return [] }
        let limit = (x0: max(0, x - 300), y0: max(0, y - 150), x1: min(m.w - 1, x + 300), y1: min(m.h - 1, y + 150))
        var found: [CGRect] = []
        for reach in [1, 2, 3, 4, 6, 9] {
            if let r = component(m, x, y, reach: reach, limit: limit) { found.append(r) }
        }
        let flat = flood(m, x, y, limit: limit).box
        // A flat area as large as the search is the background, not a part.
        if flat.width < CGFloat(limit.x1 - limit.x0), flat.height < CGFloat(limit.y1 - limit.y0) { found.append(flat) }
        var out: [CGRect] = []
        for r in found.sorted(by: { area($0) < area($1) })
        where min(r.width, r.height) >= 4 && !out.contains(where: { $0.isSame(as: r) }) {
            out.append(r)
        }
        return out
    }

    private func nextMark() -> UInt32 {
        mark &+= 1
        if mark == 0 { for i in seen.indices { seen[i] = 0 }; mark = 1 }
        return mark
    }

    /// The box of the edge pixels joined to the one nearest `(x, y)` (within 4 pt), where edge
    /// pixels up to `reach` apart are joined.
    private func component(_ m: EdgeMap, _ x: Int, _ y: Int, reach: Int,
                           limit: (x0: Int, y0: Int, x1: Int, y1: Int)) -> CGRect? {
        var start: Int?
        search: for r in 0...4 {
            for dy in -r...r {
                for dx in -r...r {
                    let sx = x + dx, sy = y + dy
                    if sx >= limit.x0, sy >= limit.y0, sx <= limit.x1, sy <= limit.y1, m.edge[sy * m.w + sx] {
                        start = sy * m.w + sx
                        break search
                    }
                }
            }
        }
        guard let s = start else { return nil }
        let stamp = nextMark()
        seen[s] = stamp
        var stack = [s]
        var x0 = s % m.w, x1 = x0, y0 = s / m.w, y1 = y0
        var visited = 0
        while let c = stack.popLast(), visited < 60_000 {
            visited += 1
            let cx = c % m.w, cy = c / m.w
            x0 = min(x0, cx); x1 = max(x1, cx); y0 = min(y0, cy); y1 = max(y1, cy)
            for ny in max(limit.y0, cy - reach)...min(limit.y1, cy + reach) {
                for nx in max(limit.x0, cx - reach)...min(limit.x1, cx + reach) {
                    let n = ny * m.w + nx
                    if m.edge[n], seen[n] != stamp {
                        seen[n] = stamp
                        stack.append(n)
                    }
                }
            }
        }
        return CGRect(x: x0, y: y0, width: x1 - x0 + 1, height: y1 - y0 + 1)
    }

    /// The box of the area of about the same color as `(x, y)`, and its size in pixels.
    private func flood(_ m: EdgeMap, _ x: Int, _ y: Int, limit: (x0: Int, y0: Int, x1: Int, y1: Int)) -> (box: CGRect, count: Int) {
        let s = y * m.w + x
        let r0 = Int(m.rgb[s * 4]), g0 = Int(m.rgb[s * 4 + 1]), b0 = Int(m.rgb[s * 4 + 2])
        let stamp = nextMark()
        seen[s] = stamp
        var stack = [s]
        var x0 = x, x1 = x, y0 = y, y1 = y
        var visited = 0
        while let c = stack.popLast(), visited < 150_000 {
            visited += 1
            let cx = c % m.w, cy = c / m.w
            x0 = min(x0, cx); x1 = max(x1, cx); y0 = min(y0, cy); y1 = max(y1, cy)
            for (nx, ny) in [(cx + 1, cy), (cx - 1, cy), (cx, cy + 1), (cx, cy - 1)]
            where nx >= limit.x0 && ny >= limit.y0 && nx <= limit.x1 && ny <= limit.y1 {
                let n = ny * m.w + nx
                guard seen[n] != stamp else { continue }
                let j = n * 4
                if abs(Int(m.rgb[j]) - r0) + abs(Int(m.rgb[j + 1]) - g0) + abs(Int(m.rgb[j + 2]) - b0) <= 12 {
                    seen[n] = stamp
                    stack.append(n)
                }
            }
        }
        return (CGRect(x: x0, y: y0, width: x1 - x0 + 1, height: y1 - y0 + 1), visited)
    }

    private func area(_ r: CGRect) -> CGFloat { r.isNull ? 0 : r.width * r.height }
}
