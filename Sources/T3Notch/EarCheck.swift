import AVFoundation
import AppKit
import QuartzCore
import SwiftUI

/// `T3Notch --ear-check <dir> [--ear-variant a|b|c|d|all] [--ear-no-film]` runs the closed
/// notch's ear and the island on a fake store (as `--idle-check` does: no T3, nothing sent, the
/// installed copy keeps running) and puts them through every motion that involves the ear: the
/// dot on and off, the count and a finished chat's notice in and out, the hover peek, the open
/// and the close, also while a notice shows. It needs no screen picture and no permission, so
/// it runs on a Mac whose screen is locked, and quits when done. For each variant it makes two
/// passes:
///
/// - measure: on each frame of the display (120 a second) it reads the black shape's reach left
///   and right of the notch on the menu bar's row and how far down it goes. For the ear alone
///   it draws the app's windows (`cacheDisplay`) over a drawn menu bar and notch and measures
///   the picture; for motions with the island, which takes too long to draw on each frame, it
///   reads the geometry the shapes drew (`ShapeProbe`).
/// - film: it draws the windows on each frame it can, saves stills of each state, a strip of
///   eight frames for "notice appears" and "closed -> open", and `cycle.mov`. Frames with the
///   island come about 25 times a second, because drawing it takes that long; their times are real.
///
/// It prints, for each motion, the largest step from one frame to the next, the largest step per
/// display frame (two frames' mean, set against the time they took), late frames, jumps (a step
/// much larger than the steps around it, also at the start or the end), the first and the last
/// step, whether a side turns back and whether the shape comes
/// apart (a gap of menu bar between black parts on its top row). The steps next to a late frame
/// catch up with the spring, so the step per frame and the jumps leave them out. It fails (status 1) on a mean
/// step over `maxStep` points, a jump, a side that turns back by more than `turnTolerance` (only
/// the open's bouncy spring may overshoot its end and swing back `swingTolerance`), or a gap.
/// `motion.csv` and `motion-film.csv` hold every frame's numbers.
@MainActor
enum EarCheck {
    static var dir: URL? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--ear-check"), args.indices.contains(i + 1) else { return nil }
        return URL(fileURLWithPath: args[i + 1])
    }

    /// The largest step in points from one frame of the display to the next that counts as
    /// smooth, as a mean over two frames (the views draw on their own clock, so one frame can
    /// carry a little of the next). At 120 frames a second the open's spring moves the bottom
    /// edge about 30 points a frame at its fastest, over a 400 point growth.
    static let maxStep: CGFloat = 36
    /// A jump: a two-frame step this many times the mean of the two on each side, and over `jumpMin`.
    static let jumpRatio: CGFloat = 2.5
    static let jumpMin: CGFloat = 8
    /// A side that turns back by more than this counts.
    static let turnTolerance: CGFloat = 1
    /// How far a bouncy spring may swing back past its end after it overshoots.
    static let swingTolerance: CGFloat = 3

    static func startIfAsked() -> Bool {
        guard let dir else { return false }
        Store.demo = true
        DispatchQueue.main.async { Task { await run(dir) } }
        return true
    }

    // The objects live for the whole run.
    private static var store: Store?
    private static var panel: PanelController?
    private static var dot: StatusDotController?

    private static func run(_ dir: URL) async {
        if NSScreen.screens.contains(where: { NotchHoverSensor.rect(for: $0).map { NSMouseInRect(NSEvent.mouseLocation, $0, false) } ?? false }) {
            print("FAIL: the pointer is on a notch, so the island peeks; move it off and run again")
            exit(1)
        }
        OverlayUIState.remembersDot = false
        let store = Store()
        let panel = PanelController(store: store)
        panel.ui.dotHiddenByUser = true
        let dot = StatusDotController(store: store, ui: panel.ui, onClick: {}, onRightClick: {})
        (self.store, self.panel, self.dot) = (store, panel, dot)
        store.demoConnect()
        store.demoApply(["kind": "snapshot", "snapshot": [
            "snapshotSequence": .number(1), "threads": .array((0..<12).map { thread($0, waits: false) }),
            "projects": .array((0..<3).map { .object(["id": .string("p\($0)"), "title": .string("Project \($0)"),
                                                      "workspaceRoot": .string("/tmp/p\($0)")]) }),
        ]])
        store.focusedThreadId = Store.key("demo", "t0")
        try? await Task.sleep(for: .seconds(1.5))

        let film = Film(windows: { [panel.panel, dot.panelForCheck] })
        let notch = NotchGeometry.forScreen(StatusDotController.dotScreen).notchRect
        let top = StatusDotController.dotScreen.frame.maxY
        // The black shape's reach now, from the geometry the views drew on their last frame.
        film.probe = {
            var shape = notch
            if dot.panelForCheck.isVisible, let ear = ShapeProbe.ear {
                let f = dot.panelForCheck.frame
                shape = shape.union(NSRect(x: f.minX + ear.minX, y: f.maxY - ear.maxY, width: ear.width, height: ear.height))
            }
            if panel.panel.isVisible, panel.panel.alphaValue > 0, let r = ShapeProbe.island {
                let f = panel.panel.frame
                shape = shape.union(NSRect(x: f.midX + r.minX, y: f.maxY - r.maxY, width: r.width, height: r.height))
            }
            return (notch.minX - shape.minX, shape.maxX - notch.maxX, top - shape.minY)
        }
        ShapeProbe.on = true
        var failures: [String] = []
        for variant in variants {
            EarVariant.current = variant
            dot.variantChangedForCheck()
            let out = dir.appendingPathComponent(variant.rawValue)
            failures += await cycle(variant, film: film, dir: out, filming: false)
            if !CommandLine.arguments.contains("--ear-no-film") { failures += await cycle(variant, film: film, dir: out, filming: true) }
        }
        if failures.isEmpty {
            print("ear check passed")
            exit(0)
        }
        failures.forEach { print("FAIL: \($0)") }
        exit(1)
    }

    private static var variants: [EarVariant] {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--ear-variant"), args.indices.contains(i + 1), args[i + 1] != "all" else {
            return EarVariant.allCases
        }
        return args[i + 1].split(separator: ",").compactMap { EarVariant(rawValue: String($0)) }
    }

    /// What a side of the shape should do in a motion: only grow, only shrink, or either.
    private enum Way { case grows, shrinks, any }

    /// One motion: what starts it, whether the island takes part, whether its spring may
    /// overshoot (the open's), and what each side should do (left, right, down).
    private struct Motion {
        let name: String
        var island = false
        var bouncy = false
        let ways: (Way, Way, Way)
        let start: @MainActor () -> Void
    }

    private static let short = "Fix the login"
    private static let long = "Rewrite the sync layer so that offline edits merge cleanly"

    private static func cycle(_ variant: EarVariant, film: Film, dir: URL, filming: Bool) async -> [String] {
        guard let store, let panel, let dot else { return ["no store"] }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        print("== \(variant.rawValue.uppercased()): \(variant.summary), \(filming ? "film" : "measure")")
        // Start clean: no dot, nothing waits, the island closed.
        panel.hide(cause: "check")
        dot.endNoticeForCheck()
        setWaiting(store, false)
        panel.ui.dotHiddenByUser = true
        try? await Task.sleep(for: .seconds(1.2))
        if filming { film.startMovie(dir.appendingPathComponent("cycle.mov")) }
        try? await Task.sleep(for: .seconds(0.3))

        let motions: [Motion] = [
            Motion(name: "dot on", ways: (.any, .any, .any)) { panel.ui.dotHiddenByUser = false },
            Motion(name: "count on", ways: (.any, .grows, .any)) { setWaiting(store, true) },
            Motion(name: "count off", ways: (.any, .shrinks, .any)) { setWaiting(store, false) },
            Motion(name: "notice on", ways: (.any, .any, .any)) { dot.showNoticeForCheck(short) },
            Motion(name: "notice off", ways: (.any, .any, .any)) { dot.endNoticeForCheck() },
            Motion(name: "long notice on", ways: (.any, .any, .any)) { dot.showNoticeForCheck(long) },
            Motion(name: "long notice off", ways: (.any, .any, .any)) { dot.endNoticeForCheck() },
            Motion(name: "open", island: true, bouncy: true, ways: (.grows, .grows, .grows)) { panel.expand(cause: "check") },
            Motion(name: "close", island: true, ways: (.shrinks, .shrinks, .shrinks)) { panel.hide(cause: "check") },
            Motion(name: "peek", island: true, ways: (.grows, .grows, .grows)) { panel.peek(autoHide: false, compact: true, cause: "check") },
            Motion(name: "peek to open", island: true, bouncy: true, ways: (.grows, .grows, .grows)) { panel.expand(cause: "check") },
            Motion(name: "close (2)", island: true, ways: (.shrinks, .shrinks, .shrinks)) { panel.hide(cause: "check") },
            Motion(name: "open with notice", island: true, bouncy: true, ways: (.grows, .grows, .grows)) { panel.expand(cause: "check") },
            Motion(name: "close (3)", island: true, ways: (.shrinks, .shrinks, .shrinks)) { panel.hide(cause: "check") },
            Motion(name: "dot off", ways: (.any, .any, .any)) { panel.ui.dotHiddenByUser = true },
        ]
        var failures: [String] = []
        var csv = "motion,frame,ms,left,right,down,gaps\n"
        for motion in motions {
            // The states a still is taken of, before the motion that leaves them.
            let still: String? = switch motion.name {
            case "count on": "1-dot.png"
            case "count off": "2-dot-count.png"
            case "notice off": "3-notice-short.png"
            case "long notice off": "4-notice-long.png"
            case "peek to open": "5-peek.png"
            case "close": "6-open.png"
            default: nil
            }
            if filming, let still { film.still(dir.appendingPathComponent(still)) }
            if motion.name == "open with notice" {
                dot.showNoticeForCheck(short)
                try? await Task.sleep(for: .seconds(0.8))
            }
            let strip = !filming ? nil : motion.name == "notice on" ? "strip-notice-appears.png" : motion.name == "open" ? "strip-closed-to-open.png" : nil
            let frames = await film.record(pixels: filming || !motion.island, keepFrames: strip != nil, start: motion.start)
            let r = analyse(frames, ways: motion.ways, bouncy: motion.bouncy)
            print(String(format: "  %@ %3d frames %4.0f ms %3.0f fps | max step L %5.1f R %5.1f D %5.1f | per frame %5.1f | jumps %d | late %d | first %5.1f last %4.1f | gaps %d%@",
                         motion.name.padding(toLength: 17, withPad: " ", startingAt: 0), r.frames, r.ms, r.fps,
                         r.maxStep.0, r.maxStep.1, r.maxStep.2, r.smoothStep, r.jumps, r.late, r.first, r.last, r.gaps,
                         r.notes.isEmpty ? "" : " | \(r.notes)"))
            for (i, f) in frames.enumerated() {
                csv += String(format: "%@,%d,%.1f,%.1f,%.1f,%.1f,%d\n", motion.name, i, f.t * 1000, f.left, f.right, f.down, f.gaps)
            }
            let name = "\(variant.rawValue) \(motion.name)\(filming ? " (film)" : "")"
            // The film's frames with the island come as fast as the app can draw itself: only
            // its gaps are judged.
            let judged = !filming || !motion.island
            if judged, r.smoothStep > maxStep { failures.append(String(format: "%@: steps of %.1f pt a frame", name, r.smoothStep)) }
            if judged, r.jumps > 0 { failures.append(String(format: "%@: %d jumps, the largest %.1f pt", name, r.jumps, r.jump)) }
            if judged, r.turns > 0 { failures.append("\(name): \(r.notes)") }
            if r.gaps > 0 { failures.append("\(name): the shape comes apart on \(r.gaps) frames") }
            if let strip { film.saveStrip(frames, to: dir.appendingPathComponent(strip), title: "\(variant.rawValue.uppercased()): \(motion.name)") }
        }
        if filming { await film.stopMovie() }
        try? csv.write(to: dir.appendingPathComponent(filming ? "motion-film.csv" : "motion.csv"), atomically: true, encoding: .utf8)
        return failures
    }

    private struct Report {
        var frames = 0, ms = 0.0, fps = 0.0
        var maxStep: (CGFloat, CGFloat, CGFloat) = (0, 0, 0)
        var first: CGFloat = 0, last: CGFloat = 0
        /// The largest mean of two steps in a row.
        var smoothStep: CGFloat = 0
        var jumps = 0, jump: CGFloat = 0
        /// Frames that came more than 1.5 display frames after the one before.
        var late = 0
        var turns = 0, gaps = 0
        var notes = ""
    }

    /// The numbers of one motion, from the frame before the first change to the last change.
    private static func analyse(_ frames: [Film.Frame], ways: (Way, Way, Way), bouncy: Bool) -> Report {
        var r = Report()
        r.gaps = frames.filter { $0.gaps > 0 }.count
        func moves(_ f: Film.Frame, _ g: Film.Frame) -> Bool { abs(f.left - g.left) + abs(f.right - g.right) + abs(f.down - g.down) > 0.01 }
        guard frames.count > 1,
              let firstMove = frames.indices.dropFirst().first(where: { moves(frames[$0], frames[$0 - 1]) }),
              let lastMove = frames.indices.dropFirst().last(where: { moves(frames[$0], frames[$0 - 1]) }) else { return r }
        let span = Array(frames[(firstMove - 1)...lastMove])
        r.frames = span.count
        r.ms = (span.last!.t - span.first!.t) * 1000
        r.fps = r.ms > 0 ? Double(span.count - 1) / (r.ms / 1000) : 0
        // Steps in points per display frame (1/120 s): a frame that comes late carries more of
        // the motion, and the views draw on their own clock, so each step is set against the
        // time it took. Late frames are counted on their own.
        let frame = 1.0 / 120
        var steps: [CGFloat] = [], times: [Double] = []
        for i in 1..<span.count {
            let (p, q) = (span[i - 1], span[i])
            let d = (abs(q.left - p.left), abs(q.right - p.right), abs(q.down - p.down))
            r.maxStep = (max(r.maxStep.0, d.0), max(r.maxStep.1, d.1), max(r.maxStep.2, d.2))
            let dt = max(q.t - p.t, frame)
            if q.t - p.t > frame * 1.5 { r.late += 1 }
            steps.append(max(d.0, d.1, d.2) * CGFloat(frame / dt))
            times.append(dt)
        }
        r.first = steps.first ?? 0
        r.last = steps.last ?? 0
        // Two frames' mean, set against the time they took: the probe and the views tick on
        // different clocks, so one sample can hold a little of the next frame.
        let pairs: [CGFloat] = steps.count < 2 ? steps : (1..<steps.count).map { i in
            (steps[i - 1] * CGFloat(times[i - 1]) + steps[i] * CGFloat(times[i])) / CGFloat(times[i - 1] + times[i])
        }
        let lateAt = times.map { $0 > frame * 1.5 }
        // A frame that comes late, and the one after it, catch up with the spring: the Mac was
        // busy, which is counted as late frames, not as the shape's speed or a jump.
        let nearLate = pairs.indices.map { i in
            steps.count >= 2 && (max(0, i - 1)...min(lateAt.count - 1, i + 2)).contains(where: { lateAt[$0] })
        }
        let onTime = pairs.indices.filter { !nearLate[$0] }.map { pairs[$0] }
        r.smoothStep = (onTime.isEmpty ? pairs : onTime).max() ?? 0
        for i in pairs.indices {
            if nearLate[i] { continue }
            // Out of the motion, the shape stood still: a first or last step counts against that.
            let around = (i - 2...i + 2).filter { $0 != i }.map { pairs.indices.contains($0) ? pairs[$0] : 0 }
            let mean = around.reduce(0, +) / CGFloat(around.count)
            if pairs[i] > jumpMin, pairs[i] > jumpRatio * mean {
                r.jumps += 1
                r.jump = max(r.jump, pairs[i])
            }
        }
        var notes: [String] = []
        let sides: [(String, Way, KeyPath<Film.Frame, CGFloat>)] = [("left", ways.0, \.left), ("right", ways.1, \.right), ("down", ways.2, \.down)]
        for (name, way, key) in sides where way != .any {
            // How far the side went back from the furthest it had gone the right way.
            var extreme = span[0][keyPath: key]
            var back: CGFloat = 0
            for f in span {
                let v = f[keyPath: key]
                if way == .grows { extreme = max(extreme, v); back = max(back, extreme - v) } else { extreme = min(extreme, v); back = max(back, v - extreme) }
            }
            let end = span.last![keyPath: key]
            // A bouncy spring may pass its end once, come back to it and swing a little past.
            let overshoot = bouncy ? (way == .grows ? max(0, extreme - end) : max(0, end - extreme)) : 0
            let turn = back - overshoot - (bouncy ? swingTolerance : 0)
            if turn > turnTolerance {
                r.turns += 1
                notes.append(String(format: "%@ turns back %.1f pt", name, turn))
            } else if overshoot > turnTolerance {
                notes.append(String(format: "%@ overshoots %.1f pt", name, overshoot))
            }
        }
        r.notes = notes.joined(separator: ", ")
        return r
    }

    private static func setWaiting(_ store: Store, _ on: Bool) {
        for i in [5, 7] { store.demoApply(["kind": "thread.updated", "location": "active", "thread": thread(i, waits: on)]) }
    }

    private static let stamps = ISO8601DateFormatter()

    /// A chat row as T3's shell stream sends it. The focused chat (0) runs.
    private static func thread(_ i: Int, waits: Bool) -> JSON {
        let stamp = stamps.string(from: Date().addingTimeInterval(Double(-i * 600)))
        return .object([
            "id": .string("t\(i)"), "title": .string(i == 0 ? "Make the notch calm" : "Chat number \(i)"), "projectId": .string("p\(i % 3)"),
            "providerInstanceId": "claudeAgent", "lineage": ["parentThreadId": .null],
            "createdAt": .string(stamp), "updatedAt": .string(stamp), "latestUserMessageAt": .string(stamp),
            "latestRunStartedAt": .string(stamp), "latestRunCompletedAt": .null,
            "status": i == 0 ? "running" : "idle", "activityRunStatus": i == 0 ? "running" : "idle",
            "deletedAt": .null, "archivedAt": .null, "settledAt": .null, "pinnedAt": .null,
            "branch": .null, "opens": ["openedAt": .number(Date().timeIntervalSince1970 * 1000)],
            "pendingRuntimeRequest": waits ? ["id": .string("r\(i)"), "kind": "approval", "blocking": true] : .null,
        ])
    }
}

/// The geometry the shapes drew on their last frame, read by `--ear-check` on each frame of the
/// display. The shapes write it only while the check runs.
@MainActor
enum ShapeProbe {
    nonisolated(unsafe) static var on = false
    /// The ear's black, in its window's view (top-left origin).
    nonisolated(unsafe) static var ear: CGRect?
    /// The island's black: x from the middle of its window, y down from its top.
    nonisolated(unsafe) static var island: CGRect?

    /// Which window a `NotchShape` is drawn in.
    enum Target { case ear, island }
}

/// Draws the app's windows over a drawn menu bar and notch on each frame of the display, measures
/// the black shape, and keeps frames for strips and a film.
@MainActor
final class Film: NSObject {
    struct Frame {
        let t: Double
        let left: CGFloat, right: CGFloat, down: CGFloat
        /// Gaps of menu bar between black parts on the shape's top row (pictures only).
        var gaps = 0
        var image: CGImage?
    }

    private let windows: () -> [NSWindow]
    private let notch: NSRect
    private let region: NSRect
    private let scale: CGFloat = 2
    private let clock = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 1, height: 1), styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
    private var link: CADisplayLink?
    /// The shape's reach (left, right, down) from the views' geometry, for the measure pass.
    var probe: (() -> (CGFloat, CGFloat, CGFloat))?
    private var pixels = true
    private var frames: [Frame] = []
    private var keep = false
    private var start = 0.0
    private var lastChange = 0.0
    private var settled: CheckedContinuation<Void, Never>?
    private var writer: (AVAssetWriter, AVAssetWriterInput, AVAssetWriterInputPixelBufferAdaptor)?
    private var movieStart = 0.0
    private let movieQueue = DispatchQueue(label: "ear-check.movie")

    init(windows: @escaping () -> [NSWindow]) {
        self.windows = windows
        let screen = StatusDotController.dotScreen
        let g = NotchGeometry.forScreen(screen)
        notch = g.notchRect
        region = NSRect(x: notch.midX - 380, y: screen.frame.maxY - 260, width: 760, height: 260)
        super.init()
        clock.backgroundColor = .clear
        clock.isOpaque = false
        clock.ignoresMouseEvents = true
        clock.setFrameOrigin(NSPoint(x: screen.frame.minX, y: screen.frame.minY))
        clock.contentView = NSView()
        clock.orderFrontRegardless()
        let link = clock.contentView!.displayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    // MARK: Recording

    /// Starts the motion and records until nothing has moved for a moment.
    func record(pixels: Bool, keepFrames: Bool, start begin: @MainActor () -> Void) async -> [Frame] {
        self.pixels = pixels || probe == nil
        frames = []
        keep = keepFrames
        start = CACurrentMediaTime()
        lastChange = start
        recording = true
        sample(at: start) // the frame before the motion
        begin()
        await withCheckedContinuation { settled = $0 }
        recording = false
        return frames
    }

    private var recording = false

    @objc private func tick(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        guard recording || writer != nil else { return }
        if recording {
            sample(at: now)
            // At rest for 0.35 s, or 2.5 s at most.
            if now - lastChange > 0.35 && now - start > 0.5 || now - start > 2.5, let settled {
                self.settled = nil
                settled.resume()
            }
        } else if writer != nil, let image = composite() {
            append(image, at: now)
        }
    }

    private func sample(at now: Double) {
        if !pixels, let probe {
            let m = probe()
            if let last = frames.last, abs(last.left - m.0) + abs(last.right - m.1) + abs(last.down - m.2) > 0.01 { lastChange = now }
            frames.append(Frame(t: now - start, left: m.0, right: m.1, down: m.2))
            return
        }
        guard let image = composite() else { return }
        let m = measure(image)
        if let last = frames.last, abs(last.left - m.0) + abs(last.right - m.1) + abs(last.down - m.2) > 0.01 { lastChange = now }
        frames.append(Frame(t: now - start, left: m.0, right: m.1, down: m.2, gaps: gaps(image), image: keep ? image : nil))
        if writer != nil { append(image, at: now) }
    }

    /// A still of the windows now, once nothing moves.
    func still(_ url: URL) {
        guard let image = composite() else { return }
        save(crop(image, to: tightRect(for: image)), url)
    }

    // MARK: Drawing

    /// The menu bar, the notch and the app's windows over them, back to front.
    private func composite() -> CGImage? {
        let w = Int(region.width * scale), h = Int(region.height * scale)
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        drawMenuBar(ctx)
        // Back to front: the window server's order of the app's windows.
        let order = (NSWindow.windowNumbers(options: []) ?? []).map(\.intValue)
        let shown = windows().filter { $0.isVisible && $0.alphaValue > 0 }
            .sorted { (order.firstIndex(of: $0.windowNumber) ?? 0) > (order.firstIndex(of: $1.windowNumber) ?? 0) }
        for window in shown {
            guard let view = window.contentView else { continue }
            let part = window.frame.intersection(region)
            guard !part.isEmpty else { continue }
            var r = NSRect(x: part.minX - window.frame.minX, y: part.minY - window.frame.minY, width: part.width, height: part.height)
            if view.isFlipped { r.origin.y = window.frame.height - r.maxY }
            guard let rep = view.bitmapImageRepForCachingDisplay(in: r) else { continue }
            view.cacheDisplay(in: r, to: rep)
            guard let cg = rep.cgImage else { continue }
            ctx.draw(cg, in: CGRect(x: part.minX - region.minX, y: part.minY - region.minY, width: part.width, height: part.height))
        }
        return ctx.makeImage()
    }

    /// A dark menu bar with app menus left of the notch and status items right of it, packed up
    /// to the notch as on a full menu bar, and the hardware notch.
    private func drawMenuBar(_ ctx: CGContext) {
        let top = region.height
        let bar = notch.height
        ctx.setFillColor(CGColor(gray: 0.30, alpha: 1)) // the desktop
        ctx.fill(CGRect(x: 0, y: 0, width: region.width, height: top))
        ctx.setFillColor(CGColor(gray: 0.16, alpha: 1))
        ctx.fill(CGRect(x: 0, y: top - bar, width: region.width, height: bar))
        let nx = notch.minX - region.minX
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13, weight: .regular),
                                                    .foregroundColor: NSColor(white: 0.92, alpha: 1)]
        // App menus end some way before the notch.
        var x = nx - 18
        for word in ["Help", "Window", "Go", "View", "Edit"].reversed().reversed() {
            let size = (word as NSString).size(withAttributes: attrs)
            x -= size.width
            (word as NSString).draw(at: NSPoint(x: x, y: top - bar / 2 - size.height / 2), withAttributes: attrs)
            x -= 18
        }
        // Status items from 8 pt right of the notch, as on a full menu bar.
        x = notch.maxX - region.minX + 8
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        for name in ["record.circle", "cloud", "music.note", "battery.75percent", "wifi", "magnifyingglass"] {
            guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config) else { continue }
            let tinted = NSImage(size: image.size, flipped: false) { rect in
                image.draw(in: rect)
                NSColor(white: 0.92, alpha: 1).set()
                rect.fill(using: .sourceAtop)
                return true
            }
            tinted.draw(at: NSPoint(x: x, y: top - bar / 2 - image.size.height / 2), from: .zero, operation: .sourceOver, fraction: 1)
            x += image.size.width + 16
        }
        NSGraphicsContext.restoreGraphicsState()
        // The hardware notch: square on top, its bottom corners round.
        let r: CGFloat = 10
        let n = CGRect(x: nx, y: top - bar, width: notch.width, height: bar)
        let path = CGMutablePath()
        path.move(to: CGPoint(x: n.minX, y: n.maxY))
        path.addLine(to: CGPoint(x: n.minX, y: n.minY + r))
        path.addQuadCurve(to: CGPoint(x: n.minX + r, y: n.minY), control: CGPoint(x: n.minX, y: n.minY))
        path.addLine(to: CGPoint(x: n.maxX - r, y: n.minY))
        path.addQuadCurve(to: CGPoint(x: n.maxX, y: n.minY + r), control: CGPoint(x: n.maxX, y: n.minY))
        path.addLine(to: CGPoint(x: n.maxX, y: n.maxY))
        path.closeSubpath()
        ctx.addPath(path)
        ctx.setFillColor(.black)
        ctx.fillPath()
    }

    // MARK: Measuring

    /// How far the black reaches left and right of the notch on the menu bar's row (3 pt from
    /// the top), and how far down from the top of the screen, in points.
    private func measure(_ image: CGImage) -> (CGFloat, CGFloat, CGFloat) {
        guard let data = image.dataProvider?.data, let p = CFDataGetBytePtr(data) else { return (0, 0, 0) }
        let w = image.width, h = image.height, row = image.bytesPerRow
        func black(_ x: Int, _ y: Int) -> Bool { // y from the top
            let o = y * row + x * 4
            return p[o] < 10 && p[o + 1] < 10 && p[o + 2] < 10
        }
        let y = Int(3 * scale)
        var minX = w, maxX = -1
        for x in 0..<w where black(x, y) { minX = x; break }
        for x in stride(from: w - 1, through: 0, by: -1) where black(x, y) { maxX = x; break }
        var bottom = 0
        let nx0 = Int((notch.minX - region.minX - 40) * scale), nx1 = Int((notch.maxX - region.minX + 40) * scale)
        let columns = Array(stride(from: max(0, minX), through: min(w - 1, max(maxX, 0)), by: 1))
        _ = (nx0, nx1)
        rows: for yy in stride(from: h - 1, through: 0, by: -1) {
            for x in columns where black(x, yy) { bottom = yy + 1; break rows }
        }
        let nl = (notch.minX - region.minX) * scale, nr = (notch.maxX - region.minX) * scale
        return ((nl - CGFloat(minX)) / scale, (CGFloat(maxX + 1) - nr) / scale, CGFloat(bottom) / scale)
    }

    /// Runs of menu bar (2 pt or more) between the first and the last black on the menu bar's
    /// row 3 pt from the top: the shape has come apart there.
    private func gaps(_ image: CGImage) -> Int {
        guard let data = image.dataProvider?.data, let p = CFDataGetBytePtr(data) else { return 0 }
        let w = image.width, row = image.bytesPerRow, y = Int(3 * scale)
        func black(_ x: Int) -> Bool { let o = y * row + x * 4; return p[o] < 10 && p[o + 1] < 10 && p[o + 2] < 10 }
        guard let first = (0..<w).first(where: black), let last = (0..<w).last(where: black) else { return 0 }
        var gaps = 0, run = 0
        for x in first...last {
            if black(x) { if run >= Int(2 * scale) { gaps += 1 }; run = 0 } else { run += 1 }
        }
        return gaps
    }

    /// The part of the picture with the shape in it, with a margin, for stills.
    private func tightRect(for image: CGImage) -> CGRect {
        let m = measure(image)
        let nl = notch.minX - region.minX, nr = notch.maxX - region.minX
        let left = max(0, min(nl - m.0, nl - 60) - 50), right = min(region.width, max(nr + m.1, nr + 60) + 140)
        let down = min(region.height, max(m.2, notch.height) + 30)
        return CGRect(x: left * scale, y: 0, width: (right - left) * scale, height: down * scale)
    }

    private func crop(_ image: CGImage, to rect: CGRect) -> CGImage {
        image.cropping(to: rect.integral) ?? image
    }

    // MARK: Strips

    /// Eight frames of a motion in a row, evenly in time from the start to the end, each with its time.
    func saveStrip(_ frames: [Frame], to url: URL, title: String) {
        let kept = frames.filter { $0.image != nil }
        guard let lastT = kept.last?.t, kept.count > 2 else { return }
        // The time the shape stopped moving.
        var end = lastT
        for i in stride(from: kept.count - 1, to: 0, by: -1) {
            let (a, b) = (kept[i], kept[i - 1])
            if abs(a.left - b.left) + abs(a.right - b.right) + abs(a.down - b.down) > 0.01 { end = a.t; break }
        }
        let picks = (0..<8).map { i -> Frame in
            let t = end * Double(i) / 7
            return kept.min { abs($0.t - t) < abs($1.t - t) }!
        }
        // One crop that holds the largest frame.
        let union = picks.compactMap(\.image).map(tightRect(for:)).reduce(CGRect.null) { $0.union($1) }
        let cellW = Int(union.width), cellH = Int(union.height), gap = Int(8 * scale), label = Int(22 * scale)
        let w = cellW * 8 + gap * 9, h = cellH + gap * 2 + label * 2
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        ctx.setFillColor(CGColor(gray: 0.08, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        let font = NSFont.systemFont(ofSize: 13 * scale, weight: .medium)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor(white: 0.9, alpha: 1)]
        (title as NSString).draw(at: NSPoint(x: gap, y: h - label - gap / 2), withAttributes: attrs)
        for (i, f) in picks.enumerated() {
            guard let image = f.image, let part = image.cropping(to: union.integral) else { continue }
            let x = gap + i * (cellW + gap)
            ctx.draw(part, in: CGRect(x: x, y: label, width: part.width, height: part.height))
            let text = String(format: "%.0f ms", f.t * 1000) as NSString
            text.draw(at: NSPoint(x: x, y: label / 4), withAttributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 11 * scale, weight: .regular),
                                                                        .foregroundColor: NSColor(white: 0.7, alpha: 1)])
        }
        NSGraphicsContext.restoreGraphicsState()
        if let out = ctx.makeImage() { save(out, url) }
    }

    private func save(_ image: CGImage, _ url: URL) {
        let rep = NSBitmapImageRep(cgImage: image)
        rep.size = NSSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
        guard let png = rep.representation(using: .png, properties: [:]) else { return }
        try? png.write(to: url)
        print("  wrote \(url.path)")
    }

    // MARK: Film

    func startMovie(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        guard let w = try? AVAssetWriter(outputURL: url, fileType: .mov) else { return }
        let width = Int(region.width * scale), height = Int(region.height * scale)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 8_000_000],
        ])
        input.expectsMediaDataInRealTime = true
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        w.add(input)
        w.startWriting()
        w.startSession(atSourceTime: .zero)
        movieStart = CACurrentMediaTime()
        writer = (w, input, adaptor)
        movieURL = url
    }

    private var movieURL: URL?
    private var lastMovieTime = -1.0

    private func append(_ image: CGImage, at now: Double) {
        guard let (_, writerInput, writerAdaptor) = writer else { return }
        let t = now - movieStart
        guard t > lastMovieTime + 0.001 else { return }
        lastMovieTime = t
        nonisolated(unsafe) let image = image
        nonisolated(unsafe) let adaptor = writerAdaptor
        nonisolated(unsafe) let input = writerInput
        movieQueue.async {
            guard input.isReadyForMoreMediaData, let pool = adaptor.pixelBufferPool else { return }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            guard let buffer else { return }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: image.width, height: image.height,
                                   bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                   space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                   bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(seconds: t, preferredTimescale: 600))
        }
    }

    func stopMovie() async {
        guard let (w, writerInput, _) = writer else { return }
        writer = nil
        lastMovieTime = -1
        nonisolated(unsafe) let writer = w
        nonisolated(unsafe) let input = writerInput
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            movieQueue.async {
                input.markAsFinished()
                writer.finishWriting { done.resume() }
            }
        }
        if let movieURL { print("  wrote \(movieURL.path)") }
    }
}
