import AppKit

/// `T3Notch --drag-switch <dir>`: checks when a drag in select mode selects words and when it
/// becomes a box (`DragSwitch`). It prints the rule's own cases, then shows a test window of
/// made-up text (two paragraphs, a card with a divider under its title, a row of buttons), runs
/// select mode over it and drags as the event tap gets the events. Each case prints
/// `drag-switch: PASS|FAIL <name>` with the modes it went through (t text, b box). It saves the
/// two states of one drag (`switch-text.png`, `switch-box.png`) to `<dir>` and quits, with
/// exit code 1 when a case fails. It sends nothing and needs Accessibility and Screen Recording.
@MainActor
enum DragSwitchCheck {
    static var dir: URL? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--drag-switch"), args.indices.contains(i + 1) else { return nil }
        return URL(fileURLWithPath: args[i + 1])
    }

    private static var keep: [AnyObject] = []
    private static var failed = 0

    static func startIfAsked(_ panel: PanelController) -> Bool {
        guard let dir else { return false }
        panel.selectSendsNothing = true
        let window = SwitchWindow()
        keep = [window]
        window.show()
        Task { await run(panel, window, dir) }
        return true
    }

    private static func say(_ s: String) {
        print("drag-switch: " + s)
        fflush(stdout)
    }

    private static func check(_ name: String, _ ok: Bool, _ detail: String) {
        if !ok { failed += 1 }
        say("\(ok ? "PASS" : "FAIL") \(name): \(detail)")
    }

    /// The rule alone, with a flow of 100x60 at 100,100.
    private static func ruleCases() {
        let flow = CGRect(x: 100, y: 100, width: 100, height: 60), s = CGPoint(x: 120, y: 110)
        func m(_ cur: DragSwitch.Mode, _ x: CGFloat, _ y: CGFloat, key: Bool = false, flow f: CGRect? = flow) -> DragSwitch.Mode {
            DragSwitch.mode(current: cur, start: s, pointer: CGPoint(x: x, y: y), flow: f, boxKey: key)
        }
        check("rule: inside stays text", m(.text, 150, 130) == .text, "")
        check("rule: 44 pt right stays text, 45 is a box", m(.text, 244, 130) == .text && m(.text, 245, 130) == .box, "")
        check("rule: 28 pt below stays text, 29 is a box", m(.text, 150, 188) == .text && m(.text, 150, 189) == .box, "")
        check("rule: a box comes back within 20/12 pt", m(.box, 221, 130) == .box && m(.box, 220, 130) == .text
            && m(.box, 150, 173) == .box && m(.box, 150, 172) == .text, "")
        check("rule: the box key forces a box", m(.text, 150, 130, key: true) == .box && m(.box, 150, 130, key: true) == .box, "")
        check("rule: off text is a box", m(.text, 150, 130, flow: nil) == .box, "")
        let word = CGRect(x: 110, y: 104, width: 30, height: 14)
        let right = DragSwitch.box(start: s, pointer: CGPoint(x: 300, y: 200), word: word)
        let left = DragSwitch.box(start: s, pointer: CGPoint(x: 20, y: 20), word: word)
        check("rule: the box starts outside the start word", right.minX == 107 && right.minY == 101
            && left.maxX == 143 && left.maxY == 121, "\(SelectLookCheck.box(right)) \(SelectLookCheck.box(left))")
        check("rule: Option is the box key, ⌘ in a ⌃⌥ hold",
              DragSwitch.key(holdKeys: [.control, .option], held: false) == .maskAlternate
                && DragSwitch.key(holdKeys: [.control, .option], held: true) == .maskCommand
                && DragSwitch.key(holdKeys: [.control, .shift], held: true) == .maskAlternate, "")
    }

    private static func run(_ panel: PanelController, _ window: SwitchWindow, _ dir: URL) async {
        ruleCases()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? await Task.sleep(for: .milliseconds(800))
        panel.selectHold(true)
        try? await Task.sleep(for: .milliseconds(1500))
        guard let clip = panel.clipperForCheck else { say("select mode did not start"); exit(1) }
        let state = clip.stateForCheck
        let picker = state.screenPicker
        let hold = CGEventFlags(rawValue: UInt64(SelectTrigger.keys.rawValue))
        let boxKey = clip.boxKeyForCheck
        // Wait for the screen's text to be read.
        try? await Task.sleep(for: .milliseconds(900))

        func mode() -> String { state.dragBox ? "b" : "t" }
        /// Presses at `a` and moves through `points`, each in a few steps. The modes after each point.
        func drag(_ a: CGPoint, through points: [CGPoint], flags: CGEventFlags = [], steps: Int = 4) async -> [String] {
            clip.cancelDragForCheck()
            clip.hoverForCheck(a)
            try? await Task.sleep(for: .milliseconds(300))
            var modes: [String] = []
            var from = a
            for q in points {
                for i in 1...steps {
                    let t = CGFloat(i) / CGFloat(steps)
                    clip.dragForCheck(from: a, to: CGPoint(x: from.x + (q.x - from.x) * t, y: from.y + (q.y - from.y) * t), flags: hold.union(flags))
                    try? await Task.sleep(for: .milliseconds(60))
                }
                // The flow and the words come off the main thread: the same point again once they have.
                try? await Task.sleep(for: .milliseconds(150))
                clip.dragForCheck(from: a, to: q, flags: hold.union(flags))
                modes.append(mode())
                from = q
            }
            return modes
        }
        func flips(_ modes: [String]) -> Int { zip(modes, modes.dropFirst()).filter { $0 != $1 }.count }
        func shot(_ name: String, around: CGRect) {
            let file = dir.appendingPathComponent(name)
            let r = around.insetBy(dx: -16, dy: -16)
            let capture = Process()
            capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            capture.arguments = ["-x", "-R", "\(Int(r.minX)),\(Int(r.minY)),\(Int(r.width)),\(Int(r.height))", file.path]
            try? capture.run()
            capture.waitUntilExit()
            say("\(name): \(state.highlight.map(SelectLookCheck.box) ?? "none") \(state.textLines != nil ? "text" : "box")")
        }
        let p1 = window.block("p1"), p2 = window.block("p2"), title = window.block("title")
        say("window \(SelectLookCheck.box(window.frame)), buttons \(window.buttonFrames.map(SelectLookCheck.box).joined(separator: " "))")

        // A drag over three lines of one paragraph stays text.
        var m = await drag(p1.point(line: 0, at: 0.3), through: [p1.point(line: 1, at: 0.5), p1.point(line: 2, at: 0.6)])
        check("three lines of one paragraph stay text", !m.contains("b") && (picker.textRun?.lines.count ?? 0) >= 3,
              "modes \(m.joined()), \(picker.textRun?.lines.count ?? 0) line(s)")

        // From paragraph 1 into paragraph 2 stays text.
        m = await drag(p1.point(line: 1, at: 0.4), through: [p1.point(line: 2, at: 0.5), p2.point(line: 1, at: 0.5)])
        let reaches = (picker.textRun?.bounds.maxY ?? 0) > p2.lineRect(1).minY
        check("paragraph 1 into paragraph 2 stays text", !m.contains("b") && reaches,
              "modes \(m.joined()), words reach paragraph 2: \(reaches)")

        // 30 pt past the flow's right edge, on a line end, stays text; the two states of one drag.
        let a = p1.point(line: 0, at: 0.5)
        _ = await drag(a, through: [p1.point(line: 0, at: 0.9)])
        let flow = picker.dragFlow?.bounds ?? p1.frame.union(p2.frame)
        say("flow from paragraph 1: \(SelectLookCheck.box(flow))")
        let y0 = p1.lineRect(0).midY
        m = await drag(a, through: [CGPoint(x: flow.maxX + 30, y: y0)])
        check("an overshoot of 30 pt past a line end stays text", m.last == "t", "modes \(m.joined())")
        shot("switch-text.png", around: window.frame)
        m = await drag(a, through: [CGPoint(x: flow.maxX + 30, y: y0), CGPoint(x: flow.maxX + 70, y: y0 + 40)])
        shot("switch-box.png", around: window.frame)
        let origin = state.drag.map { CGPoint(x: $0.minX, y: $0.minY) }
        let startWord = picker.dragFlow?.startWord
        check("leaving the flow gives a box that holds the start word", m.last == "b"
            && startWord.map { w in origin.map { $0.x <= w.minX && $0.y <= w.minY } ?? false } ?? false,
            "modes \(m.joined()), box \(state.drag.map(SelectLookCheck.box) ?? "none"), start word \(startWord.map(SelectLookCheck.box) ?? "none")")

        // Out and back in the same drag gives text again.
        m = await drag(a, through: [CGPoint(x: flow.maxX + 60, y: y0), CGPoint(x: flow.maxX + 10, y: y0)])
        check("out and back gives text again", m == ["b", "t"], "modes \(m.joined())")

        // A pointer in the band between the two edges does not flip twice.
        let xs: [CGFloat] = [30, 43, 30, 43, 46, 30, 46, 30, 43]
        m = await drag(a, through: xs.map { CGPoint(x: flow.maxX + $0, y: y0) }, steps: 2)
        check("a pointer on the edge band flips once", flips(m) == 1 && m.last == "b", "modes \(m.joined())")

        // The box key forces a box at once, from the press; up again, the rule is back.
        let press = p1.point(line: 1, at: 0.3)
        m = await drag(press, through: [p1.point(line: 1, at: 0.6)], flags: boxKey)
        let fromPress = state.drag.map { abs($0.minX - press.x) < 0.5 && abs($0.minY - press.y) < 0.5 } ?? false
        check("the box key at the press forces a box from the press", m == ["b"] && fromPress,
              "modes \(m.joined()), box \(state.drag.map(SelectLookCheck.box) ?? "none") press \(Int(press.x)),\(Int(press.y))")
        m = await drag(press, through: [p1.point(line: 1, at: 0.6)])
        clip.flagsForCheck(hold.union(boxKey))
        m.append(mode())
        clip.flagsForCheck(hold)
        m.append(mode())
        check("the box key during a drag forces a box, and up again gives text", m == ["t", "b", "t"], "modes \(m.joined())")

        // From a card's title down over the card becomes a box: a divider is between the title and the body.
        m = await drag(title.point(line: 0, at: 0.3), through: [CGPoint(x: title.point(line: 0, at: 0.6).x, y: window.cardFrame.maxY - 12)])
        let titleFlow = picker.dragFlow?.bounds
        check("a drag from a card title down over the card becomes a box", m.last == "b",
              "modes \(m.joined()), title flow \(titleFlow.map(SelectLookCheck.box) ?? "none")")

        // From a button's title over the next buttons becomes a box.
        let buttons = window.buttonFrames
        if buttons.count == 3 {
            m = await drag(CGPoint(x: buttons[0].midX - 10, y: buttons[0].midY),
                           through: [CGPoint(x: buttons[1].midX, y: buttons[1].midY), CGPoint(x: buttons[2].midX, y: buttons[2].midY)])
            check("a drag from a button title over the next buttons becomes a box", m.last == "b",
                  "modes \(m.joined()), flow \(picker.dragFlow.map { SelectLookCheck.box($0.bounds) } ?? "none"), text start \(picker.dragsText.map(String.init) ?? "?")")
        } else {
            check("a drag from a button title over the next buttons becomes a box", false, "no buttons")
        }
        clip.cancelDragForCheck()
        say(failed == 0 ? "all passed" : "\(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
}

/// The test window: two paragraphs, a card and three buttons, on a light page.
@MainActor
private final class SwitchWindow {
    struct Block {
        let frame: CGRect // global
        let manager: NSLayoutManager
        let container: NSTextContainer
        let origin: CGPoint // global

        /// Line `n`'s used rect, global.
        func lineRect(_ n: Int) -> CGRect {
            var rects: [CGRect] = []
            manager.enumerateLineFragments(forGlyphRange: manager.glyphRange(for: container)) { _, used, _, _, _ in rects.append(used) }
            return rects[min(n, rects.count - 1)].offsetBy(dx: origin.x, dy: origin.y)
        }
        /// A point on line `n`, `at` of the way across it.
        func point(line n: Int, at t: CGFloat) -> CGPoint {
            let r = lineRect(n)
            return CGPoint(x: r.minX + r.width * t, y: r.midY)
        }
    }

    private let window: NSWindow
    private let view = SwitchView()
    private var buttons: [NSButton] = []

    init() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 560), styleMask: [.titled],
                          backing: .buffered, defer: false)
        window.title = "Drag switch test"
        window.isReleasedWhenClosed = false
        // A light page in either system appearance: dark buttons do not show on white.
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = view
        for (i, name) in ["Approve", "Edit", "Skip"].enumerated() {
            let b = NSButton(title: name, target: nil, action: nil)
            b.bezelStyle = .push
            b.frame = NSRect(x: 40 + CGFloat(i) * 100, y: 470, width: 92, height: 32)
            view.addSubview(b)
            buttons.append(b)
        }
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

    var frame: CGRect { global(view.bounds) }
    var cardFrame: CGRect { global(view.card) }
    var buttonFrames: [CGRect] { buttons.map { global($0.frame) } }

    func block(_ name: String) -> Block {
        let b = view.blocks.first { $0.name == name }!
        let o = global(CGRect(origin: b.origin, size: CGSize(width: 1, height: 1))).origin
        let used = b.manager.usedRect(for: b.container).offsetBy(dx: b.origin.x, dy: b.origin.y)
        return Block(frame: global(used), manager: b.manager, container: b.container, origin: o)
    }
}

/// Draws the page. Not an Accessibility element: the picker reads its text from the picture.
private final class SwitchView: NSView {
    struct TextBlock {
        let name: String
        let storage: NSTextStorage
        let manager: NSLayoutManager
        let container: NSTextContainer
        let origin: CGPoint
    }

    private(set) var blocks: [TextBlock] = []
    let card = CGRect(x: 40, y: 270, width: 500, height: 170)
    private var divider: CGRect { CGRect(x: card.minX + 16, y: card.minY + 46, width: card.width - 32, height: 1) }
    private var thumbnail: CGRect { CGRect(x: card.minX + 16, y: card.minY + 60, width: 90, height: 90) }
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        let ink = NSColor(srgbRed: 0.12, green: 0.12, blue: 0.13, alpha: 1)
        func add(_ name: String, _ text: String, font: NSFont, width: CGFloat, at origin: CGPoint) {
            let storage = NSTextStorage(string: text, attributes: [.font: font, .foregroundColor: ink])
            let manager = NSLayoutManager()
            storage.addLayoutManager(manager)
            let container = NSTextContainer(size: CGSize(width: width, height: 400))
            container.lineFragmentPadding = 0
            manager.addTextContainer(container)
            manager.ensureLayout(for: container)
            blocks.append(TextBlock(name: name, storage: storage, manager: manager, container: container, origin: origin))
        }
        let body = NSFont.systemFont(ofSize: 15)
        add("p1", "Select mode reads the text on any screen and lets you point at the words you mean. A drag over the "
            + "words selects them as a text editor does, line by line, and the selection grows by one word at a time.",
            font: body, width: 500, at: CGPoint(x: 40, y: 30))
        let p1Height = blocks[0].manager.usedRect(for: blocks[0].container).height
        add("p2", "A second paragraph follows close below the first one, so a drag can run on from one paragraph into "
            + "the next and stay text. It holds three lines of made-up words as well, for the test.",
            font: body, width: 500, at: CGPoint(x: 40, y: 30 + p1Height + 12))
        add("title", "Weekly report", font: .boldSystemFont(ofSize: 16), width: 300, at: CGPoint(x: card.minX + 16, y: card.minY + 16))
        add("body", "Three items moved this week and two wait for a review. The next report comes on Friday.",
            font: NSFont.systemFont(ofSize: 14), width: card.width - 140, at: CGPoint(x: card.minX + 122, y: card.minY + 64))
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.setFill()
        bounds.fill()
        let path = NSBezierPath(roundedRect: card, xRadius: 10, yRadius: 10)
        NSColor(white: 0.97, alpha: 1).setFill()
        path.fill()
        NSColor(white: 0.78, alpha: 1).setStroke()
        path.lineWidth = 1
        path.stroke()
        NSColor(white: 0.8, alpha: 1).setFill()
        divider.fill()
        NSColor(srgbRed: 0.55, green: 0.7, blue: 0.85, alpha: 1).setFill()
        NSBezierPath(roundedRect: thumbnail, xRadius: 6, yRadius: 6).fill()
        for b in blocks {
            let g = b.manager.glyphRange(for: b.container)
            b.manager.drawGlyphs(forGlyphRange: g, at: b.origin)
        }
    }
}
