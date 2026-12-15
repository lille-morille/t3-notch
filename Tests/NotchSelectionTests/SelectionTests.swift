import Foundation
import ImageIO
import Testing
import NotchSelection

private struct Page: Decodable {
    struct Probe: Decodable {
        let id: String
        let x, y: CGFloat
        let expected, parent: [CGFloat]
    }
    let width, height, scale: Int
    let points: [Probe]
}

private func rect(_ a: [CGFloat]) -> CGRect {
    CGRect(x: a[0], y: a[1], width: a[2], height: a[3])
}

@Test func extensionReference() throws {
    let cases = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../scripts/component-eval/cases")
    for site in ["settings", "checkout", "inbox"] {
        for device in ["desktop", "phone"] {
            var first = 0, reachable = 0, parents = 0, steps = 0, total = 0
            for theme in ["light", "dark"] {
                let url = cases.appendingPathComponent("\(site)-\(device)-\(theme)")
                let page = try JSONDecoder().decode(Page.self, from: Data(contentsOf: url.appendingPathExtension("json")))
                let source = try #require(CGImageSourceCreateWithURL(url.appendingPathExtension("png") as CFURL, nil))
                let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
                #expect(image.width == page.width * page.scale && image.height == page.height * page.scale)
                let bounds = CGRect(x: 0, y: 0, width: page.width, height: page.height)
                let picker = try #require(ScreenshotSelection(image: image, bounds: bounds))
                #expect(page.points.count == (site == "settings" ? 10 : 6))
                for point in page.points {
                    let p = CGPoint(x: point.x, y: point.y)
                    let result = picker.pick(at: p)
                    let levels = result?.levels ?? []
                    let best = result?.preferred ?? 0
                    let hits = levels.indices.filter { SelectGeometry.iou(levels[$0].frame, rect(point.expected)) >= 0.7 }
                    if hits.contains(best) { first += 1 }
                    else { print("miss", site, device, theme, point.id, result?.selected.frame ?? .null) }
                    if let distance = hits.map({ abs($0 - best) }).min() { reachable += 1; steps += distance }
                    if levels.contains(where: { SelectGeometry.iou($0.frame, rect(point.parent)) >= 0.7 }) { parents += 1 }
                    total += 1
                }
            }
            print("\(site) \(device): first \(first)/\(total), reachable \(reachable), extra steps \(steps), parent \(parents)")
            #expect(first == total)
            #expect(parents == total)
        }
    }
}

@Test func blankSpaceAndSecondaryDisplay() throws {
    let bounds = CGRect(x: -400, y: 100, width: 400, height: 300)
    let context = try #require(CGContext(data: nil, width: 400, height: 300, bitsPerComponent: 8,
                                         bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    context.setFillColor(gray: 1, alpha: 1)
    context.fill(CGRect(origin: .zero, size: bounds.size))
    let blank = try #require(context.makeImage())
    #expect(ScreenshotSelection(image: blank, bounds: .zero) == nil)
    let empty = try #require(ScreenshotSelection(image: blank, bounds: bounds))
    let point = CGPoint(x: -200, y: 250)
    #expect(empty.pick(at: point) == nil)
    context.setFillColor(gray: 0.2, alpha: 1)
    context.fill(CGRect(x: 100, y: 130, width: 200, height: 40))
    let image = try #require(context.makeImage())
    let picker = try #require(ScreenshotSelection(image: image, bounds: bounds))
    #expect(picker.pick(at: CGPoint(x: 200, y: 150)) == nil)
    let hit = try #require(picker.pick(at: point))
    #expect(hit.selected.kind == .control)
    #expect(hit.selected.frame == CGRect(x: -300, y: 230, width: 200, height: 40))
}
