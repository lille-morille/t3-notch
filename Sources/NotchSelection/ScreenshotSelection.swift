import Foundation
import CoreGraphics

/// One frozen screenshot. All geometry is in top-left logical points, including
/// the origin of a secondary display. The caller supplies no DOM or AX hints.
public final class ScreenshotSelection {
    public enum Kind: String, Sendable {
        case text = "Text", control = "Control", container = "Container", area = "Area"
    }

    public struct Level: Sendable {
        public let kind: Kind
        public let frame: CGRect
        public let text: String?
        public let parts: [CGRect]?
    }

    public struct Pick: Sendable {
        public let levels: [Level]
        public let preferred: Int
        public var selected: Level { levels[preferred] }
    }

    /// One screen's picture at one pixel per point: colors and where the color steps.
    package struct EdgeMap {
        package let rect: CGRect
        package let w: Int
        package let h: Int
        package let rgb: [UInt8]
        package let edge: [Bool]
    }


    package let map: EdgeMap
    package let ink: InkMap?
    private let components: [CGRect]
    private let lines: [ScreenText.Line]
    private var seen: [UInt32]
    private var mark: UInt32 = 0

    /// Prepare once off the main thread. Calls to pick are serial on this instance.
    public convenience init?(image: CGImage, bounds: CGRect) {
        guard bounds.origin.x.isFinite, bounds.origin.y.isFinite,
              bounds.size.width >= 3, bounds.size.height >= 3,
              bounds.width * bounds.height <= 64 * 1024 * 1024 else { return nil }
        self.init(image: image, bounds: bounds, lines: ScreenText.lines(in: image, screen: bounds))
    }

    // The desktop picker streams OCR separately for a fast initial hover.
    package init?(image: CGImage, bounds: CGRect, lines: [ScreenText.Line]) {
        var outlines: [Bool] = []
        guard let map = Self.edgeMap(image, rect: bounds, outlines: &outlines) else { return nil }
        self.map = map
        self.components = Self.components(in: map, edges: outlines)
        self.ink = InkMap(image, screen: bounds)
        self.lines = lines
        self.seen = [UInt32](repeating: 0, count: map.w * map.h)
    }

    /// Reuse this pass for routing and accessibility descriptions.
    public var recognizedText: [(frame: CGRect, text: String)] {
        lines.map { ($0.frame, $0.text) }
    }

    public func pick(at point: CGPoint) -> Pick? {
        let band = CGRect(x: map.rect.minX, y: point.y - 150, width: map.rect.width, height: 300)
        return pick(at: point, within: map.rect, lines: lines.filter { $0.frame.intersects(band) })
    }

    package func pick(at p: CGPoint, within outer: CGRect, lines: [ScreenText.Line]) -> Pick? {
        guard map.rect.contains(p), outer.contains(p) else { return nil }
        let words = lines.flatMap(\.words)
        let boxes = components.filter { box in
            box.contains(p) && outer.insetBy(dx: -1, dy: -1).contains(box)
                && !box.isSame(as: outer) && !words.contains { word in
                    // OCR includes whitespace and sometimes spans several adjacent
                    // symbols. Only reject if the edge would slice through actual ink.
                    guard SelectGeometry.cuts(box, word) else { return false }
                    return SelectGeometry.cuts(box, ink?.tight(word) ?? word)
                }
        }
        // A label and an icon belong to the same compact control. Larger
        // panels are parents, so a tap on prose still starts on the text.
        let control = boxes.first.flatMap { $0.height <= 76 && $0.width >= $0.height * 0.65 ? $0 : nil }
        var levels: [Level] = []
        var preferred = 0
        if let text = textLevels(at: p, lines: lines, within: control ?? outer, map: map) {
            levels = text.levels.enumerated().map { i, value in
                Level(kind: .text, frame: value.0, text: value.1, parts: text.parts[i])
            }
            preferred = text.preferred
        } else if control == nil {
            let local = CGPoint(x: p.x - map.rect.minX, y: p.y - map.rect.minY)
            let parts = self.parts(in: map, at: local)
                .map { $0.offsetBy(dx: map.rect.minX, dy: map.rect.minY) }
                .filter { part in
                    outer.insetBy(dx: -1, dy: -1).contains(part) && area(part) < area(outer) * 0.6
                        && !words.contains { SelectGeometry.cuts(part, $0) && SelectGeometry.cuts(part, ink?.tight($0) ?? $0) }
                }
            levels = parts.map { Level(kind: .area, frame: $0, text: nil, parts: nil) }
            preferred = parts.firstIndex { min($0.width, $0.height) >= 14 } ?? max(0, parts.count - 1)
        }
        for box in boxes {
            if let last = levels.last {
                guard box.insetBy(dx: -2, dy: -2).contains(last.frame),
                      SelectGeometry.iou(box, last.frame) < 0.88 else { continue }
            }
            // Long address and search fields in the top toolbar are often
            // picked for their text. Keep the whole field one step above it.
            let toolbarText = box.width > box.height * 8 && box.midY < map.rect.minY + map.rect.height * 0.1
                && levels.indices.contains(preferred) && levels[preferred].kind == .text
            if box == control && !toolbarText { preferred = levels.count }
            let label = lines.filter { box.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
                .map(\.text).joined(separator: " ")
            levels.append(Level(kind: box == control ? .control : .container, frame: box,
                                text: label.isEmpty ? nil : label, parts: nil))
        }
        return levels.isEmpty ? nil : Pick(levels: levels, preferred: preferred)
    }

    /// The text unit under `p` in a coarse pick: the word, the line, the paragraph and a pill
    /// around the line, smallest first, and the one that wins. Nil when no text is under `p`.
    private func textLevels(at p: CGPoint, lines: [ScreenText.Line], within outer: CGRect,
                            map: EdgeMap) -> (levels: [(CGRect, String)], preferred: Int, parts: [Int: [CGRect]])? {
        let inside = TextLayout.runs(lines.filter { outer.insetBy(dx: -2, dy: -2).contains($0.frame) }, ink: ink)
        guard let k = TextLayout.line(at: p, in: inside) else { return nil }
        let line = inside[k]
        let boxes = line.words
        var levels: [(CGRect, String)] = []
        var parts: [Int: [CGRect]] = [:]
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
                unitLevel = levels.count - 1
            }
        }
        func box(of l: ScreenText.Line) -> CGRect { l.frame.insetBy(dx: -1, dy: -1) }
        let lineBox = box(of: line)
        levels.append((lineBox, line.text))
        var preferred = levels.count - 1
        let para = TextLayout.paragraph(around: k, in: inside) { self.inkColor(in: $0, map: map) }
        if para.count > 1 {
            levels.append((para.map { box(of: inside[$0]) }.reduce(CGRect.null) { $0.union($1) },
                           para.map { inside[$0].text }.joined(separator: " ")))
            preferred = levels.count - 1
        } else if let pill = pill(around: lineBox, map: map), outer.insetBy(dx: -1, dy: -1).contains(pill) {
            levels.append((pill, line.text))
            preferred = levels.count - 1
        }
        return (levels, unitLevel ?? preferred, parts)
    }

    /// The average color of the ink in `r`, at one pixel per point: the pixels most unlike the
    /// background (the most common color along the box's edge), so thin and bold glyphs of
    /// one color match.
    package func inkColor(in r: CGRect, map m: EdgeMap) -> [Int]? {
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
    package func pill(around r: CGRect, map m: EdgeMap) -> CGRect? {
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

    /// The picture at one pixel per point, and where any color channel steps by more than 18
    /// to the next pixel right or below.
    private static func edgeMap(_ image: CGImage, rect: CGRect, outlines: inout [Bool]) -> EdgeMap? {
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
        outlines = [Bool](repeating: false, count: w * h)
        px.withUnsafeBufferPointer { c in
            for y in 0..<(h - 1) {
                for x in 0..<(w - 1) {
                    let i = (y * w + x) * 4, right = i + 4, below = i + w * 4
                    var step = 0
                    for k in 0..<3 {
                        let v = Int(c[i + k])
                        step = max(step, abs(v - Int(c[right + k])), abs(v - Int(c[below + k])))
                    }
                    if step > 8 { outlines[y * w + x] = true }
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

private extension CGRect {
    /// True when the two frames look the same on screen (less than 2pt apart on each side).
    func isSame(as o: CGRect) -> Bool {
        abs(minX - o.minX) < 2 && abs(minY - o.minY) < 2 && abs(width - o.width) < 2 && abs(height - o.height) < 2
    }
}
