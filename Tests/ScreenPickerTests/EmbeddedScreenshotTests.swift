import Foundation
import ImageIO
import Testing
@testable import T3Notch

/// Replay the Mac adapter as well as the shared pixel picker. The browser only
/// sees one bitmap, even when a screenshot shows several controls.
@Test func embeddedScreenshot() throws {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../scripts/component-eval/cases/settings-phone-light.png")
    let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    let bounds = CGRect(x: -500, y: 100, width: 390, height: 844)
    let picker = ImageSource()
    picker.waitsForText = true
    picker.use([FrozenScreen(rect: bounds, image: image)])
    let point = CGPoint(x: -172, y: 305)
    let expected = CGRect(x: -194, y: 283, width: 44, height: 44)
    var native = ElementChain()
    native.pid = 1
    native.window = bounds
    native.webArea = bounds
    native.frames = [bounds]
    native.elements = [nil]
    native.roles = ["AXImage"]
    native.preferred = 0
    native.axHit = true

    func page(_ tag: String, size: Double = 390) throws -> ElementChain {
        let node: [String: Any] = ["id": 7, "tag": tag, "x": 0.0, "y": 0.0, "w": size, "h": 844.0]
        let hit: [String: Any] = ["client": 1, "tab": 2, "nodes": [node], "preferred": 0, "innerWidth": 390.0]
        return native.merging(try #require(BrowserBridge.chain(hit, area: bounds)))
    }

    for chain in [native, try page("img"), try page("canvas")] {
        let result = picker.refine(chain, at: point)
        let i = try #require(result.preferred)
        #expect(result.isPicture(at: i))
        #expect(result.frames[i].isSame(as: expected))
        #expect(result.frames.contains(bounds))
        if let original = chain.dom(at: 0) {
            #expect(result.dom(at: i) == nil)
            #expect(result.dom.contains(original))
        }
    }
    let button = try page("button")
    #expect(picker.refine(button, at: point).frames == button.frames)
    let icon = try page("img", size: 100)
    #expect(picker.refine(icon, at: CGPoint(x: -450, y: 300)).frames == icon.frames)
}
