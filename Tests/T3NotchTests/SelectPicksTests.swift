import AppKit
import Testing
@testable import T3Notch

/// Select mode with several picks, driven as the event tap and the overlays drive it, with no
/// screen: the test gives each pick's capture (`capturesForCheck`) and says when it comes.
@MainActor @Suite(.serialized) struct SelectPicksTests {
    static let screen = CGRect(x: 0, y: 0, width: 400, height: 300)
    // Every pick has its own size and its own colour, so a wrong picture shows.
    static let a = CGRect(x: 10, y: 10, width: 40, height: 20)
    static let b = CGRect(x: 100, y: 10, width: 50, height: 20)
    static let c = CGRect(x: 200, y: 10, width: 60, height: 20)
    static let colors: [CGFloat: CGColor] = [40: CGColor(red: 1, green: 0, blue: 0, alpha: 1), 50: CGColor(red: 0, green: 1, blue: 0, alpha: 1),
                                             60: CGColor(red: 0, green: 0, blue: 1, alpha: 1)]

    @MainActor final class Run {
        var clip: ClipController!
        /// The width of each picture routing got, in order.
        var routed: [Int] = []
        var end: ClipController.SelectEnd?
        /// Picks (by width) whose capture gives no picture, and picks whose capture waits.
        var failing: Set<CGFloat> = []
        var held: Set<CGFloat> = []
        var state: ClipState { clip.stateForCheck }

        init() {
            var select = ClipController.Select(title: { "Chat" }, target: { "e/a" }, cycle: { _ in }, store: Store(), choose: { _ in },
                                               onEnd: { [weak self] in self?.end = $0 })
            select.onCapture = { [weak self] image, _, _, _, _, _, _, _, _, _ in self?.routed.append(image.width) }
            clip = ClipController(select: select, onFinish: { _, _ in })
            state.phase = .hover
            state.screenPicker.capturesForCheck = { [weak self] rect in
                let width = rect?.width ?? 0
                while self?.held.contains(width) == true { try? await Task.sleep(for: .milliseconds(2)) }
                guard let self, !self.failing.contains(width) else { return [FrozenScreen(rect: screen, image: nil)] }
                return [FrozenScreen(rect: screen, image: picture(colors[width]!))]
            }
        }

        /// A click on `r` with the select keys held.
        func click(_ r: CGRect) {
            let p = CGPoint(x: r.midX, y: r.midY)
            clip.demoHover(pointer: p, chain: [r, screen])
            clip.dragForCheck(from: p, to: p, flags: clip.holdFlagsForCheck)
            clip.mouseUpForCheck(at: p, flags: clip.holdFlagsForCheck)
        }
        /// The select keys go up: the card opens.
        func release() { clip.flagsForCheck([]) }
    }

    static func picture(_ color: CGColor) -> CGImage {
        let g = CGContext(data: nil, width: Int(screen.width), height: Int(screen.height), bitsPerComponent: 8, bytesPerRow: 0,
                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        g.setFillColor(color)
        g.fill(CGRect(origin: .zero, size: screen.size))
        return g.makeImage()!
    }

    /// A clip's width and its main colour, such as `40r`.
    static func look(_ clip: Clip) -> String {
        guard let image = NSBitmapImageRep(data: clip.png), let c = image.colorAt(x: 5, y: 5) else { return "?" }
        let name = c.redComponent > 0.5 ? "r" : c.greenComponent > 0.5 ? "g" : c.blueComponent > 0.5 ? "b" : "?"
        return "\(image.pixelsWide)\(name)"
    }

    private func until(_ what: String, _ done: () -> Bool) async {
        for _ in 0..<1000 where !done() { try? await Task.sleep(for: .milliseconds(3)) }
        #expect(done(), "timed out: \(what)")
    }
    private func settle() async { try? await Task.sleep(for: .milliseconds(150)) }

    init() { Store.readOnly = true; ClipController.leftNote = nil }

    // MARK: A pick with no picture

    @Test func everyPickGoesWithItsOwnPicture() async {
        let run = Run()
        for r in [Self.a, Self.b, Self.c] { run.click(r) }
        run.release()
        run.state.comment = "all three"
        run.clip.commitForCheck()
        await until("the end") { run.end != nil }
        guard case let .send(clips, comment, now, to) = run.end else { Issue.record("not sent: \(run.end!)"); return }
        #expect(clips.map(Self.look) == ["40r", "50g", "60b"])
        #expect(comment == "all three" && now && to == "e/a")
    }

    /// One of three captures fails: nothing goes out, and the other two and the note are kept.
    @Test func aPickWithNoPictureStopsTheSend() async {
        let run = Run()
        run.failing = [50]
        for r in [Self.a, Self.b, Self.c] { run.click(r) }
        run.release()
        run.state.comment = "all three"
        run.clip.commitForCheck()
        await until("the end") { run.end != nil }
        guard case let .unsent(clips, comment, missing) = run.end else { Issue.record("not kept back: \(run.end!)"); return }
        #expect(clips.map(Self.look) == ["40r", "60b"])
        #expect(comment == "all three" && missing == 1)
    }

    /// Another app takes the keyboard: the picks with a picture and the note wait in the island,
    /// which knows how many are missing.
    @Test func anInterruptionCountsThePicksWithNoPicture() async {
        let run = Run()
        run.failing = [50]
        for r in [Self.a, Self.b] { run.click(r) }
        run.release()
        await until("both captures ended") { run.routed == [40] }
        await settle()
        run.state.comment = "both"
        run.clip.interruptForCheck()
        await until("the end") { run.end != nil }
        guard case let .kept(clips, comment, missing) = run.end else { Issue.record("not kept: \(run.end!)"); return }
        #expect(clips.map(Self.look) == ["40r"])
        #expect(comment == "both" && missing == 1)
    }

    // MARK: The pick routing is about

    /// The first pick goes while the second one's capture still runs: routing gets the second.
    @Test(arguments: [true, false]) func aLateCaptureOfTheNewAnchorIsReported(fromTheCard: Bool) async {
        let run = Run()
        run.held = [50]
        run.click(Self.a)
        run.click(Self.b)
        await until("the first pick is reported") { run.routed == [40] }
        if fromTheCard {
            run.release()
            run.clip.removePickForCheck(id: run.state.picks[0].id)
        } else {
            run.click(Self.a) // a second click takes the pick back
        }
        #expect(run.state.picks.count == 1)
        run.held = []
        await until("the second pick is reported") { run.routed.count > 1 }
        await settle()
        #expect(run.routed == [40, 50])
    }

    /// The first pick goes while its address and text are read: that answer is not reported.
    @Test func factsOfARemovedAnchorAreDropped() async {
        let run = Run()
        run.held = [40]
        run.click(Self.a)
        run.click(Self.b)
        await settle()
        let first = run.state.picks[0].id
        run.release()
        run.held = []
        while run.clip.reportedAnchorID != first { await Task.yield() }
        run.clip.removePickForCheck(id: first)
        await until("the second pick is reported") { run.routed.contains(50) }
        await settle()
        #expect(run.routed == [50])
    }
}
