import AppKit
import ImageIO

/// A free place on the screen for the test windows of a live check. Another app's window, a
/// system dialog or a notification banner over a test window makes picks there wrong, and the
/// check then fails for a reason that is not in the code. A banner draws inside a window as
/// large as the screen, so the window list cannot tell; the picture can. Runs before select
/// mode starts: its overlay is over every window.
@MainActor
enum CheckWindows {
    /// Puts `window` at the first of `places` (top-left corners, global points with a top-left
    /// origin) where nothing covers it and it does not overlap `avoid`. Nil when it found one;
    /// else what covers the window at the last place tried.
    static func place(_ window: NSWindow, at places: [CGPoint], avoid: [CGRect] = []) async -> String? {
        guard let top = NSScreen.screens.first?.frame.maxY else { return "no screen" }
        var last = "no free place"
        for p in places {
            let frame = CGRect(origin: p, size: window.frame.size)
            if avoid.contains(where: { $0.intersects(frame) }) { continue }
            window.setFrameTopLeftPoint(NSPoint(x: p.x, y: top - p.y))
            window.orderFrontRegardless()
            window.contentView?.display()
            try? await Task.sleep(for: .milliseconds(400))
            guard let cover = covered(window) else { return nil }
            print("check windows: at \(Int(p.x)),\(Int(p.y)) \(cover); trying the next place")
            last = cover
        }
        return last
    }

    /// The corners to try for a window of `size` on the main screen: the right top, the left
    /// bottom, the right bottom and the left top, clear of the menu bar.
    static func corners(for size: CGSize) -> [CGPoint] {
        guard let screen = NSScreen.screens.first else { return [] }
        let f = screen.frame, v = screen.visibleFrame
        let topY = f.maxY - v.maxY + 20, bottomY = f.maxY - v.minY - size.height - 10
        let left = v.minX + 20, right = v.maxX - size.width - 10
        return [CGPoint(x: right, y: topY), CGPoint(x: left, y: bottomY), CGPoint(x: right, y: bottomY), CGPoint(x: left, y: topY)]
    }

    /// What covers `window` on the screen, or nil when the screen shows the window as it draws
    /// itself: the part of it that differs and the other windows over that part.
    static func covered(_ window: NSWindow) -> String? {
        guard let top = NSScreen.screens.first?.frame.maxY else { return nil }
        let f = window.frame
        let frame = CGRect(x: f.minX, y: top - f.maxY, width: f.width, height: f.height)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("t3notch-cover-\(getpid())")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let own = dir.appendingPathComponent("window.png"), screen = dir.appendingPathComponent("screen.png")
        capture(["-x", "-o", "-l\(window.windowNumber)", own.path])
        capture(["-x", "-R\(Int(frame.minX)),\(Int(frame.minY)),\(Int(frame.width)),\(Int(frame.height))", screen.path])
        guard let a = pixels(own), let b = pixels(screen), a.width == b.width, a.height == b.height else { return nil }
        // Pixels that differ: a box around them, in points.
        var x0 = Int.max, y0 = Int.max, x1 = -1, y1 = -1, n = 0
        for y in 0..<a.height {
            for x in 0..<a.width {
                let i = (y * a.width + x) * 4
                if (0..<3).contains(where: { abs(Int(a.data[i + $0]) - Int(b.data[i + $0])) > 48 }) {
                    n += 1
                    x0 = min(x0, x); y0 = min(y0, y); x1 = max(x1, x); y1 = max(y1, y)
                }
            }
        }
        // A few pixels differ at the corners and edges (rounding, the shadow): not a cover.
        guard n > a.width * a.height / 200 else { return nil }
        let s = CGFloat(a.width) / frame.width
        let part = CGRect(x: frame.minX + CGFloat(x0) / s, y: frame.minY + CGFloat(y0) / s,
                          width: CGFloat(x1 - x0 + 1) / s, height: CGFloat(y1 - y0 + 1) / s)
        let above = (CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow], CGWindowID(window.windowNumber)) as? [[String: Any]] ?? [])
            .filter { ($0[kCGWindowOwnerPID as String] as? pid_t) != getpid() }
            .compactMap { w -> String? in
                guard let r = (w[kCGWindowBounds as String] as? [String: CGFloat]).flatMap({ CGRect(dictionaryRepresentation: $0 as CFDictionary) }),
                      r.intersects(part) else { return nil }
                return (w[kCGWindowOwnerName as String] as? String ?? "?")
            }
        let names = Array(NSOrderedSet(array: above)).compactMap { $0 as? String }
        return "\(SelectLookCheck.box(part)) differs from the window's own picture, under \(names.isEmpty ? "an unknown window" : names.joined(separator: ", "))"
    }

    private static func capture(_ args: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = args
        try? p.run()
        p.waitUntilExit()
    }

    private static func pixels(_ url: URL) -> (data: [UInt8], width: Int, height: Int)? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let w = img.width, h = img.height
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let ok = data.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok ? (data, w, h) : nil
    }
}
