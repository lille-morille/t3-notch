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
///   island come about 10 times a second, because drawing it takes that long; their times are real.
/// - slowed: the open and the close again with every island motion stretched six times in time
///   (`Motion.pace`), so the film gets a real frame for each 1/60 s or so of the motion, from an
///   ear with the dot only, with the count, and with a finished chat's title. It writes 12-frame
///   strips with the real times, the first frame of each open and the frame with the largest
///   inset, `slow.mov` and `motion-slow.csv`.
///
/// Between the passes it clicks and hovers each of the ear's hit windows, through the window and
/// its tracking area as the window server would, in each state of the ear, and checks that the
/// island opens.
///
/// For each island motion it also judges the shape. The body's width and height must stay within
/// `maxProgressGap` of each other as shares of their travel. The body grows out of the whole
/// closed bar (the notch and its ears): on every frame each of its edges must be at least as far
/// out as the bar's edge, or the open island's where that is nearer (geometry, `maxInset`), each
/// body row clear of the bottom corners must be as wide as the bar's row above it (pictures,
/// `maxPixelInset`),and its edges and bottom must move one way only, but for one overshoot of
/// the open's spring of at most `overshootShare` of the travel.
///
/// It prints, for each motion, the largest step from one frame to the next, the largest step per
/// display frame (two frames' mean, set against the time they took), late frames, jumps (a step
/// much larger than the steps around it, also at the start or the end), the first and the last
/// step, whether a side turns back and whether the shape comes
/// apart (a gap of menu bar between black parts on its top row). The steps next to a late frame
/// catch up with the spring, so the step per frame and the jumps leave them out. It fails (status 1) on a mean
/// step over `maxStep` points, a jump, a side that turns back by more than `turnTolerance` (only
/// the open's bouncy spring may overshoot its end and swing back `swingTolerance`), a gap, a
/// shape out of step, or a hit window that does not open the island. `motion.csv`,
/// `motion-film.csv` and `motion-slow.csv` hold every frame's numbers.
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
        let dot = StatusDotController(store: store, ui: panel.ui, onClick: { panel.expand(cause: "click on dot") }, onRightClick: {})
        (self.store, self.panel, self.dot) = (store, panel, dot)
        store.demoConnect()
        store.demoApply(["kind": "snapshot", "snapshot": [
            "snapshotSequence": .number(1), "threads": .array((0..<12).map { thread($0, waits: false) }),
            "projects": .array((0..<3).map { .object(["id": .string("p\($0)"), "title": .string("Project \($0)"),
                                                      "workspaceRoot": .string("/tmp/p\($0)")]) }),
        ]])
        store.focusedThreadId = ChatKey.make("demo", "t0")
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
        // The island's body and bar from the shape it drew, while its window shows.
        film.bodyProbe = {
            guard panel.panel.isVisible, panel.panel.alphaValue > 0 else { return nil }
            return ShapeProbe.islandGeometry
        }
        ShapeProbe.on = true
        var failures: [String] = []
        for variant in variants {
            EarVariant.current = variant
            dot.variantChangedForCheck()
            let out = dir.appendingPathComponent(variant.rawValue)
            // `--ear-header`: only the top row's pass.
            if CommandLine.arguments.contains("--ear-header") {
                failures += await header(film: film, dir: out.appendingPathComponent("header"))
                continue
            }
            failures += await cycle(variant, film: film, dir: out, filming: false)
            failures += await inputs(variant)
            failures += await words(variant, film: film, dir: out.appendingPathComponent("words"))
            failures += await header(film: film, dir: out.appendingPathComponent("header"))

            if !CommandLine.arguments.contains("--ear-no-film") {
                failures += await cycle(variant, film: film, dir: out, filming: true)
                failures += await slow(variant, film: film, dir: out)
            }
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
            Motion(name: "open with count", island: true, bouncy: true, ways: (.grows, .grows, .grows)) { panel.expand(cause: "check") },
            Motion(name: "close (4)", island: true, ways: (.shrinks, .shrinks, .shrinks)) { panel.hide(cause: "check") },
            Motion(name: "dot off", ways: (.any, .any, .any)) { panel.ui.dotHiddenByUser = true },
        ]
        var failures: [String] = []
        var csv = csvHeader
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
            if motion.name == "open with count" {
                dot.endNoticeForCheck()
                setWaiting(store, true)
                try? await Task.sleep(for: .seconds(0.8))
            }
let strip = !filming ? nil : motion.name == "notice on" ? "strip-notice-appears.png" : motion.name == "open" ? "strip-closed-to-open-live.png"
                : motion.name == "peek" ? "strip-peek.png" : nil
            let frames = await film.record(pixels: filming || !motion.island, keepFrames: strip != nil, start: motion.start)
            let r = analyse(frames, ways: motion.ways, bouncy: motion.bouncy)
            print(String(format: "  %@ %3d frames %4.0f ms %3.0f fps | max step L %5.1f R %5.1f D %5.1f | per frame %5.1f | jumps %d | late %d | first %5.1f last %4.1f | gaps %d%@",
                         motion.name.padding(toLength: 17, withPad: " ", startingAt: 0), r.frames, r.ms, r.fps,
                         r.maxStep.0, r.maxStep.1, r.maxStep.2, r.smoothStep, r.jumps, r.late, r.first, r.last, r.gaps,
                         r.notes.isEmpty ? "" : " | \(r.notes)"))
            for (i, f) in frames.enumerated() { csv += csvRow(motion.name, i, f) }
            let name = "\(variant.rawValue) \(motion.name)\(filming ? " (film)" : "")"
            if motion.island { failures += judgeShape(frames, name: name, opening: motion.ways.0 == .grows) }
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

    /// The largest gap between the body's width and its height, each as a share of its travel.
    static let maxProgressGap: CGFloat = 0.03
    /// How far, in points, a body edge may be inside the closed bar's edge (or the open island's,
    /// where that is nearer), and how far an edge or the bottom may turn back against its way.
    static let maxInset: CGFloat = 0.5
    /// The same inset in the picture, both sides together: each edge pixel's antialiasing may
    /// cost half a point.
    static let maxPixelInset: CGFloat = 1
    /// How far the open's spring may take an edge or the bottom past its end, once: this share
    /// of its travel, and never less than `maxOvershoot` points.
    static let overshootShare: CGFloat = 0.015
    static let maxOvershoot: CGFloat = 3

    /// The CSV columns of each frame.
    static let csvHeader = "motion,frame,ms,left,right,down,gaps,bodyWidth,bodyBottom,edgeLeft,edgeRight,barLeft,barRight,chinOut,inset\n"

    static func csvRow(_ motion: String, _ i: Int, _ f: Film.Frame) -> String {
        let g = f.geo
        return String(format: "%@,%d,%.1f,%.1f,%.1f,%.1f,%d,%.1f,%.1f,%.1f,%.1f,%.1f,%.1f,%.1f,%.1f\n", motion, i, f.t * 1000, f.left, f.right, f.down,
                      f.gaps, f.body?.width ?? -1, f.body?.height ?? -1, g?.left ?? -1, g?.right ?? -1, g?.barLeft ?? -1, g?.barRight ?? -1,
                      g?.chinOut ?? -1, f.inset ?? -1)
    }

    /// Whether the island grows as one body out of the whole closed bar: its width and its height
    /// at the same share of their travel on each frame, each edge at least as far out as the bar's
    /// (or the open island's, where that is nearer), the body's rows as wide as the bar's row in
    /// the picture, and the edges and the bottom moving one way. Prints the numbers.
    private static func judgeShape(_ frames: [Film.Frame], name: String, opening: Bool) -> [String] {
        var failures: [String] = []
        var parts: [String] = []
        // The app's first open can draw one frame before the island knows it is on the dot's
        // screen: the bare notch, under the ear's window, which still shows the ear. It is not
        // the island's start: leave out the frames whose bar is narrower than the next one's.
        var frames = frames
        while let i = frames.firstIndex(where: { $0.geo != nil }), let j = frames[(i + 1)...].firstIndex(where: { $0.geo != nil }),
              let a = frames[i].geo, let b = frames[j].geo, a.barLeft + a.barRight < b.barLeft + b.barRight - 0.5 {
            frames.remove(at: i)
            parts.append("left out a frame drawn before the island read the ear")
        }
        let sized = frames.filter { $0.body != nil }
        if let a = sized.first?.body, let b = sized.last?.body, abs(b.width - a.width) > 20, abs(b.height - a.height) > 20 {
            var gap: CGFloat = 0, at = 0.0
            for f in sized {
                let w = (f.body!.width - a.width) / (b.width - a.width), h = (f.body!.height - a.height) / (b.height - a.height)
                if abs(w - h) > gap { gap = abs(w - h); at = f.t }
            }
            parts.append(String(format: "width and height apart %.1f %% at %.0f ms", gap * 100, at * 1000))
            if gap > maxProgressGap { failures.append(String(format: "%@: width and height %.1f %% apart", name, gap * 100)) }
        }
        let geos = frames.compactMap(\.geo)
        if !geos.isEmpty {
            // How far each edge is inside the bar's edge, or the open island's where that is nearer.
            let inside = geos.map { g in max(min(g.barLeft, g.openHalf) - g.left, min(g.barRight, g.openHalf) - g.right, 0) }.max()!
            parts.append(String(format: "body inside the bar %.1f pt over %d frames", inside, geos.count))
            if inside > maxInset { failures.append(String(format: "%@: the body is %.1f pt inside the bar", name, inside)) }
            var ways: [String] = []
            let keys: [(String, KeyPath<ShapeProbe.IslandGeometry, CGFloat>)] = [("left", \.left), ("right", \.right), ("bottom", \.bottom)]
            for (side, key) in keys {
                let values = geos.map { $0[keyPath: key] }
                let (back, over) = turnBack(values)
                let travel = abs(values.last! - values.first!)
                ways.append(String(format: "%@ back %.1f over %.1f (%.1f %%)", side, back, over, travel > 0 ? over / travel * 100 : 0))
                if back > maxInset { failures.append(String(format: "%@: the %@ turns back %.1f pt", name, side, back)) }
                if over > max(maxOvershoot, overshootShare * travel) {
                    failures.append(String(format: "%@: the %@ overshoots %.1f pt of %.0f", name, side, over, travel))
                }
            }
            parts.append(ways.joined(separator: ", "))
        }
        let insets = frames.compactMap(\.inset)
        if let worst = insets.max() {
            parts.append(String(format: "pixel inset %.1f pt over %d frames", worst, insets.count))
            if worst > maxPixelInset { failures.append(String(format: "%@: a body row is %.1f pt narrower than the bar's", name, worst)) }
        }
        if !parts.isEmpty { print("    " + parts.joined(separator: " | ")) }
        return failures
    }

    /// How far a value went back against its way (from its first value to its last) before its
    /// furthest point, and how far it went past its end.
    static func turnBack(_ values: [CGFloat]) -> (back: CGFloat, over: CGFloat) {
        guard let first = values.first, let last = values.last, abs(last - first) > maxInset else { return (0, 0) }
        let up = last > first
        var extreme = first, back: CGFloat = 0
        for v in values {
            extreme = up ? max(extreme, v) : min(extreme, v)
            back = max(back, up ? extreme - v : v - extreme)
        }
        let over = up ? max(0, extreme - last) : max(0, last - extreme)
        // Coming back from the overshoot to the end is not a turn back.
        return (max(0, back - over), over)
    }

    /// Clicks and hovers each of the ear's hit windows through the app's own route (the event
    /// goes to the window, which hit-tests its view; the hover goes to the view's tracking area
    /// owner, as the window server would send it), in each state of the ear, and checks that a
    /// click opens the island and a hover reaches the ear.
    private static func inputs(_ variant: EarVariant) async -> [String] {
        guard let store, let panel, let dot else { return ["no store"] }
        var failures: [String] = []
        panel.hide(cause: "check")
        panel.ui.dotHiddenByUser = false
        let states: [(String, @MainActor () -> Void)] = [
            ("dot", { setWaiting(store, false); dot.endNoticeForCheck() }),
            ("dot and count", { setWaiting(store, true) }),
            ("title", { dot.showNoticeForCheck(short) }),
        ]
        var line: [String] = []
        for (name, set) in states {
            set()
            try? await Task.sleep(for: .seconds(0.9))
            let count = dot.hitWindowsForCheck.count
            var opened = 0, hovered = 0, worded = 0, stayed = 0
            var wrong: String?
            // The words the ear must show while the pointer is on it: none over a finished
            // chat's title, which says what it is itself.
            let want = name == "title" ? nil : store.dotCause().words
            for i in 0..<count {
                let windows = dot.hitWindowsForCheck
                guard windows.indices.contains(i), let view = windows[i].contentView else { continue }
                let w = windows[i]
                let p = NSPoint(x: w.frame.width / 2, y: w.frame.height / 2)
                let now = ProcessInfo.processInfo.systemUptime
                if let enter = NSEvent.enterExitEvent(with: .mouseEntered, location: p, modifierFlags: [], timestamp: now,
                                                      windowNumber: w.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil),
                   let exit = NSEvent.enterExitEvent(with: .mouseExited, location: p, modifierFlags: [], timestamp: now,
                                                     windowNumber: w.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil) {
                    for area in view.trackingAreas { (area.owner as? NSResponder)?.mouseEntered(with: enter) }
                    if dot.hoveringForCheck { hovered += 1 }
                    if dot.hoverWordsForCheck == want { worded += 1 } else { wrong = dot.hoverWordsForCheck ?? "no words" }
                    for area in view.trackingAreas { (area.owner as? NSResponder)?.mouseExited(with: exit) }
                }
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    if let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: now, windowNumber: w.windowNumber,
                                                  context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0) {
                        w.sendEvent(e)
                    }
                }
                try? await Task.sleep(for: .seconds(0.2))
                if panel.ui.mode != .hidden { opened += 1 }
                panel.hide(cause: "check")
                try? await Task.sleep(for: .seconds(0.8))
                if dot.hoverWordsForCheck != nil { stayed += 1 }
                // A click on a title opens its chat and ends the title: bring it back for the next window.
                if name == "title" { dot.showNoticeForCheck(short); try? await Task.sleep(for: .seconds(0.7)) }
            }
            line.append("\(name): \(count) windows, \(opened) open on click, \(hovered) hover, \(worded) say \"\(want ?? "no words")\"")
            if worded < count { failures.append("\(variant.rawValue) \(name): the ear said \"\(wrong ?? "")\" on hover, not \"\(want ?? "no words")\"") }
            if stayed > 0 { failures.append("\(variant.rawValue) \(name): the words stayed after the pointer left \(stayed) times") }
            if count == 0 { failures.append("\(variant.rawValue) \(name): the ear has no hit windows") }
            if opened < count { failures.append("\(variant.rawValue) \(name): \(count - opened) of \(count) hit windows did not open the island") }
            if hovered < count { failures.append("\(variant.rawValue) \(name): \(count - hovered) of \(count) hit windows did not take the hover") }
        }
        // The notch's words, with no finished chat's title over them.
        dot.endNoticeForCheck()
        try? await Task.sleep(for: .seconds(0.6))
        switch await hoverPeek() {
        case true?:
            line.append("rest on the notch: words \"\(notchWords ?? "none")\" at once, peeks, then \(wordsAfterPeek.map { "\"\($0)\"" } ?? "no words")")
            if notchWords != store.dotCause().words { failures.append("\(variant.rawValue): the notch hover said \"\(notchWords ?? "nothing")\"") }
            if wordsAfterPeek != nil { failures.append("\(variant.rawValue): the words stay in the peek") }
        case false?: line.append("rest on the notch: no peek"); failures.append("\(variant.rawValue): a rest on the notch did not peek")
        case nil: line.append("rest on the notch: no hover sensor")
        }
        print("  input: " + line.joined(separator: "; "))
        dot.endNoticeForCheck()
        setWaiting(store, false)
        return failures
    }

    /// The hover peek through the notch's hover sensor: the real pointer goes onto the notch and
    /// rests there (moved, not clicked), and the sensor's tracking area gets the enter and the
    /// move the window server would send it. It sends none while the screen is locked, so the
    /// check hands them over itself. Puts the pointer back. Nil when no sensor is up.
    /// The ear's words on hover in each state of the dot, most urgent last, with a still of each
    /// in `words/`, and of the peek and the open island where another chat waits.
    private static func words(_ variant: EarVariant, film: Film, dir: URL) async -> [String] {
        guard let store, let panel, let dot else { return ["no store"] }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        panel.hide(cause: "check")
        panel.ui.dotHiddenByUser = false
        dot.endNoticeForCheck()
        setWaiting(store, false)
        func put(_ i: Int, _ status: String = "idle", _ request: String? = nil) {
            store.demoApply(["kind": "thread.updated", "location": "active", "thread": row(i, status: status, request: request)])
        }
        // A row marks its chat as just opened in T3, and the store follows T3: focus after it.
        func focus(_ i: Int) { store.focusedThreadId = ChatKey.make("demo", "t\(i)") }
        func pointer(_ on: Bool) {
            guard let w = dot.hitWindowsForCheck.first, let view = w.contentView else { return }
            let p = NSPoint(x: w.frame.width / 2, y: w.frame.height / 2)
            guard let e = NSEvent.enterExitEvent(with: on ? .mouseEntered : .mouseExited, location: p, modifierFlags: [],
                                                 timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber,
                                                 context: nil, eventNumber: 0, trackingNumber: 0, userData: nil) else { return }
            for area in view.trackingAreas { on ? (area.owner as? NSResponder)?.mouseEntered(with: e) : (area.owner as? NSResponder)?.mouseExited(with: e) }
        }
        let states: [(String, String, Bool, @MainActor () -> Void)] = [
            ("1-idle", "Idle: Chat number 1", false, { focus(1) }),
            ("2-working", "Working: Make the notch calm", false, { focus(0) }),
("3-done", "Done: Make the notch calm", false, { put(0, "idle") }),
("4-failed", "Failed: Chat number 2", false, { put(0, "running"); put(2, "failed"); focus(2) }),
            ("5-approve-other", "Approve: Chat number 5", true, { put(2); put(5, "idle", "approval"); focus(1) }),
            ("6-two-wait", "2 chats wait for you", true, { put(7, "idle", "approval"); focus(1) }),
            ("7-approve", "Approve: Chat number 5", false, { put(7); focus(5) }),
            ("8-question", "Question: Chat number 5", false, { put(5, "idle", "user_input"); focus(5) }),
            ("9-broken", "T3 protocol changed", false, { put(5); focus(0); store.demoProtocolBreak(true) }),
        ]
        var failures: [String] = []
        var line: [String] = []
        for (name, want, island, set) in states {
            set()
            try? await Task.sleep(for: .seconds(0.9))
            // A chat that finishes shows its title first, and the title wins over the words.
            dot.endNoticeForCheck()
            try? await Task.sleep(for: .seconds(0.4))
            pointer(true)
            try? await Task.sleep(for: .seconds(0.6))
            let got = dot.hoverWordsForCheck
            line.append("\(name.dropFirst(2)) \"\(got ?? "none")\"")
            if got != want { failures.append("\(variant.rawValue) words \(name): \"\(got ?? "none")\", not \"\(want)\"") }
            film.still(dir.appendingPathComponent("\(name).png"))
            pointer(false)
            try? await Task.sleep(for: .seconds(0.5))
            if island {
                // The island says the cause first: a marked row for the chat that waits.
                panel.peek(autoHide: false, compact: true, cause: "check")
                try? await Task.sleep(for: .seconds(1))
                film.still(dir.appendingPathComponent("\(name)-peek.png"))
                panel.expand(cause: "check")
                try? await Task.sleep(for: .seconds(1))
                film.still(dir.appendingPathComponent("\(name)-open.png"))
                panel.hide(cause: "check")
                try? await Task.sleep(for: .seconds(0.8))
            }
        }
        print("  words: " + line.joined(separator: "; "))
        store.demoProtocolBreak(false)
        focus(0)
        setWaiting(store, false)
        try? await Task.sleep(for: .seconds(0.6))
        return failures
    }

    /// The top row on a list of chats as Henrik's might be: 2 others work and 1 asks a question;
    /// the rest are old chats that T3's sidebar shows as nothing now: a failure already seen, an
    /// archived or settled failure, a usage limit, a settled, snoozed or child chat that runs,
    /// and finished chats never opened again. Stills with a short and a long title, peeked and
    /// open, in `header/`. Fails when the counts show any of the old chats, show the waiting chat
    /// that the elsewhere row names, or leave out one it does not name.
    private static func header(film: Film, dir: URL) async -> [String] {
        guard let store, let panel, let dot else { return ["no store"] }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        panel.hide(cause: "check")
        panel.ui.dotHiddenByUser = false
        dot.endNoticeForCheck()
        let now = Date()
        func at(_ minutes: Double) -> JSON { .string(stamps.string(from: now.addingTimeInterval(-minutes * 60))) }
        func put(_ i: Int, status: String, request: String? = nil, title: String? = nil, ended: Double? = nil, seen: Double? = nil,
                 _ more: [String: JSON] = [:]) {
            guard case .object(var o) = row(i, status: status, request: request, title: title) else { return }
            o["latestRunId"] = .string("run\(i)")
            if let ended { o["latestRunCompletedAt"] = at(ended) }
            if let seen { o["lastVisitedAt"] = at(seen) }
            o.merge(more) { $1 }
            store.demoApply(["kind": "thread.updated", "location": "active", "thread": .object(o)])
        }
        func fixture() {
            put(0, status: "idle", ended: 90, seen: 60)
            put(2, status: "running"); put(3, status: "running")
            put(4, status: "idle", request: "user_input")
            // Old chats: none of them counts.
            put(5, status: "failed", ended: 300, seen: 200, ["lastError": "boom"])               // failed, seen since
            put(6, status: "failed", ended: 30, ["archivedAt": at(10)])                           // failed, archived
            put(7, status: "failed", ended: 30, ["settledOverride": "settled", "settledAt": at(10)]) // failed, settled
            put(8, status: "failed", ended: 30, ["lastErrorClass": "usage_limit"])               // a usage limit
            put(9, status: "running", ["settledOverride": "settled", "settledAt": at(10)])        // runs, settled
            put(10, status: "running", ["snoozedUntil": .string(stamps.string(from: now.addingTimeInterval(3600)))]) // runs, snoozed
            put(11, status: "running", ["lineage": ["parentThreadId": "t2"]])                     // a child of chat 2
            for i in 12..<16 { put(i, status: "idle", ended: Double(i), seen: 400) }             // finished, never opened again
        }
        fixture()
        var failures: [String] = []
        func expect(_ what: String, _ want: Store.ChatCounts) {
            let got = HeaderCounts.shownForCheck
            if got != want {
                failures.append("header counts, \(what): \(got.map { "\($0)" } ?? "none") instead of \(want), focus \(store.targetThreadId ?? "none")")
            }
        }
        // "Question: Chat number 4" names the waiting chat: the counts leave it out.
        let named = Store.ChatCounts(working: 2)
        for (name, title) in [("long", "Grok Bot for Personal Assistant Setup"), ("short", "Fix the login")] {
            put(1, status: "idle", title: title, ended: 4, seen: 1)
            store.focusedThreadId = ChatKey.make("demo", "t1")
            try? await Task.sleep(for: .seconds(0.8))
            panel.peek(autoHide: false, compact: true, cause: "check")
            try? await Task.sleep(for: .seconds(1))
            film.still(dir.appendingPathComponent("\(name)-peek.png"))
            expect("\(name) title, peek", named)
            panel.expand(cause: "check")
            try? await Task.sleep(for: .seconds(1))
            film.still(dir.appendingPathComponent("\(name)-open.png"))
            expect("\(name) title, open", named)
            panel.hide(cause: "check")
            try? await Task.sleep(for: .seconds(0.8))
        }
        // The list of chats covers the row: the question counts again.
        panel.expand(cause: "check")
        try? await Task.sleep(for: .seconds(1))
        panel.setPicker(true)
        try? await Task.sleep(for: .seconds(0.8))
        expect("open, the list of chats over the row", Store.ChatCounts(working: 2, question: 1))
        panel.setPicker(false)
        // A new approval takes the focus of a calm chat: the row still names the question.
        put(12, status: "idle", request: "approval")
        try? await Task.sleep(for: .seconds(0.8))
        expect("open, a new approval took the focus", named)
        // Back on chat 1, two others wait: the row says how many and names none, so the counts keep both.
        store.focusedThreadId = ChatKey.make("demo", "t1")
        try? await Task.sleep(for: .seconds(0.8))
        film.still(dir.appendingPathComponent("two-waiting-open.png"))
        expect("open, two waiting chats", Store.ChatCounts(working: 2, question: 1, approve: 1))
        // A failure T3 has not shown since counts; once T3 shows the chat, it goes. A new failure
        // takes the focus of a calm chat, as the approval did: back to chat 1 to count it.
        put(5, status: "failed", ended: 3, seen: 200)
        try? await Task.sleep(for: .seconds(0.8))
        store.focusedThreadId = ChatKey.make("demo", "t1")
        try? await Task.sleep(for: .seconds(0.8))
        expect("open, a new failure", Store.ChatCounts(working: 2, question: 1, approve: 1, failed: 1))
        put(5, status: "failed", ended: 3, seen: 1)
        try? await Task.sleep(for: .seconds(0.8))
        expect("open, the failure seen", Store.ChatCounts(working: 2, question: 1, approve: 1))
        // `--ear-hold <s>`: the island stays open on these chats for a hand test (computer use).
        if let i = CommandLine.arguments.firstIndex(of: "--ear-hold"), i + 1 < CommandLine.arguments.count,
           let seconds = Double(CommandLine.arguments[i + 1]) {
            print("  header: open for \(Int(seconds)) s"); fflush(stdout)
            panel.ui.pinned = true
            try? await Task.sleep(for: .seconds(seconds))
            panel.ui.pinned = false
            print("  header: picker open at the end: \(panel.ui.pickerOpen)")
        }
        panel.hide(cause: "check")
        try? await Task.sleep(for: .seconds(0.8))
        for i in 0..<12 { store.demoApply(["kind": "thread.updated", "location": "active", "thread": thread(i, waits: false)]) }
        for i in 12..<16 { store.demoApply(["kind": "thread.removed", "threadId": .string("t\(i)")]) }
        store.focusedThreadId = ChatKey.make("demo", "t0")
        print("  header: stills in \(dir.path)")
        return failures + (await places(store))
    }

    /// Every place that shows a chat's state reads `Store.chatState` and `Store.shown`, as T3's
    /// sidebar does: the list rows' words, the ear's count, the elsewhere row's words, and the
    /// dot and its words for the focused chat. Chats 20 and up, removed at the end.
    private static func places(_ store: Store) async -> [String] {
        var failures: [String] = []
        let now = Date()
        let soon = JSON.string(stamps.string(from: now.addingTimeInterval(3600)))
        let seen = JSON.string(stamps.string(from: now.addingTimeInterval(60)))
        func chat(_ i: Int, _ status: String, _ request: String? = nil, _ more: [String: JSON] = [:]) -> JSON {
            guard case .object(var o) = row(i, status: status, request: request) else { return .null }
            o.merge(more) { $1 }
            return .object(o)
        }
        // The list rows: T3's words, settled chats too.
        let rows: [(String, JSON, String?)] = [
            ("a usage limit", chat(20, "failed", nil, ["lastErrorClass": "usage_limit"]), "Limited"),
            ("a failure not seen", chat(20, "failed"), "Failed"),
            ("a failure seen since", chat(20, "failed", nil, ["lastVisitedAt": seen]), nil),
            ("a settled failure seen since", chat(20, "failed", nil, ["lastVisitedAt": seen, "settledOverride": "settled"]), nil),
            ("a sign-in refresh", chat(20, "idle", "auth_refresh"), nil),
            ("a question the run works past", chat(20, "running", nil, ["pendingRuntimeRequest":
                ["id": "r20", "kind": "user_input", "blocking": false]]), "Awaiting Input"),
            ("an approval", chat(20, "running", "approval"), "Pending Approval"),
            ("a guest's message", chat(20, "idle", nil, ["pendingGuestMessageCount": .number(1)]), "Guest Request"),
            ("work the agent waits on", chat(20, "running", nil, ["pendingBackgroundTasks": [["kind": "subagent"]]]), "Waiting"),
            ("a wait on another chat", chat(20, "running", nil, ["blockedOnThreadWait": true]), "Waiting"),
            ("setting up", chat(20, "preparing"), "Setting up"),
            ("a run that ended", chat(20, "idle"), nil),
            ("a chat that never ran", chat(20, "failed", nil, ["latestRunId": .null]), nil),
        ]
        for (name, t, want) in rows where Store.chatState(t)?.label.0 != want {
            failures.append("list row, \(name): \(Store.chatState(t)?.label.0 ?? "no words") instead of \(want ?? "no words")")
        }
        func put(_ t: JSON) { store.demoApply(["kind": "thread.updated", "location": "active", "thread": t]) }
        func focus(_ i: Int) async {
            store.focusedThreadId = ChatKey.make("demo", "t\(i)")
            try? await Task.sleep(for: .seconds(0.6))
        }
        // The ear's count: only chats T3 shows waiting in its active list.
        put(chat(21, "running", "approval", ["settledOverride": "settled"]))                       // settled
        let asked = JSON.string(stamps.string(from: now.addingTimeInterval(-600)))
        put(chat(22, "running", nil, ["snoozedUntil": soon, "snoozedAt": seen, "pendingRuntimeRequest":   // snoozed, older question
            ["id": "r22", "kind": "user_input", "createdAt": asked]]))
        put(chat(23, "running", "approval", ["snoozedUntil": soon]))                                // snoozed: an approval wakes it
        put(chat(24, "idle", "auth_refresh"))                                                       // a sign-in refresh
        put(chat(25, "running", nil, ["pendingRuntimeRequest": ["id": "r25", "kind": "user_input", "blocking": false]]))
        await focus(0)
        let want = Set([23, 25].map { ChatKey.make("demo", "t\($0)") })
        if Set(store.waiting) != want {
            failures.append("ear count: \(store.waiting.sorted()) instead of \(want.sorted())")
        }
        // The elsewhere row's words: what each waiting chat asks.
        for (i, words) in [(23, "Approve"), (25, "Question")] where store.asks(ChatKey.make("demo", "t\(i)")) != words {
            failures.append("elsewhere row, chat \(i): \(store.asks(ChatKey.make("demo", "t\(i)"))) instead of \(words)")
        }
        for i in 21...25 { store.demoApply(["kind": "thread.removed", "threadId": .string("t\(i)")]) }
        // The dot and its words for the focused chat: a usage limit is not a failure.
        put(chat(26, "failed", nil, ["lastErrorClass": "usage_limit", "title": "Limited chat"]))
        await focus(26)
        if store.indicator == .failed { failures.append("dot, a usage limit: red as a failure") }
        if !store.dotCause().words.hasPrefix("Usage limit reached") {
            failures.append("dot words, a usage limit: \(store.dotCause().words)")
        }
        put(chat(26, "failed", nil, ["lastVisitedAt": seen, "settledOverride": "settled"]))
        try? await Task.sleep(for: .seconds(0.6))
        if store.indicator == .failed { failures.append("dot, a settled failure seen since: red") }
        put(chat(26, "failed"))
        try? await Task.sleep(for: .seconds(0.6))
        if store.indicator != .failed { failures.append("dot, a failure not seen: \(store.indicator) instead of red") }
        store.demoApply(["kind": "thread.removed", "threadId": "t26"])
        await focus(0)
        print("  header: \(rows.count) list rows, ear count, elsewhere words, dot checked"); fflush(stdout)
        return failures
    }

    /// What the ear said 60 ms into the notch hover, and in the peek it opened.
    private static var notchWords: String?, wordsAfterPeek: String?

    private static func hoverPeek() async -> Bool? {
        guard let panel, let primary = NSScreen.screens.first, let back = CGEvent(source: nil)?.location,
              let w = panel.hoverSensor.windowsForCheck.first(where: \.isVisible), let view = w.contentView else { return nil }
        func move(_ p: CGPoint) {
            CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
        }
        panel.hide(cause: "check")
        try? await Task.sleep(for: .seconds(0.8))
        let r = w.frame
        move(CGPoint(x: r.midX, y: primary.frame.maxY - r.midY)) // CoreGraphics counts y down from the top
        try? await Task.sleep(for: .milliseconds(100))
        let p = NSPoint(x: r.width / 2, y: r.height / 2), now = ProcessInfo.processInfo.systemUptime
        let owners = view.trackingAreas.compactMap { $0.owner as? NSResponder }
        if let enter = NSEvent.enterExitEvent(with: .mouseEntered, location: p, modifierFlags: [], timestamp: now, windowNumber: w.windowNumber,
                                              context: nil, eventNumber: 0, trackingNumber: 0, userData: nil) {
            owners.forEach { $0.mouseEntered(with: enter) }
        }
        if let moved = NSEvent.mouseEvent(with: .mouseMoved, location: p, modifierFlags: [], timestamp: now, windowNumber: w.windowNumber,
                                          context: nil, eventNumber: 0, clickCount: 0, pressure: 0) {
            owners.forEach { $0.mouseMoved(with: moved) }
        }
        // The words come at once; the peek after the rest takes them.
        try? await Task.sleep(for: .milliseconds(60))
        notchWords = dot?.hoverWordsForCheck
        try? await Task.sleep(for: .milliseconds(Int(PanelController.hoverRestMs) + 340))
        let peeked = panel.ui.mode == .peek
        wordsAfterPeek = dot?.hoverWordsForCheck
        move(back)
        if let exit = NSEvent.enterExitEvent(with: .mouseExited, location: p, modifierFlags: [], timestamp: now, windowNumber: w.windowNumber,
                                             context: nil, eventNumber: 0, trackingNumber: 0, userData: nil) {
            owners.forEach { $0.mouseExited(with: exit) }
        }
        panel.hide(cause: "check")
        try? await Task.sleep(for: .seconds(0.8))
        return peeked
    }

    /// The open and the close drawn at 1/`pace` speed: every time in them scales, so each frame
    /// is a frame of the real motion, and the island, which takes long to draw, still gives a
    /// frame for each 1/(25 * pace) s of it. It runs from an ear with the dot only, with the
    /// count, and with a finished chat's title, and writes 12-frame strips with the real times,
    /// the first frame of each open, the frame with the largest inset, and `slow.mov`.
    private static func slow(_ variant: EarVariant, film: Film, dir: URL) async -> [String] {
        guard let store, let panel, let dot else { return ["no store"] }
        let pace = 6.0
        print("== \(variant.rawValue.uppercased()): slowed \(Int(pace)) times")
        panel.hide(cause: "check")
        panel.ui.dotHiddenByUser = false
        try? await Task.sleep(for: .seconds(1))
        film.startMovie(dir.appendingPathComponent("slow.mov"))
        var failures: [String] = []
        var csv = csvHeader
        let cases: [(String, @MainActor () -> Void)] = [
            ("dot", { dot.endNoticeForCheck(); setWaiting(store, false) }),
            ("count", { dot.endNoticeForCheck(); setWaiting(store, true) }),
            ("title", { setWaiting(store, false); dot.showNoticeForCheck(short) }),
        ]
        for (ear, setUp) in cases {
            setUp()
            try? await Task.sleep(for: .seconds(1.2))
            AppMotion.pace = pace
            film.timeScale = pace
            let steps: [(Bool, @MainActor () -> Void)] = [(true, { panel.expand(cause: "check") }), (false, { panel.hide(cause: "check") })]
            for (opening, start) in steps {
                let name = "\(ear) \(opening ? "open" : "close")"
                let frames = await film.record(pixels: true, keepFrames: true, start: start)
                let real = frames.map { f in var f = f; f.t /= pace; return f }
                print(String(format: "  %@ %3d frames, %.0f ms real", name.padding(toLength: 17, withPad: " ", startingAt: 0), real.count,
                             (real.last?.t ?? 0) * 1000))
                failures += judgeShape(real, name: "\(variant.rawValue) slowed \(name)", opening: opening)
                if let gaps = real.map({ $0.gaps }).max(), gaps > 0 { failures.append("\(variant.rawValue) slowed \(name): the shape comes apart") }
                for (i, f) in real.enumerated() { csv += csvRow(name, i, f) }
                // The frames that prove the start: the first with the island's body (the last, on
                // a close), and the one with the largest inset.
                let file = "\(ear)-\(opening ? "open" : "close")"
                let drawn = real.filter { $0.geo != nil }
                if let first = opening ? drawn.dropFirst().first : drawn.dropLast().last, let g = first.geo {
                    film.saveFrame(first, to: dir.appendingPathComponent("outline-\(file)-start.png"))
                    print(String(format: "    %@ at %.0f ms: body %.1f | %.1f pt, bar %.1f | %.1f pt, %.1f pt down", opening ? "first frame" : "last frame",
                                 first.t * 1000, g.left, g.right, g.barLeft, g.barRight, g.bottom))
                }
                if let worst = real.filter({ $0.inset != nil }).max(by: { $0.inset! < $1.inset! }) {
                    film.saveFrame(worst, to: dir.appendingPathComponent("outline-\(file)-worst.png"))
                }
                film.saveStrip(real, to: dir.appendingPathComponent("strip-\(ear)-\(opening ? "closed-to-open" : "open-to-closed").png"),
                               title: "\(variant.rawValue.uppercased()) with the \(ear): \(opening ? "closed -> open" : "open -> closed"), drawn at 1/\(Int(pace)) speed, real times",
                               count: 12)
                try? await Task.sleep(for: .seconds(0.3))
            }
            AppMotion.pace = 1
            film.timeScale = 1
        }
        await film.stopMovie()
        try? csv.write(to: dir.appendingPathComponent("motion-slow.csv"), atomically: true, encoding: .utf8)
        dot.endNoticeForCheck()
        setWaiting(store, false)
        return failures
    }

    private static func setWaiting(_ store: Store, _ on: Bool) {
        for i in [5, 7] { store.demoApply(["kind": "thread.updated", "location": "active", "thread": thread(i, waits: on)]) }
    }

    private static let stamps = ISO8601DateFormatter()

    /// A chat row as T3's shell stream sends it. The focused chat (0) runs.
    private static func thread(_ i: Int, waits: Bool) -> JSON {
        row(i, status: i == 0 ? "running" : "idle", request: waits ? "approval" : nil)
    }

    /// A chat row with this run status and, if any, a request of this kind. "idle" is a run
    /// that ended: T3 sends "completed" for it (a thread at "idle" shows as waiting).
    private static func row(_ i: Int, status: String, request: String?, title: String? = nil) -> JSON {
        let stamp = stamps.string(from: Date().addingTimeInterval(Double(-i * 600)))
        let runs: Set<String> = ["preparing", "starting", "running", "waiting"]
        let status = status == "idle" ? "completed" : status
        return .object([
"id": .string("t\(i)"), "title": .string(title ?? (i == 0 ? "Make the notch calm" : "Chat number \(i)")), "projectId": .string("p\(i % 3)"),
            "providerInstanceId": "claudeAgent", "lineage": ["parentThreadId": .null],
            "createdAt": .string(stamp), "updatedAt": .string(stamp), "latestUserMessageAt": .string(stamp),
            "latestRunStartedAt": .string(stamp), "latestRunCompletedAt": .null,
"status": .string(status), "activityRunStatus": runs.contains(status) ? .string(status) : .null,
            "deletedAt": .null, "archivedAt": .null, "settledAt": .null, "pinnedAt": .null,
            "branch": .null, "opens": ["openedAt": .number(Date().timeIntervalSince1970 * 1000)],
"pendingRuntimeRequest": request.map { ["id": .string("r\(i)\($0)"), "kind": .string($0), "blocking": true] } ?? .null,
        ])
    }
}

/// The app's motions, named apart from the check's own `Motion`.
typealias AppMotion = Motion

/// The geometry the shapes drew on their last frame, read by `--ear-check` on each frame of the
/// display. The shapes write it only while the check runs.
@MainActor
enum ShapeProbe {
    nonisolated(unsafe) static var on = false
    /// The ear's black, in its window's view (top-left origin).
    nonisolated(unsafe) static var ear: CGRect?
    /// The island's black: x from the middle of its window, y down from its top.
    nonisolated(unsafe) static var island: CGRect?
    /// The island's body and the closed bar it grows from, as it drew them last.
    nonisolated(unsafe) static var islandGeometry: IslandGeometry?

    /// Reaches are from the notch's middle, depths down from the top of the screen.
    struct IslandGeometry {
        var left: CGFloat, right: CGFloat, bottom: CGFloat, radius: CGFloat
        /// The closed bar's edges, and the open island's.
        var barLeft: CGFloat, barRight: CGFloat, openHalf: CGFloat
        /// How far the part under the notch shows below the body.
        var chinOut: CGFloat
        var width: CGFloat { left + right }
    }


    /// Which window a `NotchShape` is drawn in.
    enum Target { case ear, island }
}

/// Draws the app's windows over a drawn menu bar and notch on each frame of the display, measures
/// the black shape, and keeps frames for strips and a film.
@MainActor
final class Film: NSObject {
    struct Frame {
        var t: Double
        let left: CGFloat, right: CGFloat, down: CGFloat
        /// Gaps of menu bar between black parts on the shape's top row (pictures only).
        var gaps = 0
        var image: CGImage?
        /// The body's width and its bottom, in points: from the picture when there is one, else
        /// from the geometry.
        var body: CGSize?
        /// The island's geometry as it drew this frame.
        var geo: ShapeProbe.IslandGeometry?
        /// How much narrower than the bar's row the body's rows clear of its bottom corners are,
        /// both sides together, in points (pictures only), and how many rows that is.
        var inset: CGFloat?
        var insetRows = 0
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
    /// The island's geometry as the views drew it.
    var bodyProbe: (() -> ShapeProbe.IslandGeometry?)?
    /// How many times slower the motion runs: the settle times scale with it.
    var timeScale = 1.0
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
        region = NSRect(x: notch.midX - 380, y: screen.frame.maxY - 560, width: 760, height: 560)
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
        // An island off screen last drew with no ear (`liveEar`): its geometry is not the
        // open's first frame, so it must not count until the island draws again.
        if ShapeProbe.on, bodyProbe?() == nil { ShapeProbe.island = nil; ShapeProbe.islandGeometry = nil }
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
            // At rest for 0.35 s, or 2.5 s at most (times the slowdown).
            let k = timeScale
            if now - lastChange > 0.35 * k && now - start > 0.5 * k || now - start > 2.5 * k, let settled {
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
            var f = Frame(t: now - start, left: m.0, right: m.1, down: m.2)
            if let geo = bodyProbe?() { f.geo = geo; f.body = CGSize(width: geo.width, height: geo.bottom) }
            frames.append(f)
            return
        }
        guard let image = composite() else { return }
        let m = measure(image)
        if let last = frames.last, abs(last.left - m.0) + abs(last.right - m.1) + abs(last.down - m.2) > 0.01 { lastChange = now }
        var f = Frame(t: now - start, left: m.0, right: m.1, down: m.2, gaps: gaps(image), image: keep ? image : nil)
        // Drawing the picture drew the shapes, so the geometry is this picture's.
        f.geo = bodyProbe?()
        (f.body, f.inset, f.insetRows) = outline(image, geo: f.geo)
        frames.append(f)
        if writer != nil { append(image, at: now) }
    }

    /// One kept frame, cropped to the shape.
    func saveFrame(_ f: Frame, to url: URL) {
        guard let image = f.image else { return }
        save(crop(image, to: tightRect(for: image)), url)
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

    /// The outline row by row, against the bar's row just below the shoulders and above the
    /// island's header text. Returns the body's
    /// width and bottom: the widest row under the bar and the lowest black, the bar's row while
    /// the body is shallow or the island not drawn, and nothing while the part under the notch
    /// shows below the body and hides its bottom. Then how much narrower than the bar's row the
    /// body's rows clear of its bottom corners are, both sides together, and over how many rows.
    private func outline(_ image: CGImage, geo: ShapeProbe.IslandGeometry?) -> (CGSize?, CGFloat?, Int) {
        guard let data = image.dataProvider?.data, let p = CFDataGetBytePtr(data) else { return (nil, nil, 0) }
        let w = image.width, h = image.height, row = image.bytesPerRow
        func black(_ x: Int, _ y: Int) -> Bool { let o = y * row + x * 4; return p[o] < 10 && p[o + 1] < 10 && p[o + 2] < 10 }
        func span(_ y: Int) -> (Int, Int)? {
            guard let l = (0..<w).first(where: { black($0, y) }), let r = (0..<w).last(where: { black($0, y) }) else { return nil }
            return (l, r + 1)
        }
        let barRow = Int((EarSpec.shoulder + 1) * scale)
        guard let bar = span(barRow) else { return (nil, nil, 0) }
        let barWidth = CGFloat(bar.1 - bar.0) / scale
        let bandH = Int(notch.height * scale)
        var bottom = bandH
        for y in stride(from: h - 1, through: bandH, by: -1) where span(y) != nil { bottom = y + 1; break }
        // Closed, the body is the bar.
        guard let geo else { return (CGSize(width: barWidth, height: notch.height), nil, 0) }
        // Rows under the band (the header's text in the band may sit at the body's edge as it
        // grows) and clear of the body's bottom corners: a continuous corner reaches about 1.6
        // times its radius up the side. The rows of the part under the notch are below the body.
        let bodyBottom = min(bottom, Int(geo.bottom * scale))
        let clear = bodyBottom - Int(ceil(1.6 * geo.radius * scale))
        var insets: [CGFloat] = []
        var widest = 0
        if barRow + 1 < bodyBottom {
            for y in (barRow + 1)..<bodyBottom {
                guard let (l, r) = span(y) else { continue }
                guard y >= bandH + Int(2 * scale) else { continue }
                widest = max(widest, r - l)
                if y < clear { insets.append(CGFloat(max(0, l - bar.0) + max(0, bar.1 - r)) / scale) }
            }
        }
        // A bar that stands out shows on every body row; the island's content (a field's border,
        // text the shape still clips) breaks the black at the edge on a few rows only. So the
        // inset is the 90th percentile of the rows, not their largest.
        let inset = insets.isEmpty ? nil : insets.sorted()[Int(Double(insets.count - 1) * 0.9)]
        if geo.chinOut > 0.5 { return (nil, inset, insets.count) }
        // A body less than 8 pt below the band is all bottom corner: its rows say nothing of its
        // width, which is still the bar's.
        if bottom - bandH < Int(8 * scale) || widest == 0 {
            return (CGSize(width: barWidth, height: CGFloat(bottom) / scale), inset, insets.count)
        }
        return (CGSize(width: CGFloat(widest) / scale, height: CGFloat(bottom) / scale), inset, insets.count)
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

    /// `count` frames of a motion in a row, evenly in time from the start to the end, each with its time.
    func saveStrip(_ frames: [Frame], to url: URL, title: String, count: Int = 8) {
        let kept = frames.filter { $0.image != nil }
        guard let lastT = kept.last?.t, kept.count > 2 else { return }
        // The time the shape came within a point of where it rests: the last fraction of a
        // spring's settle would take half the strip and show nothing.
        var end = lastT
        if let rest = kept.last {
            for i in stride(from: kept.count - 1, through: 0, by: -1) {
                let f = kept[i]
                if abs(f.left - rest.left) + abs(f.right - rest.right) + abs(f.down - rest.down) > 1 { end = kept[min(i + 1, kept.count - 1)].t; break }
            }
        }
        let picks = (0..<count).map { i -> Frame in
            let t = end * Double(i) / Double(count - 1)
            return kept.min { abs($0.t - t) < abs($1.t - t) }!
        }
        // One crop that holds the largest frame.
        let union = picks.compactMap(\.image).map(tightRect(for:)).reduce(CGRect.null) { $0.union($1) }
        let cellW = Int(union.width), cellH = Int(union.height), gap = Int(8 * scale), label = Int(22 * scale)
        // Rows of at most six frames, so a long strip still reads.
        let columns = min(count, 6), lines = (count + columns - 1) / columns
        let lineH = cellH + label + gap
        let w = cellW * columns + gap * (columns + 1), h = lineH * lines + label + gap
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
            let x = gap + (i % columns) * (cellW + gap)
            let y = (lines - 1 - i / columns) * lineH + label
            ctx.draw(part, in: CGRect(x: x, y: y, width: part.width, height: part.height))
            let text = String(format: "%.0f ms", f.t * 1000) as NSString
            text.draw(at: NSPoint(x: x, y: y - label + label / 4), withAttributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 11 * scale, weight: .regular),
                                                                        .foregroundColor: NSColor(white: 0.7, alpha: 1)])
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let out = ctx.makeImage() else { return }
        // A long strip at half size, so it still opens as one picture.
        if count > 8, let half = CGContext(data: nil, width: w / 2, height: h / 2, bitsPerComponent: 8, bytesPerRow: w / 2 * 4,
                                           space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                           bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
            half.interpolationQuality = .high
            half.draw(out, in: CGRect(x: 0, y: 0, width: w / 2, height: h / 2))
            if let small = half.makeImage() { save(small, url); return }
        }
        save(out, url)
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
