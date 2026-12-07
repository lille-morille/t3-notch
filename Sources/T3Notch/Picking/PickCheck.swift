import AppKit

/// `--pick-check x,y [x,y ...]` runs the picker at each point (global points, top-left origin)
/// as select mode's pointer would, prints the pick, every level and the windows there, and
/// quits. It shows no overlay and takes no event, so it changes nothing on the screen. Run it
/// from a shell that has Accessibility (it uses the shell's grants).
@MainActor
enum PickCheck {
    static func runIfAsked() {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--pick-check") else { return }
        let points = args[(i + 1)...].prefix { !$0.hasPrefix("--") }.compactMap(point)
        let picker = ScreenPicker()
        picker.screens = ScreenSpace.screens
        for p in points {
            var answered = false
            let start = ContinuousClock.now
            picker.point(at: p, accept: { true }) { _ in answered = true }
            while !answered, ContinuousClock.now - start < .seconds(3) {
                RunLoop.main.run(until: Date().addingTimeInterval(0.002))
            }
            let ms = Int(((ContinuousClock.now - start).seconds * 1000).rounded())
            print("@ \(Int(p.x)),\(Int(p.y))  \(answered ? "\(ms) ms" : "no answer in 3 s")")
            if let pick = picker.current { print("  pick: \(line(pick))") } else { print("  pick: none") }
            for (n, level) in picker.levels.enumerated() { print("  \(n): \(line(level))") }
            print("  windows: " + windowsAt(p).joined(separator: " | "))
        }
        exit(0)
    }

    private static func point(_ s: String) -> CGPoint? {
        let parts = s.split(separator: ",").compactMap { Double($0) }
        return parts.count == 2 ? CGPoint(x: parts[0], y: parts[1]) : nil
    }

    private static func line(_ p: Pick) -> String {
        let f = p.frame.integral
        return "\(p.source.rawValue) \(Int(f.minX)),\(Int(f.minY)) \(Int(f.width))x\(Int(f.height)) \(p.label ?? "-")"
    }

    /// Every on-screen window that holds `p`, front first: owner, layer and title.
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
