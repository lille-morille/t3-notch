import AppKit

/// `T3Notch --drag-switch <dir>`: checks when a drag in select mode selects words and when it
/// becomes a box (`DragSwitch`). It prints the rule's own cases, then shows two test windows of
/// made-up text: a page drawn as a picture (two paragraphs, a card with a divider under its
/// title, a row of buttons) and a chat message with an Accessibility tree (a paragraph, a
/// one-line paragraph and a list of three items, with a Copy button beside the message). It
/// runs select mode over them and drags as the event tap gets the events. Each case prints
/// `drag-switch: PASS|FAIL <name>` with the modes it went through (t text, b box). It saves
/// `switch-text.png` (a drag 60 pt past the text, still text), `switch-box.png` (the same drag
/// as a box) and `flow-message.png` (a drag over the whole message) to `<dir>` and quits, with
/// exit code 1 when a case fails. Each test window goes to a corner of the screen where nothing
/// covers it (`CheckWindows`); with none free, the check fails at once and says what covers it.
/// It sends nothing and needs Accessibility and Screen Recording.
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
        let window = SwitchWindow(), message = MessageWindow()
        keep = [window, message]
        Task { await run(panel, window, message, dir) }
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

    /// The rule alone, with a flow of 100x60 at 100,100: a small flow (one line, a control) and
    /// prose.
    private static func ruleCases() {
        let bounds = CGRect(x: 100, y: 100, width: 100, height: 60), s = CGPoint(x: 120, y: 110)
        let small = TextFlow(bounds: bounds), prose = TextFlow(bounds: bounds, prose: true)
        func m(_ cur: DragSwitch.Mode, _ x: CGFloat, _ y: CGFloat, key: Bool = false, flow f: TextFlow? = small) -> DragSwitch.Mode {
            DragSwitch.mode(current: cur, start: s, pointer: CGPoint(x: x, y: y), flow: f, boxKey: key)
        }
        check("rule: inside stays text", m(.text, 150, 130) == .text && m(.text, 150, 130, flow: prose) == .text, "")
        check("rule: small flow, 44 pt right stays text, 45 is a box", m(.text, 244, 130) == .text && m(.text, 245, 130) == .box, "")
        check("rule: small flow, 28 pt below stays text, 29 is a box", m(.text, 150, 188) == .text && m(.text, 150, 189) == .box, "")
        check("rule: small flow, a box comes back within 20/12 pt", m(.box, 221, 130) == .box && m(.box, 220, 130) == .text
            && m(.box, 150, 173) == .box && m(.box, 150, 172) == .text, "")
        check("rule: prose, 120 pt right stays text, 121 is a box",
              m(.text, 320, 130, flow: prose) == .text && m(.text, 321, 130, flow: prose) == .box, "")
        check("rule: prose, 72 pt below stays text, 73 is a box",
              m(.text, 150, 232, flow: prose) == .text && m(.text, 150, 233, flow: prose) == .box, "")
        check("rule: prose, a box comes back within 60/36 pt",
              m(.box, 261, 130, flow: prose) == .box && m(.box, 260, 130, flow: prose) == .text
                && m(.box, 150, 197, flow: prose) == .box && m(.box, 150, 196, flow: prose) == .text, "")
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

    private static func run(_ panel: PanelController, _ window: SwitchWindow, _ message: MessageWindow, _ dir: URL) async {
        ruleCases()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // A window, dialog or banner over a test window makes every pick there wrong: one clear
        // failure, not a list of wrong ones.
        if let cover = await window.show() {
            check("the drag switch test window has a free place on the screen", false, cover)
            exit(1)
        }
        if let cover = await message.show(avoid: window.outer) {
            check("the message test window has a free place on the screen", false, cover)
            exit(1)
        }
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
        /// Presses at `a` and moves towards `b` in `step` pt steps; the distance from `a` where the
        /// drag became a box (nil: it stayed text).
        func boxAt(_ a: CGPoint, towards b: CGPoint, step: CGFloat = 4) async -> CGFloat? {
            clip.cancelDragForCheck()
            clip.hoverForCheck(a)
            try? await Task.sleep(for: .milliseconds(300))
            let length = hypot(b.x - a.x, b.y - a.y)
            var d: CGFloat = 0
            while d < length {
                d = min(length, d + step)
                let q = CGPoint(x: a.x + (b.x - a.x) * d / length, y: a.y + (b.y - a.y) * d / length)
                clip.dragForCheck(from: a, to: q, flags: hold)
                try? await Task.sleep(for: .milliseconds(d < 12 ? 300 : 40))
                if d < 12 { clip.dragForCheck(from: a, to: q, flags: hold) }
                if state.dragBox { return d }
            }
            return nil
        }
        func shot(_ name: String, around: CGRect) {
            let file = dir.appendingPathComponent(name)
            let r = around.insetBy(dx: -16, dy: -16)
            let capture = Process()
            capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            capture.arguments = ["-x", "-R", "\(Int(r.minX)),\(Int(r.minY)),\(Int(r.width)),\(Int(r.height))", file.path]
            try? capture.run()
            capture.waitUntilExit()
            say("\(name): \(state.highlight.map(SelectLookCheck.box) ?? "none") \(SelectLookCheck.look(state))")
        }
        let p1 = window.block("p1"), p2 = window.block("p2"), title = window.block("title")
        say("window \(SelectLookCheck.box(window.frame)), buttons \(window.buttonFrames.map(SelectLookCheck.box).joined(separator: " "))")
        // The whole screen's text comes late on a busy Mac: wait until a drag in paragraph 1 finds
        // both paragraphs as one flow.
        let warm = ContinuousClock.now
        repeat {
            _ = await drag(p1.point(line: 0, at: 0.3), through: [p1.point(line: 0, at: 0.6)])
            try? await Task.sleep(for: .milliseconds(400))
        } while !(picker.dragFlow?.bounds.maxY ?? 0 > p2.lineRect(1).minY) && ContinuousClock.now - warm < .seconds(20)
        say("screen text ready after \(Int((ContinuousClock.now - warm).components.seconds)) s")

        // A drag over three lines of one paragraph stays text.
        var m = await drag(p1.point(line: 0, at: 0.3), through: [p1.point(line: 1, at: 0.5), p1.point(line: 2, at: 0.6)])
        check("three lines of one paragraph stay text", !m.contains("b") && (picker.textRun?.lines.count ?? 0) >= 3,
              "modes \(m.joined()), \(picker.textRun?.lines.count ?? 0) line(s)")

        // From paragraph 1 into paragraph 2 stays text.
        m = await drag(p1.point(line: 1, at: 0.4), through: [p1.point(line: 2, at: 0.5), p2.point(line: 1, at: 0.5)])
        let reaches = (picker.textRun?.bounds.maxY ?? 0) > p2.lineRect(1).minY
        check("paragraph 1 into paragraph 2 stays text", !m.contains("b") && reaches,
              "modes \(m.joined()), words reach paragraph 2: \(reaches)")

        // 60 pt past the flow's right edge, on a line end, stays text; the two states of one drag.
        let a = p1.point(line: 0, at: 0.5)
        _ = await drag(a, through: [p1.point(line: 0, at: 0.9)])
        let flow = picker.dragFlow?.bounds ?? p1.frame.union(p2.frame)
        say("flow from paragraph 1: \(SelectLookCheck.box(flow)), prose \(picker.dragFlow?.prose == true)")
        let y0 = p1.lineRect(0).midY
        m = await drag(a, through: [CGPoint(x: flow.maxX + 60, y: y0)])
        check("an overshoot of 60 pt past a line end stays text", m.last == "t", "modes \(m.joined())")
        shot("switch-text.png", around: window.frame)
        m = await drag(a, through: [CGPoint(x: flow.maxX + 60, y: y0), CGPoint(x: flow.maxX + 140, y: y0 + 40)])
        shot("switch-box.png", around: window.frame)
        let origin = state.drag.map { CGPoint(x: $0.minX, y: $0.minY) }
        let startWord = picker.dragFlow?.startWord
        check("leaving the flow gives a box that holds the start word", m.last == "b"
            && startWord.map { w in origin.map { $0.x <= w.minX && $0.y <= w.minY } ?? false } ?? false,
            "modes \(m.joined()), box \(state.drag.map(SelectLookCheck.box) ?? "none"), start word \(startWord.map(SelectLookCheck.box) ?? "none")")

        // Out and back in the same drag gives text again.
        m = await drag(a, through: [CGPoint(x: flow.maxX + 130, y: y0), CGPoint(x: flow.maxX + 50, y: y0)])
        check("out and back gives text again", m == ["b", "t"], "modes \(m.joined())")

        // A pointer in the band between the two edges does not flip twice.
        let xs: [CGFloat] = [110, 119, 110, 119, 122, 110, 122, 110, 119]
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
        let titleFlow = picker.dragFlow
        let down = await boxAt(title.point(line: 0, at: 0.3), towards: CGPoint(x: title.point(line: 0, at: 0.3).x, y: window.cardFrame.maxY - 12))
        let pastTitle = down.map { title.point(line: 0, at: 0.3).y + $0 - (titleFlow?.bounds.maxY ?? 0) }
        check("a drag from a card title down over the card becomes a box", m.last == "b" && titleFlow?.prose == false,
              "modes \(m.joined()), title flow \(titleFlow.map { SelectLookCheck.box($0.bounds) } ?? "none") prose \(titleFlow?.prose == true), "
                + "a box \(pastTitle.map { "\(Int($0)) pt below the title" } ?? "never")")

        // From a button's title over the next buttons becomes a box.
        let buttons = window.buttonFrames
        if buttons.count == 3 {
            m = await drag(CGPoint(x: buttons[0].midX - 10, y: buttons[0].midY),
                           through: [CGPoint(x: buttons[1].midX, y: buttons[1].midY), CGPoint(x: buttons[2].midX, y: buttons[2].midY)])
            let buttonFlow = picker.dragFlow
            let start = CGPoint(x: buttons[0].midX - 10, y: buttons[0].midY)
            let right = await boxAt(start, towards: CGPoint(x: buttons[2].maxX, y: buttons[0].midY))
            let pastButton = right.map { start.x + $0 - (buttonFlow?.bounds.maxX ?? 0) }
            check("a drag from a button title over the next buttons becomes a box", m.last == "b",
                  "modes \(m.joined()), flow \(buttonFlow.map { SelectLookCheck.box($0.bounds) } ?? "none") prose \(buttonFlow?.prose == true), "
                    + "text start \(picker.dragsText.map(String.init) ?? "?"), a box \(pastButton.map { "\(Int($0)) pt past the button" } ?? "never")")
        } else {
            check("a drag from a button title over the next buttons becomes a box", false, "no buttons")
        }
        // A chat message (Accessibility text only): from a word in paragraph 1, through paragraph 2,
        // to the last list item stays text and gives the words in order, without the bullets.
        let first = message.point(block: 0, line: 0, at: 0.25), last = message.point(block: 4, line: 0, at: 0.97)
        m = await drag(first, through: [message.point(block: 0, line: 1, at: 0.5), message.point(block: 1, line: 0, at: 0.5),
                                        message.point(block: 2, line: 0, at: 0.6), message.point(block: 3, line: 0, at: 0.6), last])
        let text = picker.textRun?.text ?? ""
        let markers = picker.dragFlow?.markers.count ?? 0
        let order = message.checkWords.map { text.range(of: $0)?.lowerBound }
        let inOrder = !order.contains(nil) && zip(order, order.dropFirst()).allSatisfy { $0! < $1! }
        let noBullets = !text.contains("•")
        check("a drag over a chat message runs over its paragraphs and list as one text",
              !m.contains("b") && inOrder && noBullets && markers == 3,
              "modes \(m.joined()), flow \(picker.dragFlow.map { SelectLookCheck.box($0.bounds) } ?? "none"), \(markers) marker(s), "
                + "words in order \(inOrder), no bullets \(noBullets), text \(text.debugDescription)")
        shot("flow-message.png", around: message.frame)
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

    /// Shows the window in a corner of the screen where nothing covers it; else what covers it.
    func show() async -> String? {
        await CheckWindows.place(window, at: CheckWindows.corners(for: window.frame.size))
    }

    /// The whole window, title bar too, global points.
    var outer: CGRect {
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        return CGRect(x: window.frame.minX, y: top - window.frame.maxY, width: window.frame.width, height: window.frame.height)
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

/// The chat message window: a message of a paragraph, a one-line paragraph and a list of three
/// items, drawn as text, with an Accessibility tree as a web view gives it (groups, static
/// text, a list with list markers). A Copy button beside the message is not text, so the
/// message is the text container (`TextContainer`), not the window.
@MainActor
private final class MessageWindow {
    private let window: NSWindow
    private let host = MessageHost()

    init() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 300), styleMask: [.titled],
                          backing: .buffered, defer: false)
        window.title = "Message test"
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
    }

    /// Shows the window in a corner of the screen where nothing covers it, apart from `avoid`
    /// (the other test window); else what covers it.
    func show(avoid: CGRect) async -> String? {
        await CheckWindows.place(window, at: CheckWindows.corners(for: window.frame.size), avoid: [avoid.insetBy(dx: -8, dy: -8)])
    }

    private func global(_ r: CGRect) -> CGRect {
        let s = window.convertToScreen(host.convert(r, to: nil))
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        return CGRect(x: s.minX, y: top - s.maxY, width: s.width, height: s.height)
    }

    var frame: CGRect { global(host.bounds) }

    /// A point on line `line` of block `block` (0 and 1 the paragraphs, 2 to 4 the items),
    /// `at` of the way across it.
    func point(block: Int, line: Int, at t: CGFloat) -> CGPoint {
        let r = global(host.message.convert(host.message.lineRects(block)[line], to: host))
        return CGPoint(x: r.minX + r.width * t, y: r.midY)
    }

    /// Words that must come in this order in a drag over the whole message.
    var checkWords: [String] { ["twice", "changed", "lock", "checks", "once"] }
}

/// The window's content: the message and a Copy button, one Accessibility group.
private final class MessageHost: NSView {
    let message = MessageView(frame: NSRect(x: 20, y: 16, width: 520, height: 230))
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        addSubview(message)
        let copy = NSButton(title: "Copy", target: nil, action: nil)
        copy.bezelStyle = .push
        copy.frame = NSRect(x: 20, y: 252, width: 80, height: 32)
        addSubview(copy)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.setFill()
        bounds.fill()
    }
}

/// The message: draws its blocks and gives them as Accessibility elements.
private final class MessageView: NSView {
    private struct Block {
        let storage: NSTextStorage
        let manager: NSLayoutManager
        let container: NSTextContainer
        let origin: CGPoint
        /// The list marker, for an item.
        let marker: CGRect?
    }

    private var blocks: [Block] = []
    private var tree: [MessageElement] = []
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        let ink = NSColor(srgbRed: 0.12, green: 0.12, blue: 0.13, alpha: 1)
        let font = NSFont.systemFont(ofSize: 15)
        var y: CGFloat = 4
        func add(_ text: String, indent: CGFloat, item: Bool, gap: CGFloat) {
            let storage = NSTextStorage(string: text, attributes: [.font: font, .foregroundColor: ink])
            let manager = NSLayoutManager()
            storage.addLayoutManager(manager)
            let container = NSTextContainer(size: CGSize(width: 500 - indent, height: 400))
            container.lineFragmentPadding = 0
            manager.addTextContainer(container)
            manager.ensureLayout(for: container)
            let used = manager.usedRect(for: container)
            let marker = item ? CGRect(x: indent - 16, y: y, width: 10, height: used.height) : nil
            blocks.append(Block(storage: storage, manager: manager, container: container, origin: CGPoint(x: indent, y: y), marker: marker))
            y += used.height + gap
        }
        add("The import job ran twice last night, and the second run wrote the same rows again over the ones "
            + "that the first run had written an hour before.", indent: 4, item: false, gap: 14)
        add("Here is what I changed:", indent: 4, item: false, gap: 14)
        add("A lock file stops a second run while one is busy.", indent: 28, item: true, gap: 6)
        add("The job checks the last run's time before it starts.", indent: 28, item: true, gap: 6)
        add("A test covers two runs that start at once.", indent: 28, item: true, gap: 0)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        buildTree()
    }

    required init?(coder: NSCoder) { fatalError() }

    /// The line rects of block `n`, in this view.
    func lineRects(_ n: Int) -> [CGRect] {
        let b = blocks[n]
        var rects: [CGRect] = []
        b.manager.enumerateLineFragments(forGlyphRange: b.manager.glyphRange(for: b.container)) { _, used, _, _, _ in
            rects.append(used.offsetBy(dx: b.origin.x, dy: b.origin.y))
        }
        return rects
    }

    private func textFrame(_ n: Int) -> CGRect { lineRects(n).reduce(CGRect.null) { $0.union($1) } }

    /// Two paragraph groups with their static text, and a list of three items, each a group of
    /// a list marker and a static text.
    private func buildTree() {
        func element(_ role: NSAccessibility.Role, _ frame: CGRect, value: String? = nil, parent: Any, kids: [MessageElement] = []) -> MessageElement {
            let e = MessageElement(view: self, local: frame)
            e.setAccessibilityRole(role)
            if let value { e.setAccessibilityValue(value) }
            e.setAccessibilityParent(parent)
            e.kids = kids
            for k in kids { k.setAccessibilityParent(e) }
            return e
        }
        var top: [MessageElement] = []
        for n in 0..<2 {
            let text = element(.staticText, textFrame(n), value: blocks[n].storage.string, parent: self)
            top.append(element(.group, textFrame(n), parent: self, kids: [text]))
        }
        var items: [MessageElement] = []
        for n in 2..<5 {
            let marker = element(NSAccessibility.Role(rawValue: "AXListMarker"), blocks[n].marker!, value: "•", parent: self)
            let text = element(.staticText, textFrame(n), value: blocks[n].storage.string, parent: self)
            items.append(element(.group, textFrame(n).union(blocks[n].marker!), parent: self, kids: [marker, text]))
        }
        let list = element(.list, items.reduce(CGRect.null) { $0.union($1.local) }, parent: self, kids: items)
        top.append(list)
        tree = top
    }

    // Accessibility asks on the main thread (`OwnAccessibility`).
    override func accessibilityChildren() -> [Any]? {
        nonisolated(unsafe) var kids: [Any]?
        MainActor.assumeIsolated { kids = tree }
        return kids
    }

    override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        nonisolated(unsafe) var elements: [MessageElement] = []
        MainActor.assumeIsolated { elements = tree }
        for e in elements where NSPointInRect(point, e.accessibilityFrame()) { return e.accessibilityHitTest(point) }
        return self
    }

    override func draw(_ dirtyRect: NSRect) {
        let ink = NSColor(srgbRed: 0.12, green: 0.12, blue: 0.13, alpha: 1)
        for b in blocks {
            b.manager.drawGlyphs(forGlyphRange: b.manager.glyphRange(for: b.container), at: b.origin)
            if let m = b.marker {
                let dot = CGRect(x: m.midX - 2.5, y: m.minY + 8, width: 5, height: 5)
                ink.setFill()
                NSBezierPath(ovalIn: dot).fill()
            }
        }
    }
}

/// One Accessibility element of the message, framed in its view.
private final class MessageElement: NSAccessibilityElement {
    weak var view: NSView?
    let local: CGRect
    var kids: [MessageElement] = []

    init(view: NSView, local: CGRect) {
        self.view = view
        self.local = local
        super.init()
    }

    override func accessibilityFrame() -> NSRect {
        let view = view
        let local = local
        return MainActor.assumeIsolated {
            guard let view, let window = view.window else { return .zero }
            return window.convertToScreen(view.convert(local, to: nil))
        }
    }

    override func accessibilityChildren() -> [Any]? { kids.isEmpty ? nil : kids }

    override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        for k in kids where NSPointInRect(point, k.accessibilityFrame()) { return k.accessibilityHitTest(point) }
        return self
    }
}
