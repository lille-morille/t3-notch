import AppKit
import ScreenCaptureKit

// Screen space and screen pictures for the picker. Rects are global and top-left-origin
// (CoreGraphics and Accessibility space) throughout.

/// One screen's picture, taken at one moment. `image` is nil when the screen could not be
/// captured.
struct FrozenScreen {
    let rect: CGRect
    let image: CGImage?
}

/// Conversions between AppKit's screen space and the global top-left space the picker uses.
enum ScreenSpace {
    /// A screen's frame in global top-left-origin points.
    static func rect(of screen: NSScreen) -> CGRect {
        let primaryMaxY = NSScreen.screens.first?.frame.maxY ?? 0
        return CGRect(x: screen.frame.minX, y: primaryMaxY - screen.frame.maxY,
                      width: screen.frame.width, height: screen.frame.height)
    }

    /// Every screen's frame.
    static var screens: [CGRect] { NSScreen.screens.map(rect(of:)) }

    /// The pointer now.
    static func mouse() -> CGPoint {
        let p = NSEvent.mouseLocation
        let primaryMaxY = NSScreen.screens.first?.frame.maxY ?? 0
        return CGPoint(x: p.x, y: primaryMaxY - p.y)
    }

    /// Every normal window's frame now, by window number.
    static func windowFrames() -> [CGWindowID: CGRect] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return [:] }
        var out: [CGWindowID: CGRect] = [:]
        for w in list where (w[kCGWindowLayer as String] as? Int) == 0 {
            guard let n = w[kCGWindowNumber as String] as? NSNumber,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  let r = CGRect(dictionaryRepresentation: b as CFDictionary) else { continue }
            out[CGWindowID(n.uint32Value)] = r
        }
        return out
    }
}

/// Captures the screens without T3 Notch's own windows, so the overlay that shows while you
/// select is not in the picture.
enum ScreenCapture {
    struct Content: @unchecked Sendable {
        let value: SCShareableContent
    }

    /// What is on screen now. Slow enough (tens of milliseconds) to ask for ahead of time.
    static func content() async -> Content? {
        (try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)).map(Content.init)
    }

    /// One frame per screen. `ahead` is content asked for earlier; it must list T3 Notch,
    /// or it is asked for again. An image is nil when its screen could not be captured.
    @MainActor
    static func screens(_ ahead: Content?, island: Bool = false) async -> [FrozenScreen] {
        let me = ProcessInfo.processInfo.processIdentifier
        var found = ahead
        if found?.value.applications.contains(where: { $0.processID == me }) != true { found = await content() }
        guard let content = found?.value else { return [] }
        let mine = content.applications.filter { $0.processID == me }
        // The island itself is picked: it is in the picture. The overlays of select mode are not.
        let kept = island ? IslandWindow.current.map { own in content.windows.filter { $0.windowID == own.id } } ?? [] : []
        var out: [FrozenScreen] = []
        for screen in NSScreen.screens {
            let rect = ScreenSpace.rect(of: screen)
            var image: CGImage?
            if let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
               let display = content.displays.first(where: { $0.displayID == id }) {
                let filter = SCContentFilter(display: display, excludingApplications: mine, exceptingWindows: kept)
                let config = SCStreamConfiguration()
                let scale = CGFloat(filter.pointPixelScale)
                config.width = Int(rect.width * scale)
                config.height = Int(rect.height * scale)
                config.showsCursor = false
                image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            }
            out.append(.init(rect: rect, image: image))
        }
        return out
    }

    /// Every screen as it is now, with whatever is on it (clip mode's picture).
    static func everything() async -> [FrozenScreen] {
        var shots: [FrozenScreen] = []
        for rect in await MainActor.run(body: { ScreenSpace.screens }) {
            shots.append(.init(rect: rect, image: try? await SCScreenshotManager.captureImage(in: rect)))
        }
        return shots
    }
}

/// Where the open island is on the screen, so select mode can pick the island itself. Set on
/// the main thread, read on the probe's queue.
enum IslandWindow {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var value: (id: CGWindowID, rect: CGRect)?

    /// The island's window and its visible rectangle (top-left origin), or nil while it is closed.
    static var current: (id: CGWindowID, rect: CGRect)? {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }
}

extension CGRect {
    /// True when the two frames look the same on screen (less than 2pt apart on each side).
    func isSame(as o: CGRect) -> Bool {
        abs(minX - o.minX) < 2 && abs(minY - o.minY) < 2 && abs(width - o.width) < 2 && abs(height - o.height) < 2
    }
}
