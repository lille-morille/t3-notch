import AppKit

/// `T3Notch --select-look <dir>`: shows a test window of made-up text (a light and a dark
/// panel, each a paragraph with a link that wraps and a code span, and a button), runs select
/// mode over it, and drives the pointer, drags and a click as the event tap gets them
/// (`hoverForCheck`, `dragForCheck`). After each step it saves the screen around the panel to
/// `<dir>/<n>-<name>.png` and prints the pick (`select-look:` lines), then quits. It sends
/// nothing and needs Accessibility and Screen Recording. Nothing of the real screen is in the
/// shots: the test window covers the area they show.
@MainActor
enum SelectLookCheck {
    static var dir: URL? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--select-look"), args.indices.contains(i + 1) else { return nil }
        return URL(fileURLWithPath: args[i + 1])
    }

    private static var keep: [AnyObject] = []

    static func startIfAsked(_ panel: PanelController) -> Bool {
        guard let dir else { return false }
        panel.selectSendsNothing = true
        let window = LookWindow()
        keep = [window]
        window.show()
        Task { await run(panel, window, dir) }
        return true
    }

    private static func say(_ s: String) {
        print("select-look: " + s)
        fflush(stdout)
    }

    private static func run(_ panel: PanelController, _ window: LookWindow, _ dir: URL) async {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? await Task.sleep(for: .milliseconds(800))
        panel.selectHold(true)
        try? await Task.sleep(for: .milliseconds(1500))
        guard let clip = panel.clipperForCheck else { say("select mode did not start"); exit(1) }
        let state = clip.stateForCheck
        var n = 0
        func shot(_ name: String, around: CGRect) async {
            try? await Task.sleep(for: .milliseconds(700))
            n += 1
            let file = dir.appendingPathComponent(String(format: "%02d-%@.png", n, name))
            let r = around.insetBy(dx: -16, dy: -16)
            let capture = Process()
            capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            capture.arguments = ["-x", "-R", "\(Int(r.minX)),\(Int(r.minY)),\(Int(r.width)),\(Int(r.height))", file.path]
            try? capture.run()
            capture.waitUntilExit()
            let text = state.textLines.map { "text, \($0.count) fragment(s): " + $0.map(box).joined(separator: " + ") } ?? "box"
            say("\(file.lastPathComponent): \(state.highlight.map(box) ?? "none") \(text)"
                + (state.textLines != nil ? state.textSelected ? " selected" : " hover" : ""))
        }
        func hover(_ p: CGPoint) async {
            clip.cancelDragForCheck()
            clip.hoverForCheck(CGPoint(x: p.x + 40, y: p.y + 300)) // away first, so the pick changes
            try? await Task.sleep(for: .milliseconds(150))
            clip.hoverForCheck(p)
        }
        func drag(_ a: CGPoint, _ b: CGPoint) async {
            clip.cancelDragForCheck()
            clip.hoverForCheck(a)
            try? await Task.sleep(for: .milliseconds(300))
            for i in 1...10 {
                let t = CGFloat(i) / 10
                clip.dragForCheck(from: a, to: CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        // Wait for the screen's text to be read.
        try? await Task.sleep(for: .milliseconds(600))
        for panelName in ["light", "dark"] {
            guard let page = window.page(panelName) else { continue }
            await hover(page.point(in: "drag"))
            await shot("\(panelName)-paragraph-hover", around: page.frame)
            await hover(page.linkPoint(part: 0))
            await shot("\(panelName)-link-hover", around: page.frame)
            await hover(page.point(in: "selectLook.enabled"))
            await shot("\(panelName)-code-hover", around: page.frame)
            await drag(page.point(in: "editor", at: 0.2), page.point(in: "editor", at: 0.8))
            await shot("\(panelName)-word-drag", around: page.frame)
            await drag(page.point(in: "words", at: 0.1), page.point(in: "mean", at: 0.9))
            await shot("\(panelName)-words-drag", around: page.frame)
            await drag(page.point(in: "reads", at: 0.1), page.point(in: "notes", at: 0.9))
            await shot("\(panelName)-lines-drag", around: page.frame)
        }
        if let button = window.buttonFrame, let light = window.page("light") {
            await hover(CGPoint(x: button.midX, y: button.midY))
            await shot("light-button-hover-not-text", around: light.frame.union(button))
        }
        // The click: the selection after it, under the dim, with the comment card.
        if let light = window.page("light") {
            await hover(light.linkPoint(part: 1))
            try? await Task.sleep(for: .milliseconds(600))
            clip.mouseUpForCheck(at: light.linkPoint(part: 1)) // no press: a button up alone is ignored
            clip.dragForCheck(from: light.linkPoint(part: 1), to: light.linkPoint(part: 1))
            clip.mouseUpForCheck(at: light.linkPoint(part: 1))
            await shot("light-link-selected-after-click", around: light.frame)
        }
        say("done")
        exit(0)
    }

    static func box(_ r: CGRect) -> String { "\(Int(r.minX)),\(Int(r.minY)),\(Int(r.width)),\(Int(r.height))" }
}

/// The test window: two panels of made-up text and a button.
@MainActor
private final class LookWindow {
    struct Page {
        let frame: CGRect // global, top-left origin
        let manager: NSLayoutManager
        let container: NSTextContainer
        let storage: NSTextStorage
        let origin: CGPoint // the text's origin, global
        let link: NSRange

        func rect(of range: NSRange) -> CGRect {
            let g = manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            return manager.boundingRect(forGlyphRange: g, in: container).offsetBy(dx: origin.x, dy: origin.y)
        }
        /// A point in the first occurrence of `word`, `at` of the way across it.
        func point(in word: String, at t: CGFloat = 0.5) -> CGPoint {
            let r = rect(of: (storage.string as NSString).range(of: word))
            return CGPoint(x: r.minX + r.width * t, y: r.midY)
        }
        func linkPoint(part: Int) -> CGPoint {
            let g = manager.glyphRange(forCharacterRange: link, actualCharacterRange: nil)
            var parts: [CGRect] = []
            manager.enumerateLineFragments(forGlyphRange: g) { _, _, _, line, _ in
                let p = NSIntersectionRange(line, g)
                if p.length > 0 { parts.append(manager.boundingRect(forGlyphRange: p, in: container)) }
            }
            let r = parts[min(part, parts.count - 1)].offsetBy(dx: origin.x, dy: origin.y)
            return CGPoint(x: r.midX, y: r.midY)
        }
    }

    private let window: NSWindow
    private let view = TextPanelsView()
    private var button: NSButton?

    init() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 660), styleMask: [.titled],
                          backing: .buffered, defer: false)
        window.title = "Select look test"
        window.isReleasedWhenClosed = false
        window.contentView = view
        let b = NSButton(title: "Approve", target: nil, action: nil)
        b.bezelStyle = .push
        b.frame = NSRect(x: 40, y: 290, width: 110, height: 32)
        view.addSubview(b)
        button = b
    }

    func show() {
        guard let screen = NSScreen.screens.first else { return }
        // The right side of the screen, clear of a system dialog that may show in the middle.
        window.setFrameTopLeftPoint(NSPoint(x: screen.frame.maxX - 610, y: screen.frame.maxY - 60))
        window.orderFrontRegardless()
        view.display()
    }

    private func global(_ r: CGRect) -> CGRect {
        let s = window.convertToScreen(view.convert(r, to: nil))
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        return CGRect(x: s.minX, y: top - s.maxY, width: s.width, height: s.height)
    }

    func page(_ name: String) -> Page? {
        guard let p = view.panels.first(where: { $0.name == name }) else { return nil }
        let frame = global(p.rect)
        let o = global(CGRect(origin: p.textOrigin, size: CGSize(width: 1, height: 1))).origin
        return Page(frame: frame, manager: p.manager, container: p.container, storage: p.storage, origin: o, link: p.link)
    }

    var buttonFrame: CGRect? { button.map { global($0.frame) } }
}

/// Draws the panels. Not an Accessibility element: the picker reads its text from the picture.
private final class TextPanelsView: NSView {
    struct Panel {
        let name: String
        let rect: CGRect
        let background: NSColor
        let storage: NSTextStorage
        let manager: NSLayoutManager
        let container: NSTextContainer
        let textOrigin: CGPoint
        let link: NSRange
    }

    private(set) var panels: [Panel] = []
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        build()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func build() {
        let url = "https://example.com/docs/select-mode/text-selection-look"
        let breakAt = url.range(of: "docs/")!.upperBound
        let shownURL = String(url[..<breakAt]) + "\u{200B}" + String(url[breakAt...])
        let specs: [(String, CGRect, NSColor, NSColor, NSColor, NSColor, NSColor)] = [
            ("light", CGRect(x: 20, y: 20, width: 560, height: 250), .white,
             NSColor(srgbRed: 0.12, green: 0.12, blue: 0.13, alpha: 1), NSColor(srgbRed: 0.05, green: 0.38, blue: 0.75, alpha: 1),
             NSColor(srgbRed: 0.75, green: 0.15, blue: 0.25, alpha: 1), NSColor(srgbRed: 0.94, green: 0.94, blue: 0.95, alpha: 1)),
            ("dark", CGRect(x: 20, y: 340, width: 560, height: 250), NSColor(srgbRed: 0.12, green: 0.12, blue: 0.14, alpha: 1),
             NSColor(srgbRed: 0.84, green: 0.84, blue: 0.86, alpha: 1), NSColor(srgbRed: 0.35, green: 0.66, blue: 1, alpha: 1),
             NSColor(srgbRed: 1, green: 0.55, blue: 0.6, alpha: 1), NSColor(srgbRed: 0.2, green: 0.21, blue: 0.24, alpha: 1)),
        ]
        for (name, rect, bg, text, link, code, codeBG) in specs {
            let font = NSFont.systemFont(ofSize: 15)
            let s = NSMutableAttributedString()
            func add(_ str: String, _ attrs: [NSAttributedString.Key: Any] = [:]) {
                var a: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: text]
                a.merge(attrs) { $1 }
                s.append(NSAttributedString(string: str, attributes: a))
            }
            add("Select mode reads the text on any screen. Point at a word and drag to select the words you mean, as you "
                + "would in a text editor. The notes for this look are at ")
            let linkStart = s.length
            add(shownURL, [.foregroundColor: link])
            let linkRange = NSRange(location: linkStart, length: s.length - linkStart)
            add(" and the flag is ")
            add("selectLook.enabled", [.font: NSFont.monospacedSystemFont(ofSize: 14, weight: .regular),
                                       .foregroundColor: code, .backgroundColor: codeBG])
            add(" in the settings file. Nothing leaves the Mac while you test it.")
            let storage = NSTextStorage(attributedString: s)
            let manager = NSLayoutManager()
            storage.addLayoutManager(manager)
            // The widest column (up to 510 pt) where the link wraps after "docs/".
            var chosen: NSTextContainer?
            for width in stride(from: 510, through: 360, by: -2) {
                let c = NSTextContainer(size: CGSize(width: CGFloat(width), height: 400))
                c.lineFragmentPadding = 0
                while !manager.textContainers.isEmpty { manager.removeTextContainer(at: 0) }
                manager.addTextContainer(c)
                let g = manager.glyphRange(forCharacterRange: linkRange, actualCharacterRange: nil)
                var lines = 0, firstLen = 0
                manager.enumerateLineFragments(forGlyphRange: g) { _, _, _, line, _ in
                    let p = NSIntersectionRange(line, g)
                    if p.length > 0 { if lines == 0 { firstLen = p.length }; lines += 1 }
                }
                if lines == 2, firstLen == (String(url[..<breakAt]) as NSString).length + 1 { chosen = c; break }
            }
            let container = chosen ?? manager.textContainers[0]
            panels.append(Panel(name: name, rect: rect, background: bg, storage: storage, manager: manager, container: container,
                                textOrigin: CGPoint(x: rect.minX + 24, y: rect.minY + 28), link: linkRange))
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(white: 0.5, alpha: 1).setFill()
        bounds.fill()
        for p in panels {
            p.background.setFill()
            p.rect.fill()
            let g = p.manager.glyphRange(for: p.container)
            p.manager.drawBackground(forGlyphRange: g, at: p.textOrigin)
            p.manager.drawGlyphs(forGlyphRange: g, at: p.textOrigin)
        }
    }
}
