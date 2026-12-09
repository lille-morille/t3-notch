import AppKit
import ApplicationServices

/// Parts of the screen's picture under the point, for what the element tree does not show: a
/// canvas, a video, a page whose tree is off, text in an image, an app with no tree. It runs
/// last and adds levels only inside a coarse pick: no element, an element of 150x100 pt or more,
/// or an image or unknown element. It never replaces an element or a page element.
///
/// A part is the box of the edges near the point, where edges up to 1, 2, 3, 4, 6 or 9 pt
/// apart count as one part (a glyph, a word, a line, a block), or the flat area of one color
/// around the point (a button's or a card's background). Scored on 322 Accessibility boxes in
/// seven apps on fry: 51% found at the first level picked (overlap of at least half), 72%
/// within its levels, 1.3 ms a pick (median), 5 to 15 ms a screen once. Vision's subject,
/// saliency and rectangle requests found 0 to 12%; see the picker notes in AGENTS.md.
final class ImageSource: ChainSource, @unchecked Sendable {
    /// One screen's picture at one pixel per point: colors and where the color steps.
    private struct EdgeMap {
        let rect: CGRect
        let w: Int
        let h: Int
        let rgb: [UInt8]
        let edge: [Bool]
    }

    private var screens: [FrozenScreen] = []
    private var maps: [Int: EdgeMap] = [:]
    /// A visit mark per pixel, so a search needs no set. Sized for the largest screen.
    private var seen: [UInt32] = []
    private var mark: UInt32 = 0

    /// The pictures to cut parts from (taken when picking began).
    func use(_ screens: [FrozenScreen]) {
        self.screens = screens
        maps = [:]
    }

    func refine(_ chain: ElementChain, at p: CGPoint) -> ElementChain {
        guard chain.pid != 0, !chain.frames.isEmpty, !chain.dom.contains(where: { $0 != nil }) else { return chain }
        let outer = chain.frames[0]
        guard isCoarse(chain) else { return chain }
        guard let map = map(at: p) else { return chain }
        let local = CGPoint(x: p.x - map.rect.minX, y: p.y - map.rect.minY)
        let parts = self.parts(in: map, at: local)
            .map { $0.offsetBy(dx: map.rect.minX, dy: map.rect.minY) }
            .filter { outer.insetBy(dx: -1, dy: -1).contains($0) && area($0) < area(outer) * 0.6 }
        guard !parts.isEmpty else { return chain }
        var r = chain
        let n = chain.frames.count
        r.frames = parts + chain.frames
        r.elements = parts.map { _ in nil } + chain.elements
        r.labels = parts.map { _ in "Area" } + (chain.labels.count == n ? chain.labels : chain.frames.map { _ in nil })
        r.dom = parts.map { _ in nil } + (0..<n).map { chain.dom(at: $0) }
        r.fromPicture = parts.map { _ in true } + chain.frames.map { _ in false }
        // The first part with both sides at least 14 pt: about a control or a line of text.
        r.preferred = parts.firstIndex { min($0.width, $0.height) >= 14 } ?? parts.count - 1
        return r
    }

    /// The pick stops at something the picture can split: no element, a large one, or an
    /// image or unknown element.
    private func isCoarse(_ chain: ElementChain) -> Bool {
        guard chain.axHit, let element = chain.elements.first ?? nil else { return true }
        let f = chain.frames[0]
        if f.width * f.height >= 150 * 100 { return true }
        nonisolated(unsafe) var role: CFTypeRef?
        OwnAccessibility.run(pid: chain.pid) { _ = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role) }
        return ["AXImage", "AXUnknown", "AXLayoutArea"].contains(role as? String ?? "")
    }

    // MARK: The picture

    private func map(at p: CGPoint) -> EdgeMap? {
        guard let i = screens.firstIndex(where: { $0.rect.contains(p) }) else { return nil }
        if let known = maps[i] { return known }
        guard let image = screens[i].image, let made = Self.edgeMap(image, rect: screens[i].rect) else { return nil }
        maps[i] = made
        if seen.count < made.w * made.h { seen = [UInt32](repeating: 0, count: made.w * made.h); mark = 0 }
        return made
    }

    /// The picture at one pixel per point, and where any color channel steps by more than 18
    /// to the next pixel right or below.
    private static func edgeMap(_ image: CGImage, rect: CGRect) -> EdgeMap? {
        let w = Int(rect.width), h = Int(rect.height)
        guard w > 2, h > 2 else { return nil }
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let drawn = px.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        var edge = [Bool](repeating: false, count: w * h)
        px.withUnsafeBufferPointer { c in
            for y in 0..<(h - 1) {
                for x in 0..<(w - 1) {
                    let i = (y * w + x) * 4, right = i + 4, below = i + w * 4
                    var step = 0
                    for k in 0..<3 {
                        let v = Int(c[i + k])
                        step = max(step, abs(v - Int(c[right + k])), abs(v - Int(c[below + k])))
                    }
                    if step > 18 { edge[y * w + x] = true }
                }
            }
        }
        return EdgeMap(rect: rect, w: w, h: h, rgb: px, edge: edge)
    }

    // MARK: Parts

    /// The parts at `p` (screen-local points), smallest first, without repeats.
    private func parts(in m: EdgeMap, at p: CGPoint) -> [CGRect] {
        let x = Int(p.x), y = Int(p.y)
        guard x >= 0, y >= 0, x < m.w, y < m.h else { return [] }
        let limit = (x0: max(0, x - 300), y0: max(0, y - 150), x1: min(m.w - 1, x + 300), y1: min(m.h - 1, y + 150))
        var found: [CGRect] = []
        for reach in [1, 2, 3, 4, 6, 9] {
            if let r = component(m, x, y, reach: reach, limit: limit) { found.append(r) }
        }
        let flat = flood(m, x, y, limit: limit)
        // A flat area as large as the search is the background, not a part.
        if flat.width < CGFloat(limit.x1 - limit.x0), flat.height < CGFloat(limit.y1 - limit.y0) { found.append(flat) }
        var out: [CGRect] = []
        for r in found.sorted(by: { area($0) < area($1) })
        where min(r.width, r.height) >= 4 && !out.contains(where: { $0.isSame(as: r) }) {
            out.append(r)
        }
        return out
    }

    private func nextMark() -> UInt32 {
        mark &+= 1
        if mark == 0 { for i in seen.indices { seen[i] = 0 }; mark = 1 }
        return mark
    }

    /// The box of the edge pixels joined to the one nearest `(x, y)` (within 4 pt), where edge
    /// pixels up to `reach` apart are joined.
    private func component(_ m: EdgeMap, _ x: Int, _ y: Int, reach: Int,
                           limit: (x0: Int, y0: Int, x1: Int, y1: Int)) -> CGRect? {
        var start: Int?
        search: for r in 0...4 {
            for dy in -r...r {
                for dx in -r...r {
                    let sx = x + dx, sy = y + dy
                    if sx >= limit.x0, sy >= limit.y0, sx <= limit.x1, sy <= limit.y1, m.edge[sy * m.w + sx] {
                        start = sy * m.w + sx
                        break search
                    }
                }
            }
        }
        guard let s = start else { return nil }
        let stamp = nextMark()
        seen[s] = stamp
        var stack = [s]
        var x0 = s % m.w, x1 = x0, y0 = s / m.w, y1 = y0
        var visited = 0
        while let c = stack.popLast(), visited < 60_000 {
            visited += 1
            let cx = c % m.w, cy = c / m.w
            x0 = min(x0, cx); x1 = max(x1, cx); y0 = min(y0, cy); y1 = max(y1, cy)
            for ny in max(limit.y0, cy - reach)...min(limit.y1, cy + reach) {
                for nx in max(limit.x0, cx - reach)...min(limit.x1, cx + reach) {
                    let n = ny * m.w + nx
                    if m.edge[n], seen[n] != stamp {
                        seen[n] = stamp
                        stack.append(n)
                    }
                }
            }
        }
        return CGRect(x: x0, y: y0, width: x1 - x0 + 1, height: y1 - y0 + 1)
    }

    /// The box of the area of about the same color as `(x, y)`.
    private func flood(_ m: EdgeMap, _ x: Int, _ y: Int, limit: (x0: Int, y0: Int, x1: Int, y1: Int)) -> CGRect {
        let s = y * m.w + x
        let r0 = Int(m.rgb[s * 4]), g0 = Int(m.rgb[s * 4 + 1]), b0 = Int(m.rgb[s * 4 + 2])
        let stamp = nextMark()
        seen[s] = stamp
        var stack = [s]
        var x0 = x, x1 = x, y0 = y, y1 = y
        var visited = 0
        while let c = stack.popLast(), visited < 150_000 {
            visited += 1
            let cx = c % m.w, cy = c / m.w
            x0 = min(x0, cx); x1 = max(x1, cx); y0 = min(y0, cy); y1 = max(y1, cy)
            for (nx, ny) in [(cx + 1, cy), (cx - 1, cy), (cx, cy + 1), (cx, cy - 1)]
            where nx >= limit.x0 && ny >= limit.y0 && nx <= limit.x1 && ny <= limit.y1 {
                let n = ny * m.w + nx
                guard seen[n] != stamp else { continue }
                let j = n * 4
                if abs(Int(m.rgb[j]) - r0) + abs(Int(m.rgb[j + 1]) - g0) + abs(Int(m.rgb[j + 2]) - b0) <= 12 {
                    seen[n] = stamp
                    stack.append(n)
                }
            }
        }
        return CGRect(x: x0, y: y0, width: x1 - x0 + 1, height: y1 - y0 + 1)
    }

    private func area(_ r: CGRect) -> CGFloat { r.isNull ? 0 : r.width * r.height }
}
