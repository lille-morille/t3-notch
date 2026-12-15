import NotchSelection
import AppKit

// `--select-synth <dir>` draws the repo's synthetic eval cases into `<dir>` (one folder per
// case, as `--select-case` writes them) and quits. They hold made-up text only, so they live in
// the repo (`scripts/select-eval/`), and `--select-eval scripts/select-eval/*` runs them.
//
// `wrapped-link`: a paragraph with a link whose URL wraps from the end of one line to the start
// of the next, on a light panel and on a dark one. AppKit's text layout gives each line's part
// of the link exactly; the expected boxes are those parts tightened to their ink. Points on
// either part, with no Accessibility (a picture) and with a recorded `AXLink` chain (its frame
// the union of both lines, as Chromium reports a wrapped link), expect both parts and the full
// URL. A point on plain text expects the paragraph.
@MainActor
enum SelectSynth {
    static func runIfAsked() {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--select-synth"), args.indices.contains(i + 1) else { return }
        setvbuf(stdout, nil, _IOLBF, 0)
        let root = URL(fileURLWithPath: args[i + 1])
        do {
            try wrappedLink(in: root.appendingPathComponent("wrapped-link"))
        } catch {
            print("select-synth: \(error)")
            exit(1)
        }
        exit(0)
    }

    private struct Panel {
        let rect: CGRect
        let background: NSColor
        let text: NSColor
        let link: NSColor
        let name: String
    }

    private static func wrappedLink(in dir: URL) throws {
        let size = CGSize(width: 760, height: 360)
        let panels = [
            Panel(rect: CGRect(x: 0, y: 0, width: 760, height: 180), background: .white,
                  text: NSColor(srgbRed: 0.11, green: 0.11, blue: 0.11, alpha: 1),
                  link: NSColor(srgbRed: 0.07, green: 0.39, blue: 0.64, alpha: 1), name: "light"),
            Panel(rect: CGRect(x: 0, y: 180, width: 760, height: 180), background: NSColor(srgbRed: 0.10, green: 0.11, blue: 0.12, alpha: 1),
                  text: NSColor(srgbRed: 0.82, green: 0.82, blue: 0.83, alpha: 1),
                  link: NSColor(srgbRed: 0.11, green: 0.61, blue: 0.82, alpha: 1), name: "dark"),
        ]
        let scale: CGFloat = 2
        guard let ctx = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw Failure("no context") }
        // Top-left origin, in points.
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: 0, y: size.height)
        ctx.scaleBy(x: 1, y: -1)
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)

        let url = "https://github.com/example-org/platform-config/pull/845"
        // The URL may break only after "github.com/", as a chat breaks it at a slash.
        let breakAt = url.range(of: "github.com/")!.upperBound
        let shown = String(url[..<breakAt]) + "\u{200B}" + String(url[breakAt...])
        let before = "Could you review the approval gate for the platform before Friday? The pull request is "
        let after = " and it only changes the production config."
        // The layout manager holds its text storage weakly: keep each one here.
        var storages: [NSTextStorage] = []
        var layouts: [(Panel, NSLayoutManager, NSTextContainer, NSRange, CGPoint)] = []
        for panel in panels {
            panel.background.setFill()
            panel.rect.fill()
            let font = NSFont.systemFont(ofSize: 15)
            let text = NSMutableAttributedString(string: before + shown + after,
                                                 attributes: [.font: font, .foregroundColor: panel.text])
            let linkRange = NSRange(location: (before as NSString).length, length: (shown as NSString).length)
            text.addAttribute(.foregroundColor, value: panel.link, range: linkRange)
            let storage = NSTextStorage(attributedString: text)
            let manager = NSLayoutManager()
            storage.addLayoutManager(manager)
            storages.append(storage)
            // The widest column (up to 680 pt) where the URL wraps at its break, after "github.com/".
            let headLength = (String(url[..<breakAt]) as NSString).length
            var container: NSTextContainer?
            for width in stride(from: 680, through: 360, by: -4) {
                let c = NSTextContainer(size: CGSize(width: CGFloat(width), height: 400))
                c.lineFragmentPadding = 0
                while !manager.textContainers.isEmpty { manager.removeTextContainer(at: 0) }
                manager.addTextContainer(c)
                if lineLengths(manager, c, linkRange) == [headLength + 1, linkRange.length - headLength - 1] { container = c; break }
            }
            guard let container else { throw Failure("the link does not wrap in \(panel.name)") }
            let origin = CGPoint(x: panel.rect.minX + 32, y: panel.rect.minY + 36)
            manager.drawGlyphs(forGlyphRange: manager.glyphRange(for: container), at: origin)
            layouts.append((panel, manager, container, linkRange, origin))
        }
        NSGraphicsContext.current = nil
        guard let image = ctx.makeImage() else { throw Failure("no image") }
        let screen = CGRect(origin: .zero, size: size)
        guard let ink = InkMap(image, screen: screen) else { throw Failure("no ink map") }

        var points: [SelectCase.Point] = []
        for (panel, manager, container, linkRange, origin) in layouts {
            let parts = lineParts(manager, container, linkRange).map { $0.offsetBy(dx: origin.x, dy: origin.y) }
            let tight = parts.map { (ink.tight($0) ?? $0).insetBy(dx: -1, dy: -1) }
            let union = tight.reduce(CGRect.null) { $0.union($1) }
            // The link's frame as Chromium reports it: both lines, full width between them.
            let linkFrame = parts.reduce(CGRect.null) { $0.union($1) }
            let paragraph = manager.usedRect(for: container).offsetBy(dx: origin.x, dy: origin.y)
            let window = panel.rect
            func point(_ name: String, at p: CGPoint, kind: String, chain: Bool) -> SelectCase.Point {
                var pt = SelectCase.Point(name: "\(panel.name)-\(name)", x: Double(p.x.rounded()), y: Double(p.y.rounded()), kind: kind)
                if chain {
                    pt.axHit = true
                    pt.levels = [.init(frame: .init(linkFrame), role: "AXLink", label: "Link"),
                                 .init(frame: .init(paragraph), role: "AXGroup", label: "Group"),
                                 .init(frame: .init(window), role: nil, label: "Window")]
                    pt.preferred = 0
                }
                pt.parts = tight.map { .init($0) }
                pt.expect = .init(union)
                pt.text = url
                return pt
            }
            let first = parts[0], second = parts[1]
            points.append(point("link-1", at: CGPoint(x: first.midX, y: first.midY), kind: "link text", chain: false))
            points.append(point("link-2", at: CGPoint(x: second.midX, y: second.midY), kind: "link text", chain: false))
            points.append(point("link-ax-1", at: CGPoint(x: first.midX, y: first.midY), kind: "link text", chain: true))
            points.append(point("link-ax-2", at: CGPoint(x: second.midX, y: second.midY), kind: "link text", chain: true))
            // Plain text: the word "review" on the first line, whose unit is the paragraph.
            let word = manager.boundingRect(forGlyphRange: manager.glyphRange(forCharacterRange: NSRange(location: 10, length: 6),
                                                                              actualCharacterRange: nil), in: container)
                .offsetBy(dx: origin.x, dy: origin.y)
            var plain = SelectCase.Point(name: "\(panel.name)-plain-word", x: Double(word.midX.rounded()), y: Double(word.midY.rounded()),
                                         kind: "paragraph")
            plain.expect = .init((ink.tight(paragraph) ?? paragraph).insetBy(dx: -1, dy: -1))
            points.append(plain)
        }

        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { throw Failure("no png") }
        try png.write(to: dir.appendingPathComponent("screen.png"))
        let c = SelectCase(name: "wrapped-link", screen: .init(screen), source: "synthetic",
                           note: "Made by --select-synth: a link whose URL wraps, light and dark", points: points)
        try c.save(to: dir)
        for p in points {
            print("select-synth: \(p.name) at \(Int(p.x)),\(Int(p.y))"
                + (p.parts.map { " parts " + $0.map { "\(Int($0.x)),\(Int($0.y)),\(Int($0.w)),\(Int($0.h))" }.joined(separator: " + ") } ?? ""))
        }
    }

    /// How many characters of the link each line holds.
    private static func lineLengths(_ m: NSLayoutManager, _ c: NSTextContainer, _ range: NSRange) -> [Int] {
        let glyphs = m.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        var out: [Int] = []
        m.enumerateLineFragments(forGlyphRange: glyphs) { _, _, _, lineGlyphs, _ in
            let part = NSIntersectionRange(lineGlyphs, glyphs)
            if part.length > 0 { out.append(m.characterRange(forGlyphRange: part, actualGlyphRange: nil).length) }
        }
        return out
    }

    /// The link's box on each line it is on.
    private static func lineParts(_ m: NSLayoutManager, _ c: NSTextContainer, _ range: NSRange) -> [CGRect] {
        let glyphs = m.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        var out: [CGRect] = []
        m.enumerateLineFragments(forGlyphRange: glyphs) { _, _, _, lineGlyphs, _ in
            let part = NSIntersectionRange(lineGlyphs, glyphs)
            guard part.length > 0 else { return }
            let r = m.boundingRect(forGlyphRange: part, in: c)
            if r.width > 2 { out.append(r) }
        }
        return out
    }

    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ d: String) { description = d }
    }
}
