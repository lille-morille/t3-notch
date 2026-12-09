import AppKit
import ApplicationServices
import Vision

// Select mode's eval cases: a frozen screen, what Accessibility said at some points, and what
// the pick there should be. The picker's logic runs on a case with no live screen, so a case
// gives the same answer on any Mac. Cases hold real screen content: they live in
// `~/.local/share/t3-notch/select-eval/`, never in the repo.

/// One frozen screen and its points.
struct SelectCase: Codable {
    var name: String
    /// The captured screen in global points (top-left origin).
    var screen: Box
    /// The screen's picture, next to `case.json`.
    var image = "screen.png"
    /// "live" (captured with Accessibility) or "picture" (only pixels, no Accessibility).
    var source: String
    var note: String?
    var points: [Point]
    /// Every element of the apps on screen, for the picture of the Accessibility layer.
    var tree: [Node]?

    struct Box: Codable, Equatable {
        var x: Double, y: Double, w: Double, h: Double
        init(_ r: CGRect) { x = Double(r.minX); y = Double(r.minY); w = Double(r.width); h = Double(r.height) }
        var rect: CGRect { CGRect(x: x, y: y, width: w, height: h) }
    }

    /// One level of the Accessibility chain at a point, smallest first; the window is last.
    struct Level: Codable {
        var frame: Box
        var role: String?
        var label: String?
    }

    struct Point: Codable {
        var name: String
        var x: Double
        var y: Double
        /// What kind of thing is under the point (text, pill, button, row, image, paragraph...).
        var kind: String?
        /// The app's hit test found an element. False for a picture case.
        var axHit = false
        /// The raw Accessibility chain (before the picture's parts), nil for a picture case.
        var levels: [Level]?
        /// `AXSource.preferredIndex` at capture.
        var preferred: Int?
        /// The box the pick should be, and the least overlap that counts (default 0.7).
        var expect: Box?
        /// Other boxes that count as right (a word where the line is expected, say).
        var alts: [Box]?
        var minIoU: Double?
        var p: CGPoint { CGPoint(x: x, y: y) }
    }

    struct Node: Codable {
        var frame: Box
        var role: String?
        var label: String?
        var depth: Int
    }

    static var root: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/t3-notch/select-eval")
    }

    static func load(_ dir: URL) throws -> SelectCase {
        try JSONDecoder().decode(SelectCase.self, from: Data(contentsOf: dir.appendingPathComponent("case.json")))
    }

    func save(to dir: URL) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(self).write(to: dir.appendingPathComponent("case.json"))
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dir.appendingPathComponent("case.json").path)
    }

    func picture(in dir: URL) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(dir.appendingPathComponent(image) as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }
}

// MARK: - Today's pick, replayed

/// What the picker offers at a point of a case, and the level it starts on.
struct ReplayedPick {
    struct Level { let frame: CGRect; let source: PickSource; let label: String? }
    var levels: [Level]
    var winner: Int
    var won: Level? { levels.indices.contains(winner) ? levels[winner] : nil }
}

enum SelectReplay {
    /// Runs the picker's sources after Accessibility (the picture's parts) on the recorded
    /// chain, as `ScreenPicker` would, with no app asked.
    static func today(_ c: SelectCase, _ point: SelectCase.Point, image: ImageSource) -> ReplayedPick {
        var chain = ElementChain()
        chain.pid = 1
        if let levels = point.levels, !levels.isEmpty {
            chain.window = levels.last!.frame.rect
            chain.frames = levels.map(\.frame.rect)
            chain.elements = levels.map { _ in nil }
            chain.labels = levels.map(\.label)
            chain.roles = levels.map(\.role)
            chain.axHit = point.axHit
            chain.preferred = point.preferred
        } else {
            chain.window = c.screen.rect
            chain.frames = [c.screen.rect]
            chain.elements = [nil]
            chain.labels = ["Screen"]
            chain.roles = [nil]
        }
        let r = image.refine(chain, at: point.p)
        let levels = r.frames.indices.map { i in
            ReplayedPick.Level(frame: r.frames[i],
                               source: r.isPicture(at: i) ? .vision : r.role(at: i) != nil ? .ax : .window,
                               label: r.labels.indices.contains(i) ? r.labels[i] : nil)
        }
        return ReplayedPick(levels: levels, winner: min(max(r.preferred ?? 0, 0), max(levels.count - 1, 0)))
    }
}

// MARK: - Text in the picture

/// Vision's text recognition, run on this Mac only.
enum ScreenText {
    struct Line { let frame: CGRect; let text: String; let words: [CGRect] }

    /// The text lines in `image` (which shows `screen`), with a box per word, in global points.
    static func lines(in image: CGImage, screen: CGRect, fast: Bool = false, region: CGRect? = nil) -> [Line] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = fast ? .fast : .accurate
        request.usesLanguageCorrection = false
        if let region {
            // Vision's region is normalized, origin bottom-left.
            let r = region.intersection(screen)
            request.regionOfInterest = CGRect(x: (r.minX - screen.minX) / screen.width,
                                              y: 1 - (r.maxY - screen.minY) / screen.height,
                                              width: r.width / screen.width, height: r.height / screen.height)
        }
        try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        func toScreen(_ n: CGRect) -> CGRect {
            CGRect(x: screen.minX + n.minX * screen.width, y: screen.minY + (1 - n.maxY) * screen.height,
                   width: n.width * screen.width, height: n.height * screen.height)
        }
        return (request.results ?? []).compactMap { obs in
            guard let top = obs.topCandidates(1).first else { return nil }
            let s = top.string
            var words: [CGRect] = []
            var i = s.startIndex
            while i < s.endIndex {
                guard let start = s[i...].firstIndex(where: { !$0.isWhitespace }) else { break }
                let end = s[start...].firstIndex(where: \.isWhitespace) ?? s.endIndex
                if let b = try? top.boundingBox(for: start..<end)?.boundingBox { words.append(toScreen(b)) }
                i = end
            }
            return Line(frame: toScreen(obs.boundingBox), text: s, words: words)
        }
    }
}

/// The screen's picture in gray at full resolution, to find the ink in a box: the pixels that
/// differ from the box's background (its most common gray along the edge).
struct InkMap {
    let gray: [UInt8]
    let w: Int, h: Int
    let scale: CGFloat
    let screen: CGRect

    init?(_ image: CGImage, screen: CGRect) {
        let w = image.width, h = image.height
        guard w > 0, h > 0, screen.width > 0 else { return nil }
        self.w = w; self.h = h
        scale = CGFloat(w) / screen.width
        self.screen = screen
        var px = [UInt8](repeating: 0, count: w * h)
        let ok = px.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        gray = px
    }

    /// The box of the ink inside `r` (grown by 2 pt), in global points, or nil when there is none.
    func tight(_ r: CGRect) -> CGRect? {
        let g = r.insetBy(dx: -2, dy: -2)
        let x0 = max(0, Int(((g.minX - screen.minX) * scale).rounded(.down))), x1 = min(w - 1, Int(((g.maxX - screen.minX) * scale).rounded(.up)))
        let y0 = max(0, Int(((g.minY - screen.minY) * scale).rounded(.down))), y1 = min(h - 1, Int(((g.maxY - screen.minY) * scale).rounded(.up)))
        guard x1 > x0 + 1, y1 > y0 + 1 else { return nil }
        var counts = [Int](repeating: 0, count: 32)
        for x in x0...x1 { counts[Int(gray[y0 * w + x]) / 8] += 1; counts[Int(gray[y1 * w + x]) / 8] += 1 }
        for y in y0...y1 { counts[Int(gray[y * w + x0]) / 8] += 1; counts[Int(gray[y * w + x1]) / 8] += 1 }
        let bg = (counts.indices.max { counts[$0] < counts[$1] } ?? 0) * 8 + 4
        var bx0 = Int.max, bx1 = -1, by0 = Int.max, by1 = -1
        for y in y0...y1 {
            for x in x0...x1 where abs(Int(gray[y * w + x]) - bg) > 48 {
                bx0 = min(bx0, x); bx1 = max(bx1, x); by0 = min(by0, y); by1 = max(by1, y)
            }
        }
        guard bx1 >= bx0, by1 >= by0 else { return nil }
        // Vision's word box often takes in a glyph of the next word: split the ink at gaps as
        // wide as a space (a fifth of the ink's height) and keep the widest group.
        func inked(_ x: Int) -> Bool { (by0...by1).contains { abs(Int(gray[$0 * w + x]) - bg) > 48 } }
        let space = max(2, (by1 - by0 + 1) / 5)
        var groups: [(Int, Int)] = []
        var start: Int?, last = bx0, gap = 0
        for x in bx0...bx1 {
            if inked(x) {
                if start == nil { start = x } else if gap >= space { groups.append((start!, last)); start = x }
                last = x; gap = 0
            } else { gap += 1 }
        }
        if let start { groups.append((start, last)) }
        if let widest = groups.max(by: { $0.1 - $0.0 < $1.1 - $1.0 }) {
            bx0 = widest.0; bx1 = widest.1
            by0 = Int.max; by1 = -1
            for y in y0...y1 {
                for x in bx0...bx1 where abs(Int(gray[y * w + x]) - bg) > 48 { by0 = min(by0, y); by1 = max(by1, y) }
            }
        }
        return CGRect(x: screen.minX + CGFloat(bx0) / scale, y: screen.minY + CGFloat(by0) / scale,
                      width: CGFloat(bx1 - bx0 + 1) / scale, height: CGFloat(by1 - by0 + 1) / scale)
    }
}

// MARK: - Capture

/// `--select-case <dir> [--grid pt] [--note text] [name=x,y[:kind] ...]` saves the main screen
/// as an eval case: its picture, the Accessibility chain at each named point and on a grid
/// (default every 80 pt), and every element of the apps on screen. It sends nothing and quits.
/// Run it from a shell that has Accessibility and Screen Recording.
@MainActor
enum SelectCaseCapture {
    static func runIfAsked() {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--select-case"), args.indices.contains(i + 1) else { return }
        let dir = URL(fileURLWithPath: args[i + 1])
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        NSApp.finishLaunching()
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        let grid = value(after: "--grid").flatMap(Double.init) ?? 80
        guard let screen = ScreenSpace.screens.first else { print("select-case: no screen"); exit(1) }
        // The picture first, as select mode takes it when it starts.
        var shots: [FrozenScreen]?
        Task { shots = await ScreenCapture.screens(nil) }
        while shots == nil { spin(0.01) }
        guard let image = shots?.first?.image,
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            print("select-case: no picture (Screen Recording?)"); exit(1)
        }
        let pngURL = dir.appendingPathComponent("screen.png")
        try? png.write(to: pngURL)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: pngURL.path)
        var named: [SelectCase.Point] = []
        for a in args[(i + 2)...] where !a.hasPrefix("--") && a.contains("=") {
            let parts = a.split(separator: "=", maxSplits: 1).map(String.init)
            let rest = parts[1].split(separator: ":", maxSplits: 1).map(String.init)
            let xy = rest[0].split(separator: ",").compactMap { Double($0) }
            guard xy.count == 2 else { continue }
            named.append(.init(name: parts[0], x: xy[0], y: xy[1], kind: rest.count > 1 ? rest[1] : nil))
        }
        var gridPoints: [SelectCase.Point] = []
        if grid > 0 {
            var y = screen.minY + grid / 2
            while y < screen.maxY {
                var x = screen.minX + grid / 2
                while x < screen.maxX {
                    gridPoints.append(.init(name: "g\(Int(x)),\(Int(y))", x: x, y: y))
                    x += grid
                }
                y += grid
            }
        }
        let windows = WindowSource(), ax = AXSource()
        func probe(_ p: CGPoint) -> ElementChain { ax.refine(windows.refine(ElementChain(), at: p), at: p) }
        // Chromium apps build their tree at the first ask: ask each app once, then wait.
        for pt in named + gridPoints.enumerated().filter({ $0.offset % 7 == 0 }).map(\.element) { _ = probe(pt.p) }
        spin(1.2)
        let start = ContinuousClock.now
        let points = (named + gridPoints).map { pt -> SelectCase.Point in
            var pt = pt
            let chain = probe(pt.p)
            guard chain.pid != 0 else { return pt }
            pt.axHit = chain.axHit
            pt.preferred = chain.preferred
            pt.levels = chain.frames.indices.map { i in
                SelectCase.Level(frame: .init(chain.frames[i]), role: chain.role(at: i),
                                 label: chain.labels.indices.contains(i) ? chain.labels[i] : nil)
            }
            return pt
        }
        let probeMs = Int(((ContinuousClock.now - start).seconds * 1000).rounded())
        let tree = TreeDump.elements(on: screen)
        ax.restoreTrees()
        let c = SelectCase(name: dir.lastPathComponent, screen: .init(screen), source: "live",
                           note: value(after: "--note"), points: points, tree: tree)
        do { try c.save(to: dir) } catch { print("select-case: \(error)"); exit(1) }
        print("select-case: \(dir.path): \(named.count) named and \(gridPoints.count) grid points in \(probeMs) ms, \(tree.count) elements")
        exit(0)
    }

    static func spin(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }

    static func value(after flag: String) -> String? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: flag), args.indices.contains(i + 1) else { return nil }
        return args[i + 1]
    }
}

/// Every element with a frame on the screen, of the apps that show a window there, the menu
/// bar and the menu bar items. Bounded in count and time; slow apps are cut short.
enum TreeDump {
    static func elements(on screen: CGRect, limit: Int = 8000, seconds: Double = 10) -> [SelectCase.Node] {
        let deadline = Date().addingTimeInterval(seconds)
        var pids: [pid_t] = []
        if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for w in list {
                guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, let layer = w[kCGWindowLayer as String] as? Int,
                      layer >= 0, layer < 1000, !pids.contains(pid) else { continue }
                pids.append(pid)
            }
        }
        if let front = NSWorkspace.shared.frontmostApplication?.processIdentifier, !pids.contains(front) { pids.insert(front, at: 0) }
        // Menu bar items belong to apps with no window on screen too.
        for app in NSWorkspace.shared.runningApplications where !pids.contains(app.processIdentifier) {
            pids.append(app.processIdentifier)
        }
        // Windows front to back, to keep only elements that show (not those of hidden windows).
        var shown: [(pid: pid_t, frame: CGRect, server: Bool)] = []
        if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for w in list {
                guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, let layer = w[kCGWindowLayer as String] as? Int,
                      layer >= 0, layer < 1000, (w[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                      let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                      let r = CGRect(dictionaryRepresentation: b as CFDictionary) else { continue }
                shown.append((pid, r, (w[kCGWindowOwnerName as String] as? String) == "Window Server"))
            }
        }
        func visible(_ f: CGRect, of pid: pid_t) -> Bool {
            guard let top = shown.first(where: { $0.frame.contains(CGPoint(x: f.midX, y: f.midY)) }) else { return false }
            return top.pid == pid || top.server // the menu bar's window belongs to the window server
        }
        var out: [SelectCase.Node] = []
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        for pid in pids {
            guard out.count < limit, Date() < deadline else { break }
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.1)
            var roots: [AXUIElement] = []
            func add(_ attr: String) {
                var v: CFTypeRef?
                guard AXUIElementCopyAttributeValue(app, attr as CFString, &v) == .success, let v else { return }
                if CFGetTypeID(v) == AXUIElementGetTypeID() { roots.append(v as! AXUIElement) }
                else if let list = v as? [AXUIElement] { roots += list }
            }
            add("AXExtrasMenuBar")
            if pid == front { add(kAXMenuBarAttribute) }
            add(kAXWindowsAttribute)
            var stack = roots.map { ($0, 0) }
            while let (e, depth) = stack.popLast(), out.count < limit, Date() < deadline {
                AXUIElementSetMessagingTimeout(e, 0.05)
                guard let f = AXSource.frame(of: e), f.intersects(screen), f.width >= 2, f.height >= 2 else { continue }
                let role = AXSource.string(e, kAXRoleAttribute)
                // A menu's items are off screen until it opens.
                if role == "AXMenu" { continue }
                if visible(f.intersection(screen), of: pid) {
                    out.append(.init(frame: .init(f.intersection(screen)), role: role,
                                     label: AXSource.name(of: e), depth: depth))
                }
                var v: CFTypeRef?
                guard depth < 40, AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &v) == .success,
                      let children = v as? [AXUIElement] else { continue }
                stack += children.prefix(400).reversed().map { ($0, depth + 1) }
            }
        }
        return out
    }
}
