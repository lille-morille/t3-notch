import NotchSelection
import AppKit

/// `--select-viz <case dir> [--out dir] [--seg-grid pt]` draws what each source of the picker
/// finds on a case's screen, to PNG files (in `<case dir>/viz` by default), and quits:
/// 1-segmentation (the picture's parts that win where Accessibility gives nothing),
/// 2-accessibility (elements by role), 3-ocr (Vision's lines and words), 4-candidates (every
/// level the picker offers at the named points), 5-winners (the box that wins at each point and
/// the source it came from) and 6-merged. Nothing leaves the Mac.
@MainActor
enum SelectViz {
    static func runIfAsked() {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--select-viz"), args.indices.contains(i + 1) else { return }
        let dir = URL(fileURLWithPath: args[i + 1])
        let out = SelectCaseCapture.value(after: "--out").map { URL(fileURLWithPath: $0) } ?? dir.appendingPathComponent("viz")
        do {
            let c = try SelectCase.load(dir)
            guard let image = c.picture(in: dir) else { print("select-viz: no picture"); exit(1) }
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let files = draw(c, image: image, to: out, segGrid: SelectCaseCapture.value(after: "--seg-grid").flatMap(Double.init) ?? 20)
            for f in files { print("select-viz: \(f.path)") }
            exit(0)
        } catch {
            print("select-viz: \(error)")
            exit(1)
        }
    }

    /// The named points, or a spread of grid points when the case has no names.
    static func samples(_ c: SelectCase) -> [SelectCase.Point] {
        let named = c.points.filter { !$0.name.hasPrefix("g") || !$0.name.contains(",") }
        if !named.isEmpty { return named }
        return c.points.enumerated().filter { $0.offset % 3 == 0 }.map(\.element)
    }

    static func draw(_ c: SelectCase, image: CGImage, to out: URL, segGrid: Double) -> [URL] {
        let screen = c.screen.rect
        let images = ImageSource()
        images.use([FrozenScreen(rect: screen, image: image)])
        let picturesOnly = c.source != "live"
        let missingAX = picturesOnly ? "No Accessibility layer: this case is pixels only (a screenshot)." : nil
        var files: [URL] = []
        func save(_ canvas: Canvas, _ name: String) {
            let url = out.appendingPathComponent(name)
            canvas.save(url)
            files.append(url)
        }

        // 1. The picture's parts: at each grid point, the part that would win with no element.
        let seg = Canvas(image: image, screen: screen)
        var parts: [CGRect] = []
        var y = screen.minY + segGrid / 2
        let noAX = SelectCase.Point(name: "", x: 0, y: 0)
        while y < screen.maxY {
            var x = screen.minX + segGrid / 2
            while x < screen.maxX {
                var pt = noAX
                pt.x = x; pt.y = y
                let pick = SelectReplay.today(SelectCase(name: c.name, screen: c.screen, source: "picture", points: []), pt, image: images)
                if let w = pick.won, w.source == .vision, !parts.contains(where: { $0.isSame(as: w.frame) }) { parts.append(w.frame) }
                x += segGrid
            }
            y += segGrid
        }
        for (n, r) in parts.enumerated() {
            let color = Canvas.palette[n % Canvas.palette.count]
            seg.box(r, color, width: 1)
            if r.width >= 14 { seg.text("\(n + 1)", at: CGPoint(x: r.minX + 1, y: r.minY), color: color, size: 7) }
        }
        seg.legend("1 · Segmentation (picture parts)", [
            (.white, "The box the picture's parts offer at each point (every \(Int(segGrid)) pt), when no element is found"),
            (.white, "\(parts.count) different boxes, numbered. Today these win wherever Accessibility gives nothing,"),
            (.white, "a whole menu bar or window, or an element of 150x100 pt or more."),
        ], warning: missingAX)
        save(seg, "1-segmentation.png")

        // 2. Accessibility.
        let axc = Canvas(image: image, screen: screen)
        var roleCounts: [String: Int] = [:]
        if let tree = c.tree {
            for n in tree.sorted(by: { $0.frame.w * $0.frame.h > $1.frame.w * $1.frame.h }) {
                let role = n.role ?? "?"
                roleCounts[role, default: 0] += 1
                axc.box(n.frame.rect, Canvas.color(for: role), width: n.frame.w * n.frame.h > 200_000 ? 2 : 1)
            }
        }
        let topRoles = roleCounts.sorted { $0.value > $1.value }.prefix(14)
        axc.legend("2 · Accessibility elements, coloured by role", c.tree == nil
                   ? [(.white, "No tree in this case.")]
                   : topRoles.map { (Canvas.color(for: $0.key), "\($0.key)  \($0.value)") } + [(.white, "\(c.tree!.count) elements in all")],
                   warning: missingAX)
        save(axc, "2-accessibility.png")

        // 3. Text Vision reads in the picture.
        let start = ContinuousClock.now
        let lines = ScreenText.lines(in: image, screen: screen)
        let ocrMs = Int(((ContinuousClock.now - start).seconds * 1000).rounded())
        print("select-viz: OCR \(lines.count) lines in \(ocrMs) ms")
        let ocr = Canvas(image: image, screen: screen)
        for l in lines {
            ocr.box(l.frame.insetBy(dx: -1, dy: -1), .systemGreen, width: 1.5)
            for w in l.words { ocr.box(w, .systemYellow, width: 0.7) }
        }
        ocr.legend("3 · Vision text recognition (accurate, on this Mac)", [
            (.systemGreen, "Line: \(lines.count)"), (.systemYellow, "Word: \(lines.reduce(0) { $0 + $1.words.count })"),
            (.white, "\(ocrMs) ms for the whole screen"),
        ], warning: missingAX)
        save(ocr, "3-ocr.png")

        // 4 and 5. What today's picker offers at the sample points, and what wins.
        let samples = samples(c)
        let cand = Canvas(image: image, screen: screen)
        let win = Canvas(image: image, screen: screen)
        let levelColors: [NSColor] = [.systemRed, .systemOrange, .systemYellow, .systemGreen, .systemTeal, .systemBlue, .systemPurple, .systemPink]
        for pt in samples {
            let pick = SelectReplay.today(c, pt, image: images)
            for (i, l) in pick.levels.enumerated().reversed() where !l.frame.isSame(as: screen) {
                cand.box(l.frame, levelColors[min(i, levelColors.count - 1)], width: i == pick.winner ? 2.5 : 1, dash: l.source == .vision)
            }
            cand.dot(pt.p)
            if let w = pick.won {
                let color = sourceColor(w.source)
                for b in w.boxes { win.box(b, color, width: 2) } // a wrapped unit: one box per line
                win.dot(pt.p)
                let tag = "\(pt.name): \(w.source.rawValue) \(Int(w.frame.width))x\(Int(w.frame.height))"
                win.text(tag, at: CGPoint(x: w.frame.minX, y: max(screen.minY, w.frame.minY - 10)), color: color, size: 8, background: true)
            }
        }
        cand.legend("4 · Levels the picker offers at each point (smallest first)", levelColors.enumerated().map { i, col in
            (col, i == 0 ? "Level 0 (smallest)" : "Level \(i)")
        } + [(.white, "Thick: the level it starts on. Dashed: a picture part (segmentation).")], warning: missingAX)
        save(cand, "4-candidates.png")
        win.legend("5 · The box that wins at each point, by source", [
            (sourceColor(.ax), "Accessibility element"), (sourceColor(.vision), "Picture part (segmentation)"),
            (sourceColor(.window), "Window or screen"), (.white, "White dot: the pointer"),
        ], warning: missingAX)
        save(win, "5-winners.png")

        // 6. All of it at once: elements faint, words, and the winners.
        let merged = Canvas(image: image, screen: screen)
        for n in c.tree ?? [] { merged.box(n.frame.rect, Canvas.color(for: n.role ?? "?").withAlphaComponent(0.35), width: 0.7) }
        for l in lines { for w in l.words { merged.box(w, NSColor.systemYellow.withAlphaComponent(0.6), width: 0.7) } }
        for pt in samples {
            guard let w = SelectReplay.today(c, pt, image: images).won else { continue }
            for b in w.boxes { merged.box(b, sourceColor(w.source), width: 2) }
            merged.dot(pt.p)
        }
        merged.legend("6 · Merged", [
            (.systemGray, "Accessibility elements (faint, by role)"), (.systemYellow, "OCR words"),
            (sourceColor(.ax), "Winner: Accessibility"), (sourceColor(.vision), "Winner: picture part"),
        ], warning: missingAX)
        save(merged, "6-merged.png")
        return files
    }

    static func sourceColor(_ s: PickSource) -> NSColor {
        switch s {
        case .ax: .systemGreen
        case .vision: .systemRed
        case .ocr: .systemGreen
        case .dom: .systemBlue
        case .text: .systemPurple
        case .region: .systemOrange
        case .window: .systemGray
        }
    }
}

/// A screen's picture to draw boxes and words on, in the screen's global points.
@MainActor
final class Canvas {
    let ctx: CGContext
    let screen: CGRect
    let scale: CGFloat

    static let palette: [NSColor] = [.systemRed, .systemOrange, .systemYellow, .systemGreen, .systemMint, .systemTeal,
                                     .systemCyan, .systemBlue, .systemIndigo, .systemPurple, .systemPink, .systemBrown]

    static func color(for role: String) -> NSColor {
        let fixed: [String: NSColor] = ["AXStaticText": .systemYellow, "AXButton": .systemGreen, "AXGroup": .systemGray,
                                        "AXImage": .systemPink, "AXLink": .systemBlue, "AXRow": .systemOrange,
                                        "AXCell": .systemBrown, "AXTextField": .systemCyan, "AXTextArea": .systemCyan,
                                        "AXMenuBarItem": .systemPurple, "AXWindow": .white, "AXWebArea": .systemIndigo]
        if let c = fixed[role] { return c }
        let h = role.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        return palette[h % palette.count]
    }

    init(image: CGImage, screen: CGRect) {
        self.screen = screen
        scale = CGFloat(image.width) / screen.width
        ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let full = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        ctx.draw(image, in: full)
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.35).cgColor)
        ctx.fill(full)
        // Top-left origin, in the screen's points.
        ctx.translateBy(x: 0, y: CGFloat(image.height))
        ctx.scaleBy(x: scale, y: -scale)
        ctx.translateBy(x: -screen.minX, y: -screen.minY)
    }

    func box(_ r: CGRect, _ color: NSColor, width: CGFloat, dash: Bool = false) {
        ctx.saveGState()
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(width)
        if dash { ctx.setLineDash(phase: 0, lengths: [3, 2]) }
        ctx.stroke(r)
        ctx.restoreGState()
    }

    func dot(_ p: CGPoint) {
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fillEllipse(in: CGRect(x: p.x - 2.5, y: p.y - 2.5, width: 5, height: 5))
        ctx.setStrokeColor(NSColor.black.cgColor)
        ctx.setLineWidth(0.8)
        ctx.strokeEllipse(in: CGRect(x: p.x - 2.5, y: p.y - 2.5, width: 5, height: 5))
    }

    @discardableResult
    func text(_ s: String, at p: CGPoint, color: NSColor, size: CGFloat, background: Bool = false, bold: Bool = false) -> CGSize {
        let ns = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ns
        let font = bold ? NSFont.boldSystemFont(ofSize: size) : NSFont.systemFont(ofSize: size)
        let str = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color])
        let sz = str.size()
        if background {
            NSColor.black.withAlphaComponent(0.75).setFill()
            NSRect(x: p.x - 1, y: p.y, width: sz.width + 2, height: sz.height).fill()
        }
        str.draw(at: p)
        NSGraphicsContext.restoreGraphicsState()
        return sz
    }

    func legend(_ title: String, _ lines: [(NSColor, String)], warning: String?) {
        let x = screen.minX + 12, top = screen.minY + 44
        let rows = lines.count + 1 + (warning == nil ? 0 : 1)
        let width: CGFloat = 520
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.82).cgColor)
        ctx.fill(CGRect(x: x - 6, y: top - 6, width: width, height: CGFloat(rows) * 15 + 12))
        var y = top
        text(title, at: CGPoint(x: x, y: y), color: .white, size: 11, bold: true)
        y += 16
        if let warning {
            text("⚠ " + warning, at: CGPoint(x: x, y: y), color: .systemOrange, size: 10, bold: true)
            y += 15
        }
        for (color, line) in lines {
            ctx.setFillColor(color.cgColor)
            ctx.fill(CGRect(x: x, y: y + 3, width: 9, height: 9))
            text(line, at: CGPoint(x: x + 14, y: y), color: .white, size: 10)
            y += 15
        }
    }

    func save(_ url: URL) {
        guard let image = ctx.makeImage(),
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return }
        try? png.write(to: url)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
