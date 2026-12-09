import AppKit
import Vision

// Text in the screen's picture: Vision's text recognition (run on this Mac only), the ink of
// each word, and how lines make up a paragraph. The picker uses it where Accessibility has no
// text (an image, a canvas, an app whose tree stays off); the eval uses it to find boxes that
// cut a word.

/// Vision's text recognition, run on this Mac only.
enum ScreenText {
    struct Line {
        let frame: CGRect
        let text: String
        /// A box per word, and its text.
        let words: [CGRect]
        var wordTexts: [String] = []
    }

    /// The text lines in `image` (which shows `screen`), with a box per word, in global points.
    static func lines(in image: CGImage, screen: CGRect, fast: Bool = false, region: CGRect? = nil) -> [Line] {
        var image = image, screen = screen
        if let region {
            // Only the region's pixels: Vision's time grows with the picture it reads.
            let r = region.intersection(screen)
            let scale = CGFloat(image.width) / screen.width
            let px = CGRect(x: (r.minX - screen.minX) * scale, y: (r.minY - screen.minY) * scale,
                            width: r.width * scale, height: r.height * scale).integral
            guard !r.isNull, r.width >= 8, r.height >= 8, let part = image.cropping(to: px) else { return [] }
            image = part
            screen = CGRect(x: screen.minX + px.minX / scale, y: screen.minY + px.minY / scale,
                            width: px.width / scale, height: px.height / scale)
        }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = fast ? .fast : .accurate
        request.usesLanguageCorrection = false
        try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        func toScreen(_ n: CGRect) -> CGRect {
            CGRect(x: screen.minX + n.minX * screen.width, y: screen.minY + (1 - n.maxY) * screen.height,
                   width: n.width * screen.width, height: n.height * screen.height)
        }
        return (request.results ?? []).compactMap { obs in
            guard let top = obs.topCandidates(1).first else { return nil }
            let s = top.string
            var words: [CGRect] = [], texts: [String] = []
            var i = s.startIndex
            while i < s.endIndex {
                guard let start = s[i...].firstIndex(where: { !$0.isWhitespace }) else { break }
                let end = s[start...].firstIndex(where: \.isWhitespace) ?? s.endIndex
                if let b = try? top.boundingBox(for: start..<end)?.boundingBox {
                    words.append(toScreen(b))
                    texts.append(String(s[start..<end]))
                }
                i = end
            }
            return Line(frame: toScreen(obs.boundingBox), text: s, words: words, wordTexts: texts)
        }
    }
}

/// The screen's picture in gray at full resolution, to find the ink in a box: the pixels that
/// differ from the box's background (its most common gray along the edge).
struct InkMap {
    let gray: [UInt8]
    let w: Int, h: Int
    let scale: CGFloat
    let screen: CGRect

    init?(_ image: CGImage, screen: CGRect) {
        let w = image.width, h = image.height
        guard w > 0, h > 0, screen.width > 0 else { return nil }
        self.w = w; self.h = h
        scale = CGFloat(w) / screen.width
        self.screen = screen
        var px = [UInt8](repeating: 0, count: w * h)
        let ok = px.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        gray = px
    }

    /// The runs of ink across `r`, left to right, split where no ink shows for more than
    /// `minGap` points, each as tall as its ink. The background is the most common gray along
    /// the box's edge.
    func segments(in r: CGRect, minGap: CGFloat) -> [CGRect] {
        let x0 = max(0, Int(((r.minX - screen.minX) * scale).rounded(.down))), x1 = min(w - 1, Int(((r.maxX - screen.minX) * scale).rounded(.up)))
        let y0 = max(0, Int(((r.minY - screen.minY) * scale).rounded(.down))), y1 = min(h - 1, Int(((r.maxY - screen.minY) * scale).rounded(.up)))
        guard x1 > x0 + 1, y1 > y0 + 1 else { return [] }
        var counts = [Int](repeating: 0, count: 32)
        for x in x0...x1 { counts[Int(gray[y0 * w + x]) / 8] += 1; counts[Int(gray[y1 * w + x]) / 8] += 1 }
        for y in y0...y1 { counts[Int(gray[y * w + x0]) / 8] += 1; counts[Int(gray[y * w + x1]) / 8] += 1 }
        let bg = (counts.indices.max { counts[$0] < counts[$1] } ?? 0) * 8 + 4
        var out: [CGRect] = []
        var start: Int?, last = 0, top = Int.max, bottom = -1
        let gap = Int((minGap * scale).rounded())
        func close() {
            guard let s = start else { return }
            out.append(CGRect(x: screen.minX + CGFloat(s) / scale, y: screen.minY + CGFloat(top) / scale,
                              width: CGFloat(last - s + 1) / scale, height: CGFloat(bottom - top + 1) / scale))
            start = nil; top = .max; bottom = -1
        }
        for x in x0...x1 {
            var colTop = -1, colBottom = -1
            for y in y0...y1 where abs(Int(gray[y * w + x]) - bg) > 48 {
                if colTop < 0 { colTop = y }
                colBottom = y
            }
            guard colTop >= 0 else { continue }
            if start != nil, x - last - 1 > gap { close() }
            if start == nil { start = x }
            last = x
            top = min(top, colTop); bottom = max(bottom, colBottom)
        }
        close()
        return out
    }

    /// The box of the ink inside `r` (grown by 2 pt), in global points, or nil when there is none.
    func tight(_ r: CGRect) -> CGRect? {
        let g = r.insetBy(dx: -2, dy: -2)
        let x0 = max(0, Int(((g.minX - screen.minX) * scale).rounded(.down))), x1 = min(w - 1, Int(((g.maxX - screen.minX) * scale).rounded(.up)))
        let y0 = max(0, Int(((g.minY - screen.minY) * scale).rounded(.down))), y1 = min(h - 1, Int(((g.maxY - screen.minY) * scale).rounded(.up)))
        guard x1 > x0 + 1, y1 > y0 + 1 else { return nil }
        var counts = [Int](repeating: 0, count: 32)
        for x in x0...x1 { counts[Int(gray[y0 * w + x]) / 8] += 1; counts[Int(gray[y1 * w + x]) / 8] += 1 }
        for y in y0...y1 { counts[Int(gray[y * w + x0]) / 8] += 1; counts[Int(gray[y * w + x1]) / 8] += 1 }
        let bg = (counts.indices.max { counts[$0] < counts[$1] } ?? 0) * 8 + 4
        var bx0 = Int.max, bx1 = -1, by0 = Int.max, by1 = -1
        for y in y0...y1 {
            for x in x0...x1 where abs(Int(gray[y * w + x]) - bg) > 48 {
                bx0 = min(bx0, x); bx1 = max(bx1, x); by0 = min(by0, y); by1 = max(by1, y)
            }
        }
        guard bx1 >= bx0, by1 >= by0 else { return nil }
        // Vision's word box often takes in a glyph of the next word: split the ink at gaps as
        // wide as a space (a fifth of the ink's height) and keep the widest group.
        func inked(_ x: Int) -> Bool { (by0...by1).contains { abs(Int(gray[$0 * w + x]) - bg) > 48 } }
        let space = max(2, (by1 - by0 + 1) / 5)
        var groups: [(Int, Int)] = []
        var start: Int?, last = bx0, gap = 0
        for x in bx0...bx1 {
            if inked(x) {
                if start == nil { start = x } else if gap >= space { groups.append((start!, last)); start = x }
                last = x; gap = 0
            } else { gap += 1 }
        }
        if let start { groups.append((start, last)) }
        if let widest = groups.max(by: { $0.1 - $0.0 < $1.1 - $1.0 }) {
            bx0 = widest.0; bx1 = widest.1
            by0 = Int.max; by1 = -1
            for y in y0...y1 {
                for x in bx0...bx1 where abs(Int(gray[y * w + x]) - bg) > 48 { by0 = min(by0, y); by1 = max(by1, y) }
            }
        }
        return CGRect(x: screen.minX + CGFloat(bx0) / scale, y: screen.minY + CGFloat(by0) / scale,
                      width: CGFloat(bx1 - bx0 + 1) / scale, height: CGFloat(by1 - by0 + 1) / scale)
    }
}


/// How recognized lines make up the text unit under a point.
enum TextLayout {
    /// Vision's lines as runs of text, cut by their ink (`ink`): a line splits where the gap
    /// between two glyphs is wider than 0.8 of its height (separate items on one row: a menu
    /// bar's icons and clock, the links of a page's header), and its words are the ink between
    /// gaps of a fifth of its height. A lone symbol at the start or end (an icon Vision reads as
    /// "•" or ">") is dropped. Without the ink, Vision's boxes as they are.
    static func runs(_ lines: [ScreenText.Line], ink: InkMap?) -> [ScreenText.Line] {
        lines.flatMap { line -> [ScreenText.Line] in
            let texts = line.wordTexts.count == line.words.count ? line.wordTexts : line.words.map { _ in "" }
            guard let ink else { return [line] }
            let h = line.frame.height
            let glyphs = ink.segments(in: line.frame.insetBy(dx: -2, dy: 0), minGap: 0)
            guard !glyphs.isEmpty else { return [line] }
            func group(_ boxes: [CGRect], gap: CGFloat) -> [[CGRect]] {
                var out: [[CGRect]] = [[boxes[0]]]
                for b in boxes.dropFirst() {
                    if b.minX - out[out.count - 1].last!.maxX > gap { out.append([b]) } else { out[out.count - 1].append(b) }
                }
                return out
            }
            func union(_ boxes: [CGRect]) -> CGRect { boxes.reduce(CGRect.null) { $0.union($1) } }
            func symbol(_ s: String) -> Bool { s.count == 1 && !s.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) } }
            return group(glyphs, gap: 0.8 * h).compactMap { item -> ScreenText.Line? in
                let span = union(item)
                var names = line.words.indices.filter { span.insetBy(dx: -2, dy: -4).contains(CGPoint(x: line.words[$0].midX, y: span.midY)) }
                    .map { texts[$0] }
                var words = group(item, gap: max(1.5, 0.2 * h)).map(union)
                if names.count > 1, symbol(names[0]), words.count > 1 { names.removeFirst(); words.removeFirst() }
                if names.count > 1, symbol(names[names.count - 1]), words.count > 1 { names.removeLast(); words.removeLast() }
                guard !names.isEmpty else { return nil }
                if words.count != names.count {
                    // Glyphs and words do not pair up: one box per word, by its share of the text.
                    let all = union(words)
                    let total = max(1, names.map(\.count).reduce(0, +) + names.count - 1)
                    var x = all.minX
                    words = names.map { n in
                        let w = all.width * CGFloat(n.count) / CGFloat(total)
                        defer { x += w + all.width / CGFloat(total) }
                        return CGRect(x: x, y: all.minY, width: w, height: all.height)
                    }
                }
                return ScreenText.Line(frame: union(words), text: names.joined(separator: " "), words: words, wordTexts: names)
            }
        }
    }

    /// The line under `p`, if any (its box grown a little, as Vision's boxes are tight).
    static func line(at p: CGPoint, in lines: [ScreenText.Line]) -> Int? {
        let hits = lines.indices.filter { lines[$0].frame.insetBy(dx: -2, dy: -2).contains(p) }
        return hits.min { lines[$0].frame.height < lines[$1].frame.height }
    }

    /// The word of `line` under `p`, if any.
    static func word(at p: CGPoint, in line: ScreenText.Line) -> Int? {
        line.words.indices.first { line.words[$0].insetBy(dx: -1.5, dy: -2).contains(p) }
            ?? line.words.indices.min { abs(line.words[$0].midX - p.x) < abs(line.words[$1].midX - p.x) }
    }

    /// The lines of the paragraph that holds line `k`, top to bottom. Two lines are one
    /// paragraph when they are of about one size, close (a gap of at most half a line), start
    /// at about one place, have ink of about one color (`color`), and the upper one is full
    /// (at least 70% of the wider one): code and lists, whose lines vary, stay lines.
    static func paragraph(around k: Int, in lines: [ScreenText.Line], color: (CGRect) -> [Int]?) -> [Int] {
        var block = [k]
        let debug = ProcessInfo.processInfo.environment["SELECT_TEXT_DEBUG"] != nil
        func joins(_ upper: ScreenText.Line, _ lower: ScreenText.Line) -> Bool {
            let ok = joinsWhy(upper, lower)
            if debug { print("join \"\(upper.text.prefix(24))\" \(upper.frame) + \"\(lower.text.prefix(24))\" \(lower.frame): \(ok)") }
            return ok == "yes"
        }
        func joinsWhy(_ upper: ScreenText.Line, _ lower: ScreenText.Line) -> String {
            let a = upper.frame, b = lower.frame
            let h = min(a.height, b.height)
            guard max(a.height, b.height) / max(h, 1) <= 1.35 else { return "size" }
            let gap = b.minY - a.maxY
            guard gap >= -h * 0.3, gap <= h * 0.5 else { return "gap" }
            guard abs(a.minX - b.minX) <= max(h, 10) else { return "start" }
            guard a.width >= 0.7 * max(a.width, b.width) else { return "short" }
            if let ca = color(a), let cb = color(b), zip(ca, cb).map({ abs($0 - $1) }).reduce(0, +) > 90 { return "color" }
            // A comment beside code, and a column of numbers, are not one paragraph.
            func comment(_ s: String) -> Bool { ["//", "#", "/*", "*", "--", ";"].contains { s.hasPrefix($0) } }
            guard comment(upper.text) == comment(lower.text) else { return "comment" }
            func number(_ s: String) -> Bool { !s.isEmpty && s.allSatisfy { $0.isNumber || $0 == "." } }
            guard !number(upper.text), !number(lower.text) else { return "number" }
            return "yes"
        }
        func next(after i: Int, below: Bool) -> Int? {
            let f = lines[i].frame
            return lines.indices.filter { j in
                j != i && !block.contains(j) && (below ? lines[j].frame.midY > f.maxY - 1 : lines[j].frame.midY < f.minY + 1)
                    && min(f.maxX, lines[j].frame.maxX) - max(f.minX, lines[j].frame.minX) > 0.3 * min(f.width, lines[j].frame.width)
            }.min { abs(lines[$0].frame.midY - f.midY) < abs(lines[$1].frame.midY - f.midY) }
        }
        while block.count < 40, let up = next(after: block[0], below: false), joins(lines[up], lines[block[0]]) { block.insert(up, at: 0) }
        while block.count < 40, let down = next(after: block[block.count - 1], below: true), joins(lines[block[block.count - 1]], lines[down]) {
            block.append(down)
        }
        return block
    }
}

/// Overlap and cuts between boxes, for the picker and its eval.
enum SelectGeometry {
    static func area(_ r: CGRect) -> Double { r.isNull || r.isEmpty ? 0 : Double(r.width * r.height) }

    /// Intersection over union.
    static func iou(_ a: CGRect, _ b: CGRect) -> Double {
        let i = area(a.intersection(b))
        let u = area(a) + area(b) - i
        return u > 0 ? i / u : 0
    }

    /// The box's edge runs through the word's ink: it holds some of it (more than 1.5 pt in from
    /// its edge), not all of it (with 1.5 pt to spare).
    static func cuts(_ box: CGRect, _ word: CGRect) -> Bool {
        word.intersects(box.insetBy(dx: 1.5, dy: 1.5)) && !box.insetBy(dx: -1.5, dy: -1.5).contains(word)
    }
}
