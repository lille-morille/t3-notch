import AppKit

/// `T3Notch --select-look <dir>`: shows a test window of made-up text (a light and a dark
/// panel, each a paragraph with a link that wraps and a code span, and a button), runs select
/// mode over it, and drives the pointer, level steps, drags and a click as the event tap gets
/// them (`hoverForCheck`, `dragForCheck`). Hover and the click outline the unit; a drag over
/// words draws them as a text selection. After each step it saves the screen around the panel to
/// `<dir>/<n>-<name>.png` and prints the pick (`select-look:` lines), then quits. It sends
/// nothing and needs Accessibility and Screen Recording. Nothing of the real screen is in the
/// shots: the test window covers the area they show.
///
/// `T3Notch --select-scroll <dir>` checks a scroll after the click, on the same window: the
/// pick moves one level, its text and crop follow, and the note, its focus and the card stay.
/// It picks dragged words, then a link with a click, prints `select-look: PASS|FAIL` lines,
/// saves the card before and after one scroll, and quits (exit code 1 when a case fails).
@MainActor
enum SelectLookCheck {
    static var dir: URL? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(where: { $0 == "--select-look" || $0 == "--select-scroll" || $0 == "--select-multi" }),
              args.indices.contains(i + 1) else { return nil }
        return URL(fileURLWithPath: args[i + 1])
    }
    private static var scroll: Bool { CommandLine.arguments.contains("--select-scroll") }
    private static var multi: Bool { CommandLine.arguments.contains("--select-multi") }
    private static var failed = 0

    private static func check(_ name: String, _ ok: Bool, _ detail: String) {
        if !ok { failed += 1 }
        say("\(ok ? "PASS" : "FAIL") \(name): \(detail)")
    }

    private static var keep: [AnyObject] = []

    static func startIfAsked(_ panel: PanelController) -> Bool {
        guard let dir else { return false }
        panel.selectSendsNothing = true
        let window = LookWindow()
        keep = [window]
        window.show()
        Task {
            if multi { await runMulti(panel, window, dir) }
            else if scroll { await runScroll(panel, window, dir) }
            else { await run(panel, window, dir) }
        }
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
            say("\(file.lastPathComponent): \(state.highlight.map(box) ?? "none") \(look(state))")
        }
        /// One level smaller (`step` < 0) or larger, as a scroll in hover does.
        func step(_ n: Int) async {
            state.screenPicker.step(n)
            try? await Task.sleep(for: .milliseconds(200))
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
            for _ in 0..<4 { await step(-1) }
            await shot("\(panelName)-word-hover", around: page.frame)
            await step(1)
            await shot("\(panelName)-line-hover", around: page.frame)
            state.screenPicker.resetLevel() // the next hovers pick their own level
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

    /// How the overlay draws the highlight: a text selection (dragged words), an outline per
    /// line (a unit that wraps), or one outline box.
    static func look(_ state: ClipState) -> String {
        if let lines = state.textLines {
            return "text selection, \(lines.count) fragment(s): " + lines.map(box).joined(separator: " + ")
                + (state.textSelected ? " selected" : " hover")
        }
        if let lines = state.outlines { return "outline, \(lines.count) line(s): " + lines.map(box).joined(separator: " + ") }
        return "outline box"
    }

    /// A wheel tick: up (+1) grows the pick, down (−1) shrinks it.
    private static func wheel(_ n: Int32) -> NSEvent {
        NSEvent(cgEvent: CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: n, wheel2: 0, wheel3: 0)!)!
    }

    private static func runScroll(_ panel: PanelController, _ window: LookWindow, _ dir: URL) async {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? await Task.sleep(for: .milliseconds(800))
        guard let light = window.page("light") else { say("no page"); exit(1) }
        let note = "A note for the scroll test"
        func start() async -> ClipController? {
            panel.selectHold(true)
            try? await Task.sleep(for: .milliseconds(1500))
            return panel.clipperForCheck
        }
        /// Waits until the card's note field has the keyboard (the overlays took over).
        func cardReady(_ clip: ClipController) async -> Bool {
            for _ in 0..<40 where !clip.commentFocusedForCheck { try? await Task.sleep(for: .milliseconds(100)) }
            return clip.commentFocusedForCheck
        }
        func shot(_ name: String, around: CGRect, _ state: ClipState) async {
            try? await Task.sleep(for: .milliseconds(500))
            let file = dir.appendingPathComponent(name)
            let r = around.insetBy(dx: -16, dy: -16)
            let capture = Process()
            capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            capture.arguments = ["-x", "-R", "\(Int(r.minX)),\(Int(r.minY)),\(Int(r.width)),\(Int(r.height))", file.path]
            try? capture.run()
            capture.waitUntilExit()
            say("\(name): \(state.selection.map(box) ?? "none") \(look(state)) · \(state.screenPicker.label ?? "")")
        }
        /// One scroll at the middle of the pick, and what stayed and what moved.
        func scrollOnce(_ clip: ClipController, _ state: ClipState, _ n: Int32, name: String) async {
            let before = state.selection, card = state.cardArea, label = state.screenPicker.label
            guard let b = before else { return check(name, false, "no pick") }
            let used = clip.scrollForCheck(wheel(n), at: CGPoint(x: b.midX, y: b.midY))
            try? await Task.sleep(for: .milliseconds(400))
            let after = state.selection
            let crop = after.flatMap { state.screenPicker.clip(of: $0) }?.thumbnail.size
            let cropFollows = after.map { a in crop.map { abs($0.width - a.width) < 2 && abs($0.height - a.height) < 2 } ?? false } ?? false
            check(name, used && after.map { !$0.isSame(as: b) } == true && state.screenPicker.label != label && cropFollows
                    && state.comment == note && state.cardArea == card && card != nil && clip.commentFocusedForCheck,
                  "pick \(box(b)) → \(after.map(box) ?? "none"), text “\(label ?? "")” → “\(state.screenPicker.label ?? "")”, "
                    + "crop \(crop.map { "\(Int($0.width))x\(Int($0.height))" } ?? "none"), note kept \(state.comment == note), "
                    + "card \(card.map(box) ?? "none") → \(state.cardArea.map(box) ?? "none"), focus \(clip.commentFocusedForCheck)")
        }

        // The pick is dragged words: a scroll up goes to the level that holds them.
        guard let clip = await start() else { say("select mode did not start"); exit(1) }
        var state = clip.stateForCheck
        try? await Task.sleep(for: .milliseconds(600))
        let a = light.point(in: "words", at: 0.1), b = light.point(in: "mean", at: 0.9)
        clip.hoverForCheck(a)
        try? await Task.sleep(for: .milliseconds(300))
        for i in 1...10 {
            let t = CGFloat(i) / 10
            clip.dragForCheck(from: a, to: CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
            try? await Task.sleep(for: .milliseconds(50))
        }
        try? await Task.sleep(for: .milliseconds(300))
        clip.mouseUpForCheck(at: b)
        guard await cardReady(clip) else { say("the card did not take the keyboard"); exit(1) }
        state.comment = note
        say("dragged words: \(state.selection.map(box) ?? "none") \(look(state))")
        await scrollOnce(clip, state, 1, name: "dragged words: a scroll up picks the level that holds them")
        clip.endForCheck()
        try? await Task.sleep(for: .milliseconds(800))
        panel.selectHold(false)
        try? await Task.sleep(for: .milliseconds(500))

        // The pick is a click on the wrapped link: each scroll moves one level, and every level is outlined.
        guard let clip2 = await start() else { say("select mode did not start again"); exit(1) }
        state = clip2.stateForCheck
        try? await Task.sleep(for: .milliseconds(600))
        let p = light.linkPoint(part: 1)
        clip2.hoverForCheck(p)
        try? await Task.sleep(for: .milliseconds(700))
        clip2.dragForCheck(from: p, to: p)
        clip2.mouseUpForCheck(at: p)
        guard await cardReady(clip2) else { say("the card did not take the keyboard"); exit(1) }
        state.comment = note
        await shot("scroll-before.png", around: light.frame, state)
        await scrollOnce(clip2, state, 1, name: "a click pick: one scroll up moves one level")
        await shot("scroll-after.png", around: light.frame, state)
        var styles = [look(state)]
        for _ in 0..<3 {
            _ = clip2.scrollForCheck(wheel(1), at: state.selection.map { CGPoint(x: $0.midX, y: $0.midY) } ?? p)
            try? await Task.sleep(for: .milliseconds(300))
            styles.append(look(state))
            say("up: \(state.selection.map(box) ?? "none") \(styles.last!) · \(state.screenPicker.label ?? "")")
        }
        check("a click pick is outlined at every level, never a text selection", !styles.contains { $0.hasPrefix("text selection") },
              styles.joined(separator: " → "))
        let top = state.selection
        _ = clip2.scrollForCheck(wheel(-1), at: top.map { CGPoint(x: $0.midX, y: $0.midY) } ?? p)
        try? await Task.sleep(for: .milliseconds(300))
        check("a scroll down moves one level back", state.selection.map { s in top.map { !$0.isSame(as: s) && $0.contains(s) } ?? false } ?? false,
              "\(top.map(box) ?? "none") → \(state.selection.map(box) ?? "none")")
        if let card = state.cardArea {
            let used = clip2.scrollForCheck(wheel(1), at: CGPoint(x: card.midX, y: card.midY))
            check("a scroll over the card is the card's", !used, "used \(used)")
        }
        clip2.endForCheck()
        try? await Task.sleep(for: .milliseconds(300))
        say(failed == 0 ? "all passed" : "\(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }

    /// `--select-multi <dir>`: verifies hold-to-collect, toggle-off on exact re-click,
    /// child-inside-parent non-removal, release-to-comment, re-hold to add more, `+` add-one,
    /// `×` remove, plain-click replace, mid-drag modifier release, and committing multiple clips
    /// with one non-duplicated shared comment. Uses scripted chains so it runs reliably even with
    /// macOS banners or modal prompts on screen. Then it makes real picks on the test window (their
    /// pictures go to `<dir>/pick-<n>.png`), and a selection with one failed capture.
    private static func runMulti(_ panel: PanelController, _ window: LookWindow, _ dir: URL) async {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? await Task.sleep(for: .milliseconds(500))
        panel.selectHold(true)
        try? await Task.sleep(for: .milliseconds(500))
        guard let clip = panel.clipperForCheck else { say("select mode did not start"); exit(1) }
        let state = clip.stateForCheck
        let holdFlags = clip.holdFlagsForCheck
        let screen = NSScreen.screens.first.map { ScreenSpace.rect(of: $0) } ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let r1 = CGRect(x: screen.minX + 180, y: screen.minY + 140, width: 220, height: 80)
        let r1Child = CGRect(x: screen.minX + 200, y: screen.minY + 160, width: 90, height: 32)
        let r2 = CGRect(x: screen.minX + 460, y: screen.minY + 260, width: 180, height: 64)
        let r3 = CGRect(x: screen.minX + 220, y: screen.minY + 380, width: 240, height: 70)
        func center(_ r: CGRect) -> CGPoint { CGPoint(x: r.midX, y: r.midY) }
        func hoverChain(_ r: CGRect) {
            clip.demoHover(pointer: center(r), chain: [r, screen])
        }
        func clickHover(_ r: CGRect, flags: CGEventFlags) async {
            hoverChain(r)
            let p = center(r)
            clip.dragForCheck(from: p, to: p, flags: flags)
            clip.mouseUpForCheck(at: p, flags: flags)
            try? await Task.sleep(for: .milliseconds(150))
        }
        func waitAnnotate() async -> Bool {
            for _ in 0..<30 where !(state.phase == .annotate && !state.collecting) {
                try? await Task.sleep(for: .milliseconds(50))
            }
            return state.phase == .annotate && !state.collecting
        }

        // 1. Click #1 while still holding ⌃⌥ -> stays in hover/collecting, card does NOT open.
        await clickHover(r1, flags: holdFlags)
        check("hold click 1 stays collecting", state.phase == .hover && state.picks.count == 1 && state.cardArea == nil,
              "phase=\(state.phase) picks=\(state.picks.count) card=\(state.cardArea != nil)")

        // 2. Click a child inside r1 while holding ⌃⌥ -> adds child, does NOT remove parent r1.
        await clickHover(r1Child, flags: holdFlags)
        check("clicking child inside parent adds without removing parent", state.phase == .hover && state.picks.count == 2,
              "phase=\(state.phase) picks=\(state.picks.count)")

        // 3. Re-click exact r1Child while holding ⌃⌥ -> removes that exact child, leaves r1.
        await clickHover(r1Child, flags: holdFlags)
        check("re-clicking exact item while collecting removes it",
              state.phase == .hover && state.picks.count == 1 && state.picks.first?.frame.isSame(as: r1) == true,
              "phase=\(state.phase) picks=\(state.picks.count)")

        // 4. Add r2 and r3 while holding ⌃⌥, then release ⌃⌥ -> opens shared comment card.
        await clickHover(r2, flags: holdFlags)
        await clickHover(r3, flags: holdFlags)
        check("collecting 3 items keeps card hidden until release",
              state.phase == .hover && state.picks.count == 3 && state.cardArea == nil,
              "phase=\(state.phase) picks=\(state.picks.count)")
        clip.flagsForCheck([])
        let opened = await waitAnnotate()
        try? await Task.sleep(for: .milliseconds(350))
        check("release opens card with 3 picks", opened && state.picks.count == 3 && state.cardArea != nil,
              "opened=\(opened) picks=\(state.picks.count) card=\(state.cardArea != nil)")

        let note = "Compare all three spots"
        state.comment = note
        // Verify CommentPlacement avoids overlapping other selections when possible.
        if let card = state.cardArea {
            let overlapsR1 = card.intersects(r1)
            let overlapsR2 = card.intersects(r2)
            check("card avoids earlier selections", !overlapsR1 && !overlapsR2,
                  "card=\(box(card)) overlapsR1=\(overlapsR1) overlapsR2=\(overlapsR2)")
        } else {
            check("card avoids earlier selections", false, "no cardArea")
        }

        // 5. Removing middle pick via `×` keeps card stationary and note intact.
        let cardBeforeRemove = state.cardArea
        if state.picks.count == 3 {
            clip.removePickForCheck(id: state.picks[1].id)
            try? await Task.sleep(for: .milliseconds(250))
        }
        check("remove pick via x keeps card stationary and note intact",
              state.picks.count == 2 && state.comment == note && state.cardArea == cardBeforeRemove,
              "picks=\(state.picks.count) commentKept=\(state.comment == note) cardSame=\(state.cardArea == cardBeforeRemove)")

        // 6. Re-holding ⌃⌥ in annotate hides card (collecting), clicking adds r2 back, releasing returns with note.
        clip.flagsForCheck(holdFlags)
        try? await Task.sleep(for: .milliseconds(150))
        let hidCard = state.collecting && state.cardArea == nil
        hoverChain(r2)
        clip.clickAnnotateForCheck(at: center(r2), holdKeys: true)
        try? await Task.sleep(for: .milliseconds(150))
        clip.flagsForCheck([])
        let back = await waitAnnotate()
        try? await Task.sleep(for: .milliseconds(200))
        check("re-hold in annotate adds 3rd pick and restores card",
              hidCard && back && state.picks.count == 3 && state.comment == note,
              "hid=\(hidCard) back=\(back) picks=\(state.picks.count) noteKept=\(state.comment == note)")

        // 7. Plain drag/click without ⌃⌥ in annotate clears previous selections and picks only the new region, keeping note.
        let replaced = CGRect(x: screen.minX + 300, y: screen.minY + 180, width: 150, height: 60)
        clip.dragAnnotateForCheck(from: replaced.origin, to: CGPoint(x: replaced.maxX, y: replaced.maxY), holdKeys: false)
        try? await Task.sleep(for: .milliseconds(300))
        check("plain drag without ctrl+opt replaces all picks and keeps comment",
              state.phase == .annotate && !state.collecting && state.picks.count == 1 && state.comment == note,
              "picks=\(state.picks.count) noteKept=\(state.comment == note)")

        // 8. Click `+` add-one mode -> adds 2nd pick and returns to card automatically.
        clip.startAddForCheck()
        try? await Task.sleep(for: .milliseconds(150))
        let inAddOne = state.collecting && state.addOneMode
        hoverChain(r2)
        clip.clickAnnotateForCheck(at: center(r2), holdKeys: false)
        let backFromAddOne = await waitAnnotate()
        try? await Task.sleep(for: .milliseconds(250))
        check("plus button adds one item and returns to card",
              inAddOne && backFromAddOne && state.picks.count == 2 && state.comment == note,
              "inAddOne=\(inAddOne) back=\(backFromAddOne) picks=\(state.picks.count) noteKept=\(state.comment == note)")

        // 9. Commit 2 picks -> dry mode queues both clips with the shared comment on the last clip only (no duplication).
        let beforeClips = panel.ui.clips.count
        clip.commitForCheck(now: true)
        for _ in 0..<40 where panel.ui.clips.count < beforeClips + 2 {
            try? await Task.sleep(for: .milliseconds(100))
        }
        let addedClips = Array(panel.ui.clips.dropFirst(beforeClips))
        let comments = addedClips.map(\.comment)
        check("commit delivers 2 clips with non-duplicated shared note",
              addedClips.count == 2 && comments[0].isEmpty && comments[1] == note,
              "added=\(addedClips.count) comments=\(comments)")

        // 10. Real picks on the test window: an element, dragged words, a box and the button, with
        // one removed. Each picture is saved, and must have its own pick's size.
        guard let light = window.page("light"), let dark = window.page("dark"), let button = window.buttonFrame else { say("no page"); exit(1) }
        func newRun() async -> ClipController? {
            panel.selectHold(false)
            try? await Task.sleep(for: .milliseconds(800))
            panel.hide() // the open island covers the page
            try? await Task.sleep(for: .milliseconds(800))
            panel.selectHold(true)
            try? await Task.sleep(for: .milliseconds(1500))
            guard let clip = panel.clipperForCheck else { return nil }
            // The first run of a new build can wait 20 s for its first text: macOS compiles
            // Vision's model for it.
            clip.hoverForCheck(light.point(in: "words"))
            for _ in 0..<300 where clip.stateForCheck.highlight == nil { try? await Task.sleep(for: .milliseconds(100)) }
            say("the first hover answered: \(clip.stateForCheck.highlight.map(box) ?? "no answer in 30 s")")
            return clip
        }
        /// Presses at `a` and goes up at `b` with the select keys held, as the event tap gets it.
        func press(_ clip: ClipController, _ a: CGPoint, _ b: CGPoint, extra: CGEventFlags = []) async {
            clip.hoverForCheck(a)
            try? await Task.sleep(for: .milliseconds(500))
            for i in 1...10 {
                let t = a == b ? 0 : CGFloat(i) / 10
                clip.dragForCheck(from: a, to: CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t), flags: holdFlags.union(extra))
                try? await Task.sleep(for: .milliseconds(30))
            }
            try? await Task.sleep(for: .milliseconds(200))
            clip.mouseUpForCheck(at: b, flags: holdFlags)
            try? await Task.sleep(for: .milliseconds(300))
        }
        func ended(_ clip: ClipController) async {
            for _ in 0..<50 where !clip.finishedForCheck || panel.clipperForCheck != nil { try? await Task.sleep(for: .milliseconds(100)) }
        }
        guard let real = await newRun() else { say("select mode did not start again"); exit(1) }
        let realState = real.stateForCheck
        let code = dark.point(in: "selectLook.enabled", at: 0), boxFrom = CGPoint(x: code.x - 6, y: code.y - 12)
        await press(real, light.linkPoint(part: 1), light.linkPoint(part: 1))
        await press(real, light.point(in: "words", at: 0.1), light.point(in: "mean", at: 0.9))
        await press(real, boxFrom, CGPoint(x: boxFrom.x + 130, y: boxFrom.y + 44), extra: real.boxKeyForCheck)
        await press(real, CGPoint(x: button.midX, y: button.midY), CGPoint(x: button.midX, y: button.midY))
        check("a link, words, a box and the button are four picks", realState.picks.count == 4,
              realState.picks.map { "\($0.label ?? "box") \(box($0.frame))" }.joined(separator: " | "))
        real.flagsForCheck([])
        for _ in 0..<40 where !real.commentFocusedForCheck { try? await Task.sleep(for: .milliseconds(100)) }
        if realState.picks.count == 4 { real.removePickForCheck(id: realState.picks[0].id) }
        realState.comment = note
        let sizes = realState.picks.map(\.frame.size), beforeReal = panel.ui.clips.count
        real.commitForCheck(now: true)
        await ended(real)
        let realClips = Array(panel.ui.clips.dropFirst(beforeReal))
        for (i, c) in realClips.enumerated() { try? c.png.write(to: dir.appendingPathComponent("pick-\(i + 1).png")) }
        check("each pick left goes with its own picture and the shared note",
              realClips.count == 3 && zip(realClips, sizes).allSatisfy { abs($0.thumbnail.size.width - $1.width) < 2 && abs($0.thumbnail.size.height - $1.height) < 2 }
                && realClips.map(\.comment) == ["", "", note],
              realClips.map { "\($0.context?.pickedBy ?? "no context") \(Int($0.thumbnail.size.width))x\(Int($0.thumbnail.size.height)) “\($0.context?.pickedText ?? "")”" }
                .joined(separator: " | "))

        // 11. The second of three captures fails: nothing is sent, and the note and the others stay.
        guard let broken = await newRun() else { say("select mode did not start again"); exit(1) }
        broken.stateForCheck.screenPicker.capturesForCheck = { rect in
            if rect?.isSame(as: r2) == true { return [] }
            return await ScreenCapture.screens(nil, island: false)
        }
        for r in [r1, r2, r3] {
            broken.demoHover(pointer: center(r), chain: [r, screen])
            broken.dragForCheck(from: center(r), to: center(r), flags: holdFlags)
            broken.mouseUpForCheck(at: center(r), flags: holdFlags)
            try? await Task.sleep(for: .milliseconds(200))
        }
        broken.flagsForCheck([])
        try? await Task.sleep(for: .milliseconds(700))
        broken.stateForCheck.comment = "A note that must stay"
        let beforeBroken = panel.ui.clips.count
        broken.commitForCheck(now: true)
        await ended(broken)
        let kept = Array(panel.ui.clips.dropFirst(beforeBroken))
        check("a failed capture stops the send and keeps the rest",
              kept.count == 2 && panel.ui.draft == "A note that must stay" && panel.store.lastSendError?.hasPrefix("1 of 3 selections") == true,
              "kept=\(kept.count) draft=\(panel.ui.draft) error=\(panel.store.lastSendError ?? "none")")
        try? await Task.sleep(for: .milliseconds(700))
        let shot = Process()
        shot.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        shot.arguments = ["-x", "-R", "\(Int(screen.midX - 380)),0,760,720", dir.appendingPathComponent("failed-capture-island.png").path]
        try? shot.run()
        shot.waitUntilExit()

        say(failed == 0 ? "all passed" : "\(failed) failed")
        exit(failed == 0 ? 0 : 1)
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
