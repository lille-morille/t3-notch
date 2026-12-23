import AppKit

/// `--pick-check x,y [x,y ...] [--pick-dot x,y] [--pick-drag x,y x,y] [--pick-shot <file>] [--pick-settle] [--pick-context]`
/// runs the picker at each
/// point (global points, top-left origin) as select mode's pointer would, prints the pick,
/// every level and the windows there, and quits. Run it from a shell that has Accessibility
/// and Screen Recording (it uses the shell's grants).
///
/// As in select mode, a click-through overlay covers every screen for the run. It is faintly
/// red, so a picture that shows red has the overlay in it. `--pick-dot x,y` also shows a small
/// window of T3 Notch at that point, as the status dot is, under a wider clear window one level
/// up that lets clicks through, as the dot's drawing is. `--pick-shot` saves the frozen
/// picture of the main screen, as select mode takes it at the start. `--pick-settle` holds the
/// pointer still for 0.8 s at each point and prints the pick after that. `--pick-context` prints
/// what a comment on the last pick would send about it, and the eval case routing would keep.
/// `--pick-drag x,y x,y` drags from the first point to the second in ten steps, as select
/// mode does, and prints the words it selects (one box per line) and their text; the
/// context is then of that pick.
@MainActor
enum PickCheck {
    static func runIfAsked() {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--pick-check") else { return }
        let points = args[(i + 1)...].prefix { !$0.hasPrefix("--") }.compactMap(point)
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        // Answers Accessibility requests for its own windows, as the running app does.
        NSApp.finishLaunching()
        let picker = ScreenPicker()
        picker.screens = ScreenSpace.screens
        let overlays = NSScreen.screens.map { screen in
            let w = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            w.level = .screenSaver
            w.ignoresMouseEvents = true
            w.backgroundColor = NSColor.red.withAlphaComponent(0.08)
            w.isOpaque = false
            w.orderFrontRegardless()
            return w
        }
        picker.hide(overlays)
        var dot: NSPanel?, dotDrawing: NSPanel?
        if let d = value(after: "--pick-dot").flatMap(point) {
            let h = NSScreen.screens.first?.frame.maxY ?? 0
            let w = NSPanel(contentRect: NSRect(x: d.x - 20, y: h - d.y - 10, width: 40, height: 20),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            w.level = .statusBar
            w.backgroundColor = .systemGreen
            w.contentView = NSButton(title: "Dot", target: nil, action: nil)
            w.orderFrontRegardless()
            dot = w
            let drawing = NSPanel(contentRect: w.frame.insetBy(dx: -120, dy: -20),
                                  styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            drawing.level = .statusBar + 1
            drawing.ignoresMouseEvents = true
            drawing.backgroundColor = .clear
            drawing.isOpaque = false
            drawing.orderFrontRegardless()
            dotDrawing = drawing
        }
        // As select mode starts: the screen content ahead, the picture at the start.
        picker.begin(freeze: false, accept: { true }, textFound: {})
        spin(1.0)
        let settle = args.contains("--pick-settle")
        for p in points {
            var answered = false
            let start = ContinuousClock.now
            picker.point(at: p, accept: { true }) { _ in answered = true }
            while !answered, ContinuousClock.now - start < .seconds(3) { spin(0.002) }
            let ms = Int(((ContinuousClock.now - start).seconds * 1000).rounded())
            // A still pointer: the picker may ask again while an app builds its tree.
            if settle { spin(0.8) }
            print("@ \(Int(p.x)),\(Int(p.y))  \(answered ? "\(ms) ms" : "no answer in 3 s")")
            if let pick = picker.current { print("  pick: \(line(pick))") } else { print("  pick: none") }
            for (n, level) in picker.levels.enumerated() { print("  \(n): \(line(level))") }
            print("  windows: " + windowsAt(p).joined(separator: " | "))
        }
        if let i = args.firstIndex(of: "--pick-drag"), args.count > i + 2, let a = point(args[i + 1]), let b = point(args[i + 2]) {
            let start = ContinuousClock.now
            for k in 1...10 {
                let t = CGFloat(k) / 10
                picker.drag(from: a, to: CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
                spin(0.03)
            }
            while picker.dragsText == nil, ContinuousClock.now - start < .seconds(3) { spin(0.005) }
            spin(0.2)
            let ms = Int(((ContinuousClock.now - start).seconds * 1000).rounded())
            let words = picker.dragsText == true
            picker.endDrag()
            print("drag \(Int(a.x)),\(Int(a.y)) → \(Int(b.x)),\(Int(b.y))  \(ms) ms (with 0.5 s of steps)")
            if words, let pick = picker.current {
                print("  pick: \(line(pick))")
                print("  text (\(picker.textRun?.fromPicture == true ? "picture" : "Accessibility")): \(picker.textRun?.text ?? "")")
                for l in picker.textRun?.lines ?? [] { print("  line: \(Int(l.minX)),\(Int(l.minY)) \(Int(l.width))x\(Int(l.height))") }
            } else {
                print("  no text under the start: a rectangle")
            }
        }
        if args.contains("--pick-context"), let pick = picker.current {
            // What a comment on the last pick would send about it (the window image left out).
            var snap = picker.snapshot()!
            Task { (snap.frozen, snap.frozenWindows) = await picker.captureForPick(around: pick.frame); snap.captured = true }
            while !snap.captured { spin(0.01) }
            var entry: JSON?
            if picker.context(of: snap, { ctx in entry = ctx.promptEntry(index: 1, windowImage: nil, detailImage: nil) }) {
                let start = ContinuousClock.now
                while entry == nil, ContinuousClock.now - start < .seconds(3) { spin(0.01) }
            }
            let text = entry.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) }
            print("context: \(text ?? "none")")
            // What routing gets and keeps as an eval case, by the path select mode uses.
            var facts: PickFacts?
            picker.facts(of: snap, quick: false) { _, f in facts = f }
            let start = ContinuousClock.now
            while facts == nil, ContinuousClock.now - start < .seconds(3) { spin(0.01) }
            if let f = facts {
                let selection = RouteSelection(appName: f.app, windowTitle: f.window, host: f.host, path: f.path,
                                               element: f.element, pickedBy: f.pickedBy)
                let trace = RouteTrace(selection: selection, chats: [], signals: RouteCaseSignals(), lastOpened: "")
                let c = RouteLearning.caseObject(trace, name: "check", expect: "", tags: [], image: nil)
                let keys = ["app", "window", "host", "path", "element", "pickedBy"].filter { c[$0] != nil }
                print("case: " + keys.map { "\($0)=\(c[$0]!)" }.joined(separator: " "))
            } else {
                print("case: none")
            }
        }
        if let file = value(after: "--pick-shot") {
            var shots: [FrozenScreen]?
            Task { shots = await ScreenCapture.screens(nil, island: true) }
            while shots == nil { spin(0.01) }
            if let image = shots?.first?.image, let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) {
                try? data.write(to: URL(fileURLWithPath: file))
                print("shot: \(file)")
            } else {
                print("shot: none (Screen Recording?)")
            }
        }
        picker.end()
        spin(0.4) // the switches this run turned on go off again
        picker.forget(overlays)
        overlays.forEach { $0.orderOut(nil) }
        dot?.orderOut(nil)
        dotDrawing?.orderOut(nil)
        exit(0)
    }

    private static func spin(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }

    private static func value(after flag: String) -> String? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: flag), args.indices.contains(i + 1) else { return nil }
        return args[i + 1]
    }

    private static func point(_ s: String) -> CGPoint? {
        let parts = s.split(separator: ",").compactMap { Double($0) }
        return parts.count == 2 ? CGPoint(x: parts[0], y: parts[1]) : nil
    }

    private static func line(_ p: Pick) -> String {
        let f = p.frame.integral
        return "\(p.source.rawValue) \(Int(f.minX)),\(Int(f.minY)) \(Int(f.width))x\(Int(f.height)) \(p.label ?? "-")"
    }

    /// Every on-screen window that holds `p`, front first: owner, layer and size.
    private static func windowsAt(_ p: CGPoint) -> [String] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return [] }
        return list.compactMap { w in
            guard let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  let r = CGRect(dictionaryRepresentation: b as CFDictionary), r.contains(p) else { return nil }
            let owner = w[kCGWindowOwnerName as String] as? String ?? "?"
            let layer = w[kCGWindowLayer as String] as? Int ?? 0
            let alpha = w[kCGWindowAlpha as String] as? Double ?? 1
            return "\(owner) L\(layer)\(alpha < 1 ? " a\(alpha)" : "") \(Int(r.width))x\(Int(r.height))"
        }
    }
}
