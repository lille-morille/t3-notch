import NotchSelection
import AppKit
import ApplicationServices

// A drag that starts on text selects whole words, as a text selection does: the words from
// the one under the press to the one under the pointer, in reading order. Accessibility gives
// them where the element has text ranges that answer for the point (Cocoa text: TextEdit,
// native fields); everywhere else they are the words read from the screen's picture.

/// Words dragged over: one box per line, and their text.
struct TextRun: Equatable {
    /// Global points, top-left origin, in reading order.
    var lines: [CGRect]
    var text: String
    /// Read from the screen's picture, not from Accessibility.
    var fromPicture: Bool

    var bounds: CGRect { lines.reduce(CGRect.null) { $0.union($1) } }
}

/// One drag over text, on the probe's queue.
final class TextDrag {
    private enum Engine {
        /// Cocoa text: character indexes (`AXRangeForPosition`, `AXBoundsForRange`).
        case ranges(AXUIElement, NSString)
        /// The picture's lines as runs of words, and where more of them come from.
        case picture([ScreenText.Line], (CGPoint) -> [ScreenText.Line])
    }

    private var engine: Engine?
    /// The app whose text it is: T3 Notch's own text is read on the main thread (`OwnAccessibility`).
    private var pid: pid_t = 0
    private var start = CGPoint.zero
    private var startIndex = 0

    /// The text the drag selects in (`DragSwitch`): the flow under the press. The words stay
    /// in it, and a pointer outside it counts as its nearest edge.
    private(set) var flow: TextFlow?
    /// The flow and its lines from the press, given the picture's lines known so far.
    private var flowOf: ((CGPoint, [ScreenText.Line]) -> (flow: TextFlow, lines: [ScreenText.Line])?)?

    /// Starts a drag at `p`. `chain` is what the picker finds there; `container` the frame of
    /// the text container around it (`TextContainer`); `lines` gives the picture's text runs
    /// near a point, and `flow` the text flow from the press. False when no text is under `p`.
    func begin(at p: CGPoint, chain: ElementChain, container: CGRect?, lines: @escaping (CGPoint) -> [ScreenText.Line],
               flow: @escaping (CGPoint, [ScreenText.Line]) -> (flow: TextFlow, lines: [ScreenText.Line])?) -> Bool {
        start = p
        engine = nil
        self.flow = nil
        flowOf = flow
        pid = chain.pid
        // The smallest elements first: the text under the press, or the field that holds it.
        let elements = chain.elements.prefix(3).enumerated().compactMap { i, e in e.map { (i, $0) } }
        let hit = OwnAccessibility.run(pid: pid) { () -> (Int, AXUIElement, NSString, Int)? in
            for (k, e) in elements { if let (text, i) = Self.rangesHit(e, at: p) { return (k, e, text, i) } }
            return nil
        }
        // Text ranges select in one element: when the container holds more than it (a message
        // of paragraphs and list items), the picture's words run over all of it.
        if let (k, e, text, i) = hit, container.map({ c in chain.frames[k].insetBy(dx: -4, dy: -4).contains(c) }) ?? true {
            engine = .ranges(e, text)
            startIndex = i
            // The element's text is the flow, as far as its window shows it.
            let frame = chain.frames[k]
            let shown = chain.window.isNull ? frame : frame.intersection(chain.window)
            let word = OwnAccessibility.run(pid: pid) { rangesRun(e, text: text, to: p) }?.lines.first
            let bounds = shown.isNull ? frame : shown
            // Prose: the element holds more than one line (a text view, not a one-line field).
            self.flow = TextFlow(bounds: bounds, startWord: word, prose: bounds.height > 2 * (word?.height ?? 16))
            return true
        }
        let found = lines(p)
        guard TextLayout.line(at: p, in: found) != nil else { return false }
        engine = .picture(found, lines)
        self.flow = flow(p, found)?.flow
        return true
    }

    /// The words from the press to `q`, in the flow; a `q` outside the flow counts as its
    /// nearest edge.
    func extend(to q: CGPoint) -> TextRun? {
        switch engine {
        case .ranges(let e, let text):
            let c = clamped(q)
            return OwnAccessibility.run(pid: pid) { rangesRun(e, text: text, to: c) }
        case .picture(let known, let more):
            var lines = known
            for l in more(q) where !lines.contains(where: { $0.frame.isSame(as: l.frame) }) { lines.append(l) }
            engine = .picture(lines, more)
            // The flow grows as more of the screen's text is known.
            let found = flowOf?(start, lines)
            if let found { flow = found.flow }
            return Self.pictureRun(found?.lines ?? lines, from: start, to: clamped(q), markers: flow?.markers ?? [])
        case nil: return nil
        }
    }

    /// `q` moved onto the flow's bounds, just inside.
    private func clamped(_ q: CGPoint) -> CGPoint {
        guard let b = flow?.bounds, !b.isNull, b.width > 2, b.height > 2 else { return q }
        return CGPoint(x: min(max(q.x, b.minX + 1), b.maxX - 1), y: min(max(q.y, b.minY + 1), b.maxY - 1))
    }

    func end() {
        engine = nil
        flow = nil
        flowOf = nil
    }

    // MARK: Accessibility text ranges

    /// The element's text and the index under `p`, when its text ranges answer for `p`: the
    /// character at the index must be where `p` is. Chromium's static text has the attributes
    /// but answers 0 everywhere, and a Finder name field answers with empty bounds.
    private static func rangesHit(_ e: AXUIElement, at p: CGPoint) -> (NSString, Int)? {
        var names: CFArray?
        guard AXUIElementCopyParameterizedAttributeNames(e, &names) == .success,
              let n = names as? [String], n.contains("AXRangeForPosition"), n.contains("AXBoundsForRange"),
              let text = string(e, kAXValueAttribute) ?? string(e, kAXTitleAttribute), text.length > 0,
              let i = index(e, at: p), i < text.length,
              let box = bounds(e, NSRange(location: i, length: 1)), box.insetBy(dx: -4, dy: -3).contains(p)
        else { return nil }
        return (text, i)
    }

    private func rangesRun(_ e: AXUIElement, text: NSString, to q: CGPoint) -> TextRun? {
        let j = Self.index(e, at: q) ?? startIndex
        var lo = min(startIndex, j), hi = min(text.length, max(startIndex, j) + 1)
        // Whole words: out to the spaces on either side.
        let space = CharacterSet.whitespacesAndNewlines
        func isSpace(_ k: Int) -> Bool { UnicodeScalar(text.character(at: k)).map(space.contains) ?? false }
        while lo > 0, !isSpace(lo - 1) { lo -= 1 }
        while hi < text.length, !isSpace(hi) { hi += 1 }
        while lo < hi, isSpace(lo) { lo += 1 }
        while hi > lo, isSpace(hi - 1) { hi -= 1 }
        guard hi > lo, let first = Self.line(e, of: lo), let last = Self.line(e, of: hi - 1) else { return nil }
        var boxes: [CGRect] = []
        for l in first...min(last, first + 400) {
            guard let r = Self.range(e, line: l) else { continue }
            var a = max(lo, r.location), b = min(hi, r.location + r.length)
            while b > a, isSpace(b - 1) { b -= 1 }
            while a < b, isSpace(a) { a += 1 }
            if b > a, let box = Self.bounds(e, NSRange(location: a, length: b - a)), box.width > 0 { boxes.append(box) }
        }
        guard !boxes.isEmpty else { return nil }
        return TextRun(lines: boxes, text: text.substring(with: NSRange(location: lo, length: hi - lo)), fromPicture: false)
    }

    private static func string(_ e: AXUIElement, _ name: String) -> NSString? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success else { return nil }
        return v as? NSString
    }

    private static func param(_ e: AXUIElement, _ name: String, _ arg: CFTypeRef) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyParameterizedAttributeValue(e, name as CFString, arg, &v) == .success ? v : nil
    }

    private static func index(_ e: AXUIElement, at p: CGPoint) -> Int? {
        var point = p
        guard let arg = AXValueCreate(.cgPoint, &point), let v = param(e, "AXRangeForPosition", arg) else { return nil }
        var r = CFRange()
        guard AXValueGetValue(v as! AXValue, .cfRange, &r) else { return nil }
        return r.location
    }

    private static func bounds(_ e: AXUIElement, _ r: NSRange) -> CGRect? {
        var cf = CFRange(location: r.location, length: r.length)
        guard let arg = AXValueCreate(.cfRange, &cf), let v = param(e, "AXBoundsForRange", arg) else { return nil }
        var box = CGRect.zero
        guard AXValueGetValue(v as! AXValue, .cgRect, &box), box.height > 0 else { return nil }
        return box
    }

    private static func line(_ e: AXUIElement, of i: Int) -> Int? {
        (param(e, "AXLineForIndex", i as CFNumber) as? NSNumber)?.intValue
    }

    private static func range(_ e: AXUIElement, line l: Int) -> NSRange? {
        guard let v = param(e, "AXRangeForLine", l as CFNumber) else { return nil }
        var r = CFRange()
        guard AXValueGetValue(v as! AXValue, .cfRange, &r) else { return nil }
        return NSRange(location: r.location, length: r.length)
    }

    // MARK: The picture's words

    /// Words that are a list's bullet.
    static let bullets: Set<String> = ["•", "◦", "▪", "▫", "‣", "●", "○", "■", "□", "·"]

    /// The words from the one under `p` to the one at `q`, over the picture's lines. The lines
    /// in between are those of the column: between the two rows and across the start line's
    /// span or `q`, in reading order (top to bottom, then left to right). List markers are left
    /// out: the words in `markers` (from Accessibility), and a bullet read as a line's first word.
    static func pictureRun(_ lines: [ScreenText.Line], from p: CGPoint, to q: CGPoint, markers: [CGRect] = []) -> TextRun? {
        guard let k0 = TextLayout.line(at: p, in: lines) else { return nil }
        let startLine = lines[k0]
        let x0 = min(startLine.frame.minX, q.x), x1 = max(startLine.frame.maxX, q.x)
        func before(_ a: CGRect, _ b: CGRect) -> Bool {
            abs(a.midY - b.midY) < min(a.height, b.height) / 2 ? a.minX < b.minX : a.midY < b.midY
        }
        let end = TextLayout.line(at: q, in: lines)
        let forward = end.map { before(startLine.frame, lines[$0].frame) || $0 == k0 } ?? (q.y >= startLine.frame.midY)
        let (top, bottom) = forward ? (startLine.frame.minY, q.y) : (q.y, startLine.frame.maxY)
        var picked = lines.indices.filter { i in
            let f = lines[i].frame
            guard i == k0 || i == end || (f.maxX > x0 && f.minX < x1) else { return false }
            return f.maxY > top && f.minY < bottom || i == k0 || i == end
        }
        picked.sort { before(lines[$0].frame, lines[$1].frame) }
        guard let s = picked.firstIndex(of: k0) else { return nil }
        let last = end.flatMap { picked.firstIndex(of: $0) }
        let span = forward ? Array(picked[s...(last ?? picked.count - 1)]) : Array(picked[(last ?? 0)...s])
        guard !span.isEmpty else { return nil }
        var boxes: [CGRect] = [], parts: [String] = [], whole: [CGRect] = []
        for (n, i) in span.enumerated() {
            let line = lines[i]
            guard !line.words.isEmpty else { continue }
            let names = line.wordTexts.count == line.words.count ? line.wordTexts : line.words.map { _ in "" }
            var a = 0, b = line.words.count - 1
            let isFirst = n == 0, isLast = n == span.count - 1
            // The press holds one end, `q` the other; a line between them is whole.
            if forward {
                if isFirst { a = TextLayout.word(at: p, in: line) ?? 0 }
                if isLast, i == end { b = TextLayout.word(at: q, in: line) ?? b }
            } else {
                if isLast { b = TextLayout.word(at: p, in: line) ?? b }
                if isFirst, i == end { a = TextLayout.word(at: q, in: line) ?? 0 }
            }
            if a > b { swap(&a, &b) }
            let kept = (a...b).filter { w in
                let c = CGPoint(x: line.words[w].midX, y: line.words[w].midY)
                if markers.contains(where: { $0.insetBy(dx: -2, dy: -2).contains(c) }) { return false }
                return !(w == 0 && line.words.count > 1 && bullets.contains(names[w]))
            }
            guard !kept.isEmpty else { continue }
            boxes.append(kept.map { line.words[$0] }.reduce(CGRect.null) { $0.union($1) }.insetBy(dx: -1, dy: -1))
            parts.append(kept.map { names[$0] }.joined(separator: " "))
            whole.append(line.frame)
        }
        guard !boxes.isEmpty else { return nil }
        // A line that wraps on joins with a space, as in a paragraph: the next line is close
        // below, starts at about the same left edge, and this one is full (at least 70% of
        // the widest). Other lines (code, lists, a title and its subtitle) join with a line break.
        let widest = whole.map(\.width).max() ?? 0
        var text = parts[0]
        for n in whole.indices.dropFirst() {
            let u = whole[n - 1], l = whole[n]
            let wraps = l.minY - u.maxY < 0.6 * u.height && l.minY > u.midY
                && abs(l.minX - u.minX) <= max(u.height, 10) && u.width >= 0.7 * widest
            text += (wraps ? " " : "\n") + parts[n]
        }
        return TextRun(lines: boxes, text: text, fromPicture: true)
    }
}
