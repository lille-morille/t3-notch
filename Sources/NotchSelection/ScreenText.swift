import Foundation
import CoreGraphics
import Vision

// Text in the screen's picture: Vision's text recognition (run on device), the ink of
// each word, and how lines make up a paragraph. The picker uses it where Accessibility has no
// text (an image, a canvas, an app whose tree stays off); the eval uses it to find boxes that
// cut a word.

/// Vision's text recognition, run on device.
package enum ScreenText {
    package struct Line: Sendable {
        package let frame: CGRect
        package let text: String
        /// A box per word, and its text.
        package let words: [CGRect]
        package var wordTexts: [String] = []
        package init(frame: CGRect, text: String, words: [CGRect], wordTexts: [String] = []) {
            self.frame = frame
            self.text = text
            self.words = words
            self.wordTexts = wordTexts
        }
    }

    /// All the text in `image`, line by line (accurate recognition, no language correction).
    package static func text(in image: CGImage) -> String? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// The text lines in `image` (which shows `screen`), with a box per word, in global points.
    package static func lines(in image: CGImage, screen: CGRect, fast: Bool = false, region: CGRect? = nil) -> [Line] {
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
package struct InkMap {
    let gray: [UInt8]
    let w: Int, h: Int
    let scale: CGFloat
    let screen: CGRect

    package init?(_ image: CGImage, screen: CGRect) {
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
    package func tight(_ r: CGRect) -> CGRect? {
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
            // The 2 pt margin can take in the descenders of the line above or the ascenders of
            // the line below: keep only the bands of rows (split at rows with no ink) that
            // reach into `r` itself.
            let ry0 = Int(((r.minY - screen.minY) * scale).rounded(.down)), ry1 = Int(((r.maxY - screen.minY) * scale).rounded(.up))
            by0 = Int.max; by1 = -1
            var band: (Int, Int)?
            func keep(_ b: (Int, Int)) { if b.1 >= ry0, b.0 <= ry1 { by0 = min(by0, b.0); by1 = max(by1, b.1) } }
            for y in y0...y1 {
                if (bx0...bx1).contains(where: { abs(Int(gray[y * w + $0]) - bg) > 48 }) {
                    band = (band?.0 ?? y, y)
                } else if let b = band { keep(b); band = nil }
            }
            if let b = band { keep(b) }
            guard by1 >= by0 else { return nil }
        }
        return CGRect(x: screen.minX + CGFloat(bx0) / scale, y: screen.minY + CGFloat(by0) / scale,
                      width: CGFloat(bx1 - bx0 + 1) / scale, height: CGFloat(by1 - by0 + 1) / scale)
    }
}


/// How recognized lines make up the text unit under a point.
package enum TextLayout {
    /// Vision's lines as runs of text, cut by their ink (`ink`): a line splits where the gap
    /// between two glyphs is wider than 0.8 of its height (separate items on one row: a menu
    /// bar's icons and clock, the links of a page's header), and its words are the ink between
    /// gaps of a fifth of its height. A lone symbol at the start or end (an icon Vision reads as
    /// "•" or ">") is dropped. Without the ink, Vision's boxes as they are.
    package static func runs(_ lines: [ScreenText.Line], ink: InkMap?) -> [ScreenText.Line] {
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
                    let guess = names.map { n in
                        let w = all.width * CGFloat(n.count) / CGFloat(total)
                        defer { x += w + all.width / CGFloat(total) }
                        return CGRect(x: x, y: all.minY, width: w, height: all.height)
                    }
                    // More words read than the ink has (the fast pass splits a long word, such
                    // as a URL): the ink has no space there, so the names that fall on one ink
                    // word make that word, with no space between them.
                    let home = guess.map { g in words.indices.min { abs(words[$0].midX - g.midX) < abs(words[$1].midX - g.midX) }! }
                    if names.count > words.count, Set(home).count == words.count {
                        names = words.indices.map { j in names.indices.filter { home[$0] == j }.map { names[$0] }.joined() }
                    } else {
                        words = guess
                    }
                }
                return ScreenText.Line(frame: union(words), text: names.joined(separator: " "), words: words, wordTexts: names)
            }
        }
    }

    /// The line under `p`, if any (its box grown a little, as Vision's boxes are tight).
    package static func line(at p: CGPoint, in lines: [ScreenText.Line]) -> Int? {
        let hits = lines.indices.filter { lines[$0].frame.insetBy(dx: -2, dy: -2).contains(p) }
        return hits.min { lines[$0].frame.height < lines[$1].frame.height }
    }

    /// The word of `line` under `p`, if any.
    package static func word(at p: CGPoint, in line: ScreenText.Line) -> Int? {
        line.words.indices.first { line.words[$0].insetBy(dx: -1.5, dy: -2).contains(p) }
            ?? line.words.indices.min { abs(line.words[$0].midX - p.x) < abs(line.words[$1].midX - p.x) }
    }

    /// The lines of the paragraph that holds line `k`, top to bottom. Two lines are one
    /// paragraph when they are of about one size, close (a gap of at most half a line), start
    /// at about one place, have ink of about one color (`color`), and the upper one is full
    /// (at least 70% of the wider one): code and lists, whose lines vary, stay lines.
    package static func paragraph(around k: Int, in lines: [ScreenText.Line], color: (CGRect) -> [Int]?) -> [Int] {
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
            if !sharesInk(upper, lower) { return "color" }
            // A comment beside code, and a column of numbers, are not one paragraph.
            func comment(_ s: String) -> Bool { ["//", "#", "/*", "*", "--", ";"].contains { s.hasPrefix($0) } }
            guard comment(upper.text) == comment(lower.text) else { return "comment" }
            func number(_ s: String) -> Bool { !s.isEmpty && s.allSatisfy { $0.isNumber || $0 == "." } }
            guard !number(upper.text), !number(lower.text) else { return "number" }
            return "yes"
        }
        /// The ink colors of a line's words, each with the share of the words' width it covers.
        /// A whole line's color mixes its colors (a link beside body text), so lines compare
        /// by these instead.
        func palette(_ l: ScreenText.Line) -> [([Int], CGFloat)] {
            let total = l.words.map(\.width).reduce(0, +)
            guard total > 0 else { return color(l.frame).map { [($0, 1)] } ?? [] }
            var out: [([Int], CGFloat)] = []
            for word in l.words {
                guard let c = color(word) else { continue }
                if let i = out.firstIndex(where: { distance($0.0, c) <= 90 }) { out[i].1 += word.width / total } else { out.append((c, word.width / total)) }
            }
            return out
        }
        /// The two lines have a color in common: at least a tenth of each, and half of one (a
        /// line that is mostly a wrapped link still holds some of the body's text).
        func sharesInk(_ a: ScreenText.Line, _ b: ScreenText.Line) -> Bool {
            let pa = palette(a), pb = palette(b)
            guard !pa.isEmpty, !pb.isEmpty else { return true }
            return pa.contains { ca in pb.contains { cb in min(ca.1, cb.1) >= 0.1 && max(ca.1, cb.1) >= 0.5 && distance(ca.0, cb.0) <= 90 } }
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

extension TextLayout {
    /// The inline unit that holds word `w` of line `k`, when it is more than the word or wraps:
    /// a link, a mention, a code span. Its parts are one box per line it is on, and its text.
    ///
    /// - A URL (a word that starts with `http://`, `https://`, `www.` or holds `://`) runs to the
    ///   next space. When it ends its row and the row below starts with more URL characters of
    ///   the same ink color, it wraps on: that word is part of it, with no space between.
    /// - Else words of one ink color that differs from their line's text (a link's title, a
    ///   mention) are one unit, across a wrap too, joined with spaces.
    ///
    /// `color` gives the ink color of a box (nil when unknown).
    package static func inlineUnit(at k: Int, word w: Int, in lines: [ScreenText.Line],
                           color: (CGRect) -> [Int]?) -> (parts: [CGRect], text: String)? {
        func name(_ l: Int, _ i: Int) -> String {
            lines[l].wordTexts.indices.contains(i) ? lines[l].wordTexts[i] : ""
        }
        guard lines[k].words.indices.contains(w) else { return nil }
        let ink = color(lines[k].words[w])
        func same(_ r: CGRect) -> Bool {
            guard let ink, let c = color(r) else { return ink == nil }
            return distance(ink, c) <= 90
        }
        // Rows: the runs of one screen line (a line splits into runs at wide gaps).
        func row(of l: Int) -> [Int] {
            let f = lines[l].frame
            return lines.indices.filter { abs(lines[$0].frame.midY - f.midY) < min(f.height, lines[$0].frame.height) / 2 }
                .sorted { lines[$0].frame.minX < lines[$1].frame.minX }
        }
        func rowLeft(_ l: Int) -> CGFloat { row(of: l).map { lines[$0].frame.minX }.min() ?? lines[l].frame.minX }
        /// The row that a row wraps onto: just below, about one height, starting where it starts.
        func below(_ l: Int) -> Int? {
            let f = lines[l].frame, left = rowLeft(l)
            return lines.indices.filter { j in
                let g = lines[j].frame, h = min(f.height, g.height)
                return g.midY > f.maxY - 1 && g.minY - f.maxY <= 0.6 * h && max(f.height, g.height) / max(h, 1) <= 1.35
                    && abs(g.minX - left) <= max(h, 10)
            }.min { lines[$0].frame.minY < lines[$1].frame.minY }
        }
        func above(_ l: Int) -> Int? {
            let f = lines[l].frame
            let rows = lines.indices.filter { j in
                let g = lines[j].frame, h = min(f.height, g.height)
                return g.midY < f.minY + 1 && f.minY - g.maxY <= 0.6 * h && max(f.height, g.height) / max(h, 1) <= 1.35
                    && abs(rowLeft(j) - f.minX) <= max(h, 10)
            }
            guard let nearest = rows.max(by: { lines[$0].frame.maxY < lines[$1].frame.maxY }) else { return nil }
            return row(of: nearest).last // the run at the row's end
        }
        func endsRow(_ l: Int, _ i: Int) -> Bool { i == lines[l].words.count - 1 && row(of: l).last == l }
        func startsRow(_ l: Int, _ i: Int) -> Bool { i == 0 && row(of: l).first == l }

        // A URL, over its wraps.
        if urlChars(name(k, w)) {
            var chain = [(k, w)]
            while !urlStart(name(chain[0].0, chain[0].1)), startsRow(chain[0].0, chain[0].1),
                  let j = above(chain[0].0), let last = lines[j].words.indices.last,
                  urlChars(name(j, last)), same(lines[j].words[last]) {
                chain.insert((j, last), at: 0)
            }
            if urlStart(name(chain[0].0, chain[0].1)) {
                while chain.count < 8, endsRow(chain.last!.0, chain.last!.1), let j = below(chain.last!.0),
                      !lines[j].words.isEmpty, urlChars(name(j, 0)), !urlStart(name(j, 0)), same(lines[j].words[0]) {
                    chain.append((j, 0))
                }
                return (chain.map { lines[$0.0].words[$0.1].insetBy(dx: -1, dy: -1) },
                        chain.map { name($0.0, $0.1) }.joined())
            }
        }

        // Words of one color unlike their line's text.
        guard let ink, let main = color(lines[k].frame), distance(ink, main) > 90 else { return nil }
        var spans = [(k, w, w)] // line, first word, last word
        while spans[0].1 > 0, same(lines[spans[0].0].words[spans[0].1 - 1]) { spans[0].1 -= 1 }
        while spans[0].2 < lines[k].words.count - 1, same(lines[k].words[spans[0].2 + 1]) { spans[0].2 += 1 }
        while spans.count < 8, spans[0].1 == 0, startsRow(spans[0].0, 0), let j = above(spans[0].0),
              let last = lines[j].words.indices.last, same(lines[j].words[last]) {
            var first = last
            while first > 0, same(lines[j].words[first - 1]) { first -= 1 }
            spans.insert((j, first, last), at: 0)
            if first > 0 { break }
        }
        while spans.count < 8, endsRow(spans.last!.0, spans.last!.2), let j = below(spans.last!.0),
              !lines[j].words.isEmpty, same(lines[j].words[0]) {
            var last = 0
            while last < lines[j].words.count - 1, same(lines[j].words[last + 1]) { last += 1 }
            spans.append((j, 0, last))
            if last < lines[j].words.count - 1 { break }
        }
        // One whole line is the line's level already.
        if spans.count == 1, spans[0].1 == 0, spans[0].2 == lines[k].words.count - 1 { return nil }
        return (spans.map { lines[$0.0].words[$0.1...$0.2].reduce(CGRect.null) { $0.union($1) }.insetBy(dx: -1, dy: -1) },
                spans.map { s in (s.1...s.2).map { name(s.0, $0) }.joined(separator: " ") }.joined(separator: " "))
    }

    package static func urlStart(_ s: String) -> Bool {
        let l = s.lowercased()
        return l.hasPrefix("http://") || l.hasPrefix("https://") || l.hasPrefix("www.") || l.contains("://")
    }

    package static func urlChars(_ s: String) -> Bool {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~:/?#[]@!$&'()*+,;=%")
        return s.count >= 2 && s.unicodeScalars.allSatisfy(allowed.contains)
    }

    package static func distance(_ a: [Int], _ b: [Int]) -> Int { zip(a, b).map { abs($0 - $1) }.reduce(0, +) }
}

/// Overlap and cuts between boxes, for the picker and its eval.
package enum SelectGeometry {
    package static func area(_ r: CGRect) -> Double { r.isNull || r.isEmpty ? 0 : Double(r.width * r.height) }

    /// Intersection over union of two sets of boxes (the parts of a wrapped unit), each set's
    /// boxes apart from each other.
    package static func iou(_ a: [CGRect], _ b: [CGRect]) -> Double {
        let inter = a.flatMap { x in b.map { area(x.intersection($0)) } }.reduce(0, +)
        let union = a.map(area).reduce(0, +) + b.map(area).reduce(0, +) - inter
        return union > 0 ? inter / union : 0
    }

    /// Intersection over union.
    package static func iou(_ a: CGRect, _ b: CGRect) -> Double {
        let i = area(a.intersection(b))
        let u = area(a) + area(b) - i
        return u > 0 ? i / u : 0
    }

    /// The box's edge runs through the word's ink: it holds some of it (more than 1.5 pt in from
    /// its edge), not all of it (with 1.5 pt to spare).
    package static func cuts(_ box: CGRect, _ word: CGRect) -> Bool {
        word.intersects(box.insetBy(dx: 1.5, dy: 1.5)) && !box.insetBy(dx: -1.5, dy: -1.5).contains(word)
    }
}
