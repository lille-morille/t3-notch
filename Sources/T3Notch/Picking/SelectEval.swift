import NotchSelection
import AppKit

// The scored eval of select mode's picks. Each named point of a case that has an expected box
// is replayed with no live screen, and scored:
// - pass: the winning box overlaps the expected box (or an alternative) by at least `minIoU`
//   (intersection over union, default 0.7);
// - cut: the winning box's edge runs through a word's ink (words found by Vision's text
//   recognition, tightened to their ink), where the expected box's edge does not. A cut always
//   fails;
// - small: the winning box is inside the expected box and less than half of it;
// - big: the winning box holds the expected box and is too large;
// - miss: anything else;
// - text: the box passes, but the point expects a text (a link's full URL) and the pick carries
//   another.
// A unit that wraps (a link over two lines) is expected as its parts, one box per line, and the
// overlap is that of the two sets of boxes.
//
// `--select-eval [case dir ...] [--logic today|new] [--only name,name]` prints one table and
// quits. With no dirs it runs every case in `SelectCase.root`.
// `--select-inspect <case dir> [name ...]` prints the levels and the text near named points.
// `--select-expect <case dir> name=spec ...` sets expected boxes. A spec is one or more boxes
// joined by `|`, each `ax:N` (level N of the recorded chain), `line` or `word` (the text line or
// word under the point), `line+N` (the line and the N lines below it) or `x,y,w,h`, with an
// optional `@iou` at the end. `parts:B+B` expects a unit that wraps, each B `x,y,w,h` or
// `word@x,y` (the word at that point); `text:T` sets the text the pick should carry, and
// `text:words@x,y+x,y` the words read at those points joined with no space.
// `--select-add <case dir> name=x,y[:kind] from=point` adds a point with the Accessibility chain
// of another point (a second spot on the same element).
@MainActor
enum SelectEval {
    static func runIfAsked() {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--select-inspect"), args.indices.contains(i + 1) {
            inspect(URL(fileURLWithPath: args[i + 1]), names: Array(args[(i + 2)...]).filter { !$0.hasPrefix("--") })
            exit(0)
        }
        if let i = args.firstIndex(of: "--select-expect"), args.indices.contains(i + 1) {
            setExpect(URL(fileURLWithPath: args[i + 1]), specs: Array(args[(i + 2)...]).filter { $0.contains("=") })
            exit(0)
        }
        if let i = args.firstIndex(of: "--select-add"), args.indices.contains(i + 1) {
            addPoint(URL(fileURLWithPath: args[i + 1]), specs: Array(args[(i + 2)...]))
            exit(0)
        }
        if let i = args.firstIndex(of: "--select-ocr-time"), args.indices.contains(i + 1) {
            ocrTime(URL(fileURLWithPath: args[i + 1]))
            exit(0)
        }
        guard let i = args.firstIndex(of: "--select-eval") else { return }
        var dirs = args[(i + 1)...].prefix { !$0.hasPrefix("--") }.map { URL(fileURLWithPath: $0) }
        if dirs.isEmpty {
            dirs = ((try? FileManager.default.contentsOfDirectory(at: SelectCase.root, includingPropertiesForKeys: nil)) ?? [])
                .filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("case.json").path) }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
        let logic = Logic(rawValue: SelectCaseCapture.value(after: "--logic") ?? "today") ?? .today
        let only = SelectCaseCapture.value(after: "--only").map { Set($0.split(separator: ",").map(String.init)) }
        let rows = dirs.flatMap { run($0, logic: logic, only: only) }
        print(table(rows, logic: logic))
        exit(0)
    }

    /// `today`: the picker as it is, after the screen's text is read. `fast`: its first answer,
    /// with only the fast pass of the text around the pointer.
    enum Logic: String { case today, fast }

    struct Row {
        var caseName: String
        var point: String
        var kind: String
        var source: String
        var box: CGRect
        var iou: Double
        var result: String
        var ms: Double
    }

    // MARK: Scoring

    static func run(_ dir: URL, logic: Logic, only: Set<String>?) -> [Row] {
        guard let c = try? SelectCase.load(dir), let image = c.picture(in: dir) else {
            print("select-eval: cannot load \(dir.path)")
            return []
        }
        let points = c.points.filter { $0.expect != nil && (only == nil || only!.contains($0.name) || only!.contains(c.name)) }
        guard !points.isEmpty else { return [] }
        // Each word's ink, as Vision's word boxes run a few points past the glyphs.
        let ink = InkMap(image, screen: c.screen.rect)
        let words = ScreenText.lines(in: image, screen: c.screen.rect).flatMap(\.words).compactMap { ink?.tight($0) ?? $0 }
        let pick = Picker(c, image: image, logic: logic)
        return points.map { pt in
            let start = ContinuousClock.now
            let won = pick.at(pt)
            let ms = (ContinuousClock.now - start).seconds * 1000
            var row = Row(caseName: c.name, point: pt.name, kind: pt.kind ?? "", source: won.map { name(of: $0.source) } ?? "none",
                          box: won?.frame ?? .null, iou: 0, result: "miss", ms: ms)
            guard let won, let w = won.frame as CGRect? else { return row }
            let mine = won.boxes
            let targets: [[CGRect]] = [pt.parts.map { $0.map(\.rect) } ?? [pt.expect!.rect]] + (pt.alts ?? []).map { [$0.rect] }
            let bestSet = targets.max { SelectGeometry.iou(mine, $0) < SelectGeometry.iou(mine, $1) }!
            let best = bestSet.reduce(CGRect.null) { $0.union($1) }
            row.iou = SelectGeometry.iou(mine, bestSet)
            func plain(_ s: String) -> String { s.filter { !$0.isWhitespace } }
            if let cut = words.first(where: { word in mine.contains { cuts($0, word) } && !bestSet.contains { cuts($0, word) } }) {
                row.result = "cut"
                if ProcessInfo.processInfo.environment["SELECT_EVAL_DEBUG"] != nil { print("cut \(c.name)/\(pt.name): word \(cut), picked \(mine)") }
            } else if row.iou >= pt.minIoU ?? 0.7 {
                row.result = pt.text.map { plain($0) == plain(won.text ?? "") } ?? true ? "pass" : "text"
                if row.result == "text", ProcessInfo.processInfo.environment["SELECT_EVAL_DEBUG"] != nil {
                    print("text \(c.name)/\(pt.name): \(won.text ?? "none")")
                }
            } else if best.insetBy(dx: -2, dy: -2).contains(w) && area(w) < area(best) * 0.5 {
                row.result = "small"
            } else if w.insetBy(dx: -2, dy: -2).contains(best) {
                row.result = "big"
            }
            return row
        }
    }

    /// The pick at a point of one case, by today's logic or the new one.
    final class Picker {
        let c: SelectCase
        let logic: Logic
        let images = ImageSource()
        init(_ c: SelectCase, image: CGImage, logic: Logic) {
            self.c = c
            self.logic = logic
            images.waitsForText = true
            images.fastOnly = logic == .fast
            images.use([FrozenScreen(rect: c.screen.rect, image: image)])
        }
        func at(_ pt: SelectCase.Point) -> ReplayedPick.Level? {
            SelectReplay.today(c, pt, image: images).won
        }
    }

    static func name(of s: PickSource) -> String {
        switch s {
        case .ax: "Accessibility"
        case .dom: "page"
        case .vision: "segmentation"
        case .window: "fallback"
        case .ocr: "OCR"
        case .text: "selected text"
        case .region: "region"
        }
    }

    static func area(_ r: CGRect) -> Double { SelectGeometry.area(r) }
    static func iou(_ a: CGRect, _ b: CGRect) -> Double { SelectGeometry.iou(a, b) }
    static func cuts(_ box: CGRect, _ word: CGRect) -> Bool { SelectGeometry.cuts(box, word) }

    static func table(_ rows: [Row], logic: Logic) -> String {
        func pad(_ s: String, _ n: Int) -> String { s.count >= n ? String(s.prefix(n)) : s + String(repeating: " ", count: n - s.count) }
        func box(_ r: CGRect) -> String { r.isNull ? "-" : "\(Int(r.width))x\(Int(r.height)) at \(Int(r.minX)),\(Int(r.minY))" }
        var out = ["select-eval (\(logic.rawValue) logic)", ""]
        out.append([pad("case", 20), pad("point", 22), pad("kind", 16), pad("won", 14), pad("box", 24), pad("IoU", 5), "result"].joined(separator: " "))
        for r in rows {
            out.append([pad(r.caseName, 20), pad(r.point, 22), pad(r.kind, 16), pad(r.source, 14), pad(box(r.box), 24),
                        pad(String(format: "%.2f", r.iou), 5), r.result].joined(separator: " "))
        }
        let pass = rows.filter { $0.result == "pass" }.count
        let mean = rows.isEmpty ? 0 : rows.map(\.iou).reduce(0, +) / Double(rows.count)
        let counts = Dictionary(grouping: rows, by: \.result).mapValues(\.count).sorted { $0.key < $1.key }
            .map { "\($0.key) \($0.value)" }.joined(separator: ", ")
        let ms = rows.map(\.ms).sorted()
        let bySource = Dictionary(grouping: rows, by: \.source).sorted { $0.key < $1.key }
            .map { "\($0.key) \($0.value.filter { $0.result == "pass" }.count)/\($0.value.count)" }.joined(separator: ", ")
        out.append("")
        out.append("pass by source that won: \(bySource)")
        out.append("score: \(pass)/\(rows.count) pass, mean IoU \(String(format: "%.2f", mean)) (\(counts)); "
            + "replay median \(String(format: "%.1f", ms.isEmpty ? 0 : ms[ms.count / 2])) ms, max \(String(format: "%.1f", ms.last ?? 0)) ms")
        return out.joined(separator: "\n")
    }

    // MARK: Timing

    /// `--select-ocr-time <case dir>`: Vision's text recognition on the whole screen, on a
    /// 600x300 pt region and on a 300 pt band of the screen's width around each named point,
    /// fast and accurate, median of three runs.
    static func ocrTime(_ dir: URL) {
        guard let c = try? SelectCase.load(dir), let image = c.picture(in: dir) else { print("select-ocr-time: cannot load"); return }
        let screen = c.screen.rect
        func ms(_ work: () -> Int) -> (Double, Int) {
            var times: [Double] = [], n = 0
            for _ in 0..<3 {
                let start = ContinuousClock.now
                n = work()
                times.append((ContinuousClock.now - start).seconds * 1000)
            }
            return (times.sorted()[1], n)
        }
        _ = ScreenText.lines(in: image, screen: screen, fast: true) // load the models
        for fast in [true, false] {
            let (t, n) = ms { ScreenText.lines(in: image, screen: screen, fast: fast).count }
            print("ocr \(fast ? "fast" : "accurate") full screen \(Int(screen.width))x\(Int(screen.height)): \(Int(t)) ms, \(n) lines")
        }
        let named = c.points.filter { !$0.name.hasPrefix("g") || !$0.name.contains(",") }.prefix(8)
        for fast in [true, false] {
            var all: [Double] = []
            for pt in named {
                let region = CGRect(x: pt.x - 300, y: pt.y - 150, width: 600, height: 300)
                all.append(ms { ScreenText.lines(in: image, screen: screen, fast: fast, region: region).count }.0)
            }
            all.sort()
            print("ocr \(fast ? "fast" : "accurate") region 600x300 at \(all.count) points: median \(Int(all[all.count / 2])) ms, max \(Int(all.last ?? 0)) ms")
            var band: [Double] = []
            for pt in named {
                let region = CGRect(x: screen.minX, y: pt.y - 150, width: screen.width, height: 300)
                band.append(ms { ScreenText.lines(in: image, screen: screen, fast: fast, region: region).count }.0)
            }
            band.sort()
            print("ocr \(fast ? "fast" : "accurate") band \(Int(screen.width))x300 at \(band.count) points: median \(Int(band[band.count / 2])) ms, max \(Int(band.last ?? 0)) ms")
        }
    }

    // MARK: Writing expected boxes

    static func inspect(_ dir: URL, names: [String]) {
        guard let c = try? SelectCase.load(dir), let image = c.picture(in: dir) else { print("select-inspect: cannot load"); return }
        let lines = ScreenText.lines(in: image, screen: c.screen.rect)
        let pick = Picker(c, image: image, logic: .today)
        func box(_ r: CGRect) -> String { "\(Int(r.minX)),\(Int(r.minY)),\(Int(r.width)),\(Int(r.height))" }
        let adHoc = names.compactMap { n -> SelectCase.Point? in
            let v = n.split(separator: ",").compactMap { Double($0) }
            return v.count == 2 ? SelectCase.Point(name: n, x: v[0], y: v[1]) : nil
        }
        for pt in adHoc + c.points.filter({ names.isEmpty ? !$0.name.hasPrefix("g") || !$0.name.contains(",") : names.contains($0.name) }) {
            print("\(pt.name) (\(pt.kind ?? "")) at \(Int(pt.x)),\(Int(pt.y)) hit=\(pt.axHit) preferred=\(pt.preferred.map(String.init) ?? "-")"
                + (pt.expect.map { " expect=\(box($0.rect))" } ?? ""))
            for (n, l) in (pt.levels ?? []).enumerated() { print("  ax:\(n) \(box(l.frame.rect)) \(l.role ?? "-") \(l.label ?? "")") }
            for l in lines where l.frame.insetBy(dx: -40, dy: -12).contains(pt.p) {
                let w = l.words.first { $0.insetBy(dx: -1, dy: -1).contains(pt.p) }
                print("  ocr \(box(l.frame)) \"\(l.text)\"" + (w.map { " word=\(box($0))" } ?? ""))
            }
            if let won = pick.at(pt) {
                print("  today: \(name(of: won.source)) \(box(won.frame))"
                    + (won.parts.map { " parts " + $0.map(box).joined(separator: " + ") } ?? ""))
            }
        }
    }

    static func addPoint(_ dir: URL, specs: [String]) {
        guard var c = try? SelectCase.load(dir) else { print("select-add: cannot load"); return }
        let from = specs.first { $0.hasPrefix("from=") }.map { String($0.dropFirst(5)) }
        let source = from.flatMap { f in c.points.first { $0.name == f } }
        for spec in specs where spec.contains("=") && !spec.hasPrefix("from=") {
            let parts = spec.split(separator: "=", maxSplits: 1).map(String.init)
            let rest = parts[1].split(separator: ":", maxSplits: 1).map(String.init)
            let xy = rest[0].split(separator: ",").compactMap { Double($0) }
            guard xy.count == 2 else { print("select-add: bad point \(spec)"); continue }
            var pt = SelectCase.Point(name: parts[0], x: xy[0], y: xy[1], kind: rest.count > 1 ? rest[1] : source?.kind)
            pt.axHit = source?.axHit ?? false
            pt.levels = source?.levels
            pt.preferred = source?.preferred
            c.points.removeAll { $0.name == pt.name }
            c.points.append(pt)
            print("select-add: \(pt.name) at \(Int(pt.x)),\(Int(pt.y))" + (source.map { " with the chain of \($0.name)" } ?? ""))
        }
        do { try c.save(to: dir) } catch { print("select-add: \(error)") }
    }

    static func setExpect(_ dir: URL, specs: [String]) {
        guard var c = try? SelectCase.load(dir), let image = c.picture(in: dir) else { print("select-expect: cannot load"); return }
        let lines = ScreenText.lines(in: image, screen: c.screen.rect).sorted { $0.frame.minY < $1.frame.minY }
        for spec in specs {
            let parts = spec.split(separator: "=", maxSplits: 1).map(String.init)
            guard let i = c.points.firstIndex(where: { $0.name == parts[0] }) else { print("select-expect: no point \(parts[0])"); continue }
            var body = parts[1]
            let pt0 = c.points[i]
            if body.hasPrefix("text:words@") {
                // The words read at these points, joined with no space (a URL over a wrap).
                let all = lines.flatMap { l in l.words.indices.map { (l.words[$0], l.wordTexts.indices.contains($0) ? l.wordTexts[$0] : "") } }
                let found = body.dropFirst(11).split(separator: "+").map { s -> String? in
                    let v = s.split(separator: ",").compactMap { Double($0) }
                    guard v.count == 2 else { return nil }
                    return all.first { $0.0.insetBy(dx: -2, dy: -3).contains(CGPoint(x: v[0], y: v[1])) }?.1
                }
                guard found.allSatisfy({ $0 != nil }) else { print("select-expect: no word at a point of \(body)"); continue }
                c.points[i].text = found.map { $0! }.joined()
                print("select-expect: \(pt0.name) text set, \(c.points[i].text!.count) characters")
                continue
            }
            if body.hasPrefix("text:") {
                c.points[i].text = String(body.dropFirst(5))
                print("select-expect: \(pt0.name) text set")
                continue
            }
            if body.hasPrefix("parts:") {
                var boxes: [CGRect] = []
                for s in body.dropFirst(6).split(separator: "+").map(String.init) {
                    if s.hasPrefix("word@") {
                        let v = s.dropFirst(5).split(separator: ",").compactMap { Double($0) }
                        guard v.count == 2, let w = lines.flatMap(\.words).first(where: { $0.insetBy(dx: -2, dy: -3).contains(CGPoint(x: v[0], y: v[1])) })
                        else { print("select-expect: no word at \(s)"); continue }
                        boxes.append(w)
                    } else {
                        let v = s.split(separator: ",").compactMap { Double($0) }
                        guard v.count == 4 else { print("select-expect: bad box \(s)"); continue }
                        boxes.append(CGRect(x: v[0], y: v[1], width: v[2], height: v[3]))
                    }
                }
                guard !boxes.isEmpty else { continue }
                c.points[i].parts = boxes.map { .init($0) }
                c.points[i].expect = .init(boxes.reduce(CGRect.null) { $0.union($1) })
                c.points[i].alts = nil
                print("select-expect: \(pt0.name) = parts " + boxes.map { "\(Int($0.minX)),\(Int($0.minY)),\(Int($0.width)),\(Int($0.height))" }.joined(separator: " + "))
                continue
            }
            var minIoU: Double?
            if let at = body.lastIndex(of: "@") { minIoU = Double(body[body.index(after: at)...]); body = String(body[..<at]) }
            let pt = c.points[i]
            var boxes: [CGRect] = []
            for s in body.split(separator: "|").map(String.init) {
                if s.hasPrefix("ax:"), let n = Int(s.dropFirst(3)), let l = pt.levels, l.indices.contains(n) {
                    boxes.append(l[n].frame.rect)
                } else if s.hasPrefix("line") {
                    let more = Int(s.dropFirst(5)) ?? 0
                    guard let k = lines.firstIndex(where: { $0.frame.insetBy(dx: -2, dy: -3).contains(pt.p) }) else { print("select-expect: no line at \(pt.name)"); continue }
                    // The line and the `more` lines below it in the same column.
                    let below = lines[(k + 1)...].filter { $0.frame.minY > lines[k].frame.midY && abs($0.frame.minX - lines[k].frame.minX) < 40 }
                    boxes.append(([lines[k]] + below.prefix(more)).map(\.frame).reduce(CGRect.null) { $0.union($1) })
                } else if s == "word" {
                    guard let w = lines.flatMap(\.words).first(where: { $0.insetBy(dx: -2, dy: -3).contains(pt.p) }) else { print("select-expect: no word at \(pt.name)"); continue }
                    boxes.append(w)
                } else {
                    let v = s.split(separator: ",").compactMap { Double($0) }
                    guard v.count == 4 else { print("select-expect: bad box \(s)"); continue }
                    boxes.append(CGRect(x: v[0], y: v[1], width: v[2], height: v[3]))
                }
            }
            guard let first = boxes.first else { continue }
            c.points[i].parts = nil
            c.points[i].expect = .init(first)
            c.points[i].alts = boxes.count > 1 ? boxes.dropFirst().map { .init($0) } : nil
            c.points[i].minIoU = minIoU
            print("select-expect: \(pt.name) = " + boxes.map { "\(Int($0.minX)),\(Int($0.minY)),\(Int($0.width)),\(Int($0.height))" }.joined(separator: " | "))
        }
        do { try c.save(to: dir) } catch { print("select-expect: \(error)") }
    }
}
