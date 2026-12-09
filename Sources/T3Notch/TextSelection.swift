import AppKit
import SwiftUI

/// How the overlay draws words dragged over: as a macOS text selection, not as a box. Only a
/// drag over text and the pick it gives (`ClipState.textLines`) are drawn so. Hover and a click
/// keep the outline, also on text: a unit that wraps line by line, anything else as one box.
///
/// - The fragments follow the lines: one rectangle per line, as tall as the line, and lines
///   next to each other meet with no gap and no overlap, as a native selection does.
/// - Selected (a drag over words, or the pick after the click): the system's selection color
///   (`NSColor.selectedTextBackgroundColor`, which follows the accent color) behind the glyphs.
///   The overlay can not draw under another app's text, so it draws the frozen picture of the
///   fragments again over the color: darken on a light page (the paper takes the color, dark
///   text stays dark) and lighten on a dark page (the dark paper takes the dark color, light
///   text stays light).
/// - Not selected: the same color as a thin tint over the text, quieter.
enum TextSelection {
    /// The fragments as a selection draws them: rows of lines, each row as tall as its tallest
    /// fragment, lines next to each other joined halfway between them, and the outer edges
    /// given a little room above and below the glyphs.
    static func fragments(_ rects: [CGRect]) -> [CGRect] {
        let boxes = rects.filter { !$0.isNull && $0.width > 0 && $0.height > 0 }
            .sorted { abs($0.midY - $1.midY) < min($0.height, $1.height) / 2 ? $0.minX < $1.minX : $0.midY < $1.midY }
        guard !boxes.isEmpty else { return [] }
        // Rows: the fragments on one line of text.
        var rows: [[CGRect]] = []
        for b in boxes {
            if let last = rows.last?.last, abs(last.midY - b.midY) < min(last.height, b.height) / 2 {
                rows[rows.count - 1].append(b)
            } else {
                rows.append([b])
            }
        }
        var tops = rows.map { $0.map(\.minY).min()! }, bottoms = rows.map { $0.map(\.maxY).max()! }
        let heights = zip(tops, bottoms).map { $1 - $0 }
        func room(_ h: CGFloat) -> CGFloat { min(4, max(1, (h * 0.2).rounded())) }
        var joinedBelow = [Bool](repeating: false, count: rows.count)
        for k in rows.indices.dropLast() {
            let h = min(heights[k], heights[k + 1]), gap = tops[k + 1] - bottoms[k]
            // The next line of the same text: close below, not far apart.
            guard gap <= 0.9 * h, gap > -h else { continue }
            let mid = ((bottoms[k] + tops[k + 1]) / 2).rounded()
            bottoms[k] = mid
            tops[k + 1] = mid
            joinedBelow[k] = true
        }
        var out: [CGRect] = []
        for k in rows.indices {
            let top = k > 0 && joinedBelow[k - 1] ? tops[k] : tops[k] - room(heights[k])
            let bottom = joinedBelow[k] ? bottoms[k] : bottoms[k] + room(heights[k])
            for b in rows[k] {
                out.append(CGRect(x: b.minX.rounded(.down), y: top, width: (b.maxX.rounded(.up) - b.minX.rounded(.down)), height: bottom - top))
            }
        }
        return out
    }

    /// Whether the page behind the fragments is dark: the mean brightness of the frozen
    /// picture there, which is mostly the paper (text covers little of it).
    static func isDark(_ rects: [CGRect], image: CGImage, screen: CGRect) -> Bool? {
        let u = rects.reduce(CGRect.null) { $0.union($1) }
        guard !u.isNull else { return nil }
        let scale = CGFloat(image.width) / screen.width
        let r = CGRect(x: (u.minX - screen.minX) * scale, y: (u.minY - screen.minY) * scale,
                       width: u.width * scale, height: u.height * scale).integral
            .intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard r.width >= 1, r.height >= 1, let part = image.cropping(to: r) else { return nil }
        let w = 48, h = 12
        var px = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .low
        ctx.draw(part, in: CGRect(x: 0, y: 0, width: w, height: h))
        var sum = 0
        for i in stride(from: 0, to: px.count, by: 4) { sum += 299 * Int(px[i]) + 587 * Int(px[i + 1]) + 114 * Int(px[i + 2]) }
        return Double(sum) / Double(w * h * 1000) < 128
    }

    /// The system's text selection color as a light or a dark page shows it.
    static func color(dark: Bool) -> Color {
        var c = NSColor.selectedTextBackgroundColor
        NSAppearance(named: dark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
            c = NSColor.selectedTextBackgroundColor.usingColorSpace(.sRGB) ?? c
        }
        return Color(nsColor: c)
    }
}

/// The fragments as one shape: rows meet with no seam and nothing is tinted twice. It has no
/// animatable data, so a selection that grows by a word changes at once.
struct TextFragmentsShape: Shape {
    let rects: [CGRect]
    func path(in _: CGRect) -> Path {
        var p = Path()
        p.addRects(rects)
        return p
    }
}

/// A text pick on one screen's overlay, in the screen's local points.
struct TextSelectionView: View {
    /// Already laid out (`TextSelection.fragments`), local to the screen.
    let fragments: [CGRect]
    /// The frozen picture of this screen, if screen recording is on.
    let image: CGImage?
    let screenSize: CGSize
    /// Selected (a drag or the pick after the click), else hover.
    let selected: Bool
    let dark: Bool

    var body: some View {
        let shape = TextFragmentsShape(rects: fragments)
        let color = TextSelection.color(dark: dark)
        Group {
            if selected, let image {
                ZStack(alignment: .topLeading) {
                    Rectangle().fill(color)
                    Image(decorative: image, scale: CGFloat(image.width) / screenSize.width)
                        .resizable()
                        .frame(width: screenSize.width, height: screenSize.height)
                        .blendMode(dark ? .lighten : .darken)
                }
                .frame(width: screenSize.width, height: screenSize.height, alignment: .topLeading)
                .compositingGroup()
                .mask(shape)
            } else {
                shape.fill(color.opacity(selected ? 0.6 : dark ? 0.5 : 0.38))
            }
        }
        .frame(width: screenSize.width, height: screenSize.height, alignment: .topLeading)
        .allowsHitTesting(false)
        .transaction { $0.animation = nil }
    }
}
