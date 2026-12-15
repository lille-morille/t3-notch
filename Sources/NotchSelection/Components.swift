import CoreGraphics

extension ScreenshotSelection {
    /// Find closed outlines independently of the ink inside them. An icon,
    /// its button and the surrounding card can be three separate contours.
    /// Work at one pixel per point to keep the thresholds independent of DPR.
    static func components(in map: EdgeMap, edges: [Bool]) -> [CGRect] {
        let w = map.w, h = map.h
        var remaining = edges
        var result: [CGRect] = []
        var pixels: [Int] = []
        for seed in remaining.indices where remaining[seed] {
            pixels.removeAll(keepingCapacity: true)
            pixels.append(seed)
            remaining[seed] = false
            let top = seed / w
            var left = seed % w, right = left, bottom = top
            var i = 0
            while i < pixels.count {
                let index = pixels[i]
                i += 1
                let x = index % w, y = index / w
                left = min(left, x)
                right = max(right, x)
                bottom = max(bottom, y)
                for row in max(0, y - 1)...min(h - 1, y + 1) {
                    for col in max(0, x - 1)...min(w - 1, x + 1) {
                        let next = row * w + col
                        if remaining[next] {
                            remaining[next] = false
                            pixels.append(next)
                        }
                    }
                }
            }
            let width = right - left, height = bottom - top
            guard min(width, height) >= 18, width * height < w * h * 9 / 10,
                  pixels.count >= (width + height) * 3 / 2,
                  pixels.count <= (width + height) * 10 else { continue }

            // Reject L shapes, dividers, text and textured regions. A rounded
            // control still has a boundary near the middle of all four sides.
            let inset = max(2, min(width, height) / 10)
            let round = abs(width - height) <= 3
            let radius = min(width, height) / 2
            var sides = 0, inner = 0
            for index in pixels {
                let x = index % w - left, y = index / w - top
                let dx = min(x, width - x), dy = min(y, height - y)
                if dx > inset && dy > inset {
                    let u = x - width / 2, v = y - height / 2
                    if !round || u * u + v * v < (radius - inset) * (radius - inset) { inner += 1 }
                }
                if dx >= width / 3 && dy <= inset { sides |= y < height / 2 ? 1 : 2 }
                if dy >= height / 3 && dx <= inset { sides |= x < width / 2 ? 4 : 8 }
            }
            guard sides == 15, inner * 5 < pixels.count else { continue }
            result.append(CGRect(x: left + 1, y: top + 1, width: width, height: height)
                .offsetBy(dx: map.rect.minX, dy: map.rect.minY))
        }
        return result.sorted { SelectGeometry.area($0) < SelectGeometry.area($1) }
    }
}
