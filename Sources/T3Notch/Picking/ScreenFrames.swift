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

    /// Every window's frame now, by window number: normal windows and the ones above them (the
    /// menu bar, status items, the Dock, panels), which can be picked too.
    static func windowFrames() -> [CGWindowID: CGRect] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return [:] }
        var out: [CGWindowID: CGRect] = [:]
        for w in list where (w[kCGWindowLayer as String] as? Int ?? -1) >= 0 {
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

    /// One frame per screen, without the overlays (`OwnOverlays`), and without the island
    /// unless `island`. Every other window of T3 Notch, such as the status dot, is in it.
    /// `ahead` is content asked for earlier; it must list every overlay, or it is asked for
    /// again. If an overlay is still missing, all of T3 Notch but the island is left out, so an
    /// overlay is never in a picture. An image is nil when its screen could not be captured.
    @MainActor
    static func screens(_ ahead: Content?, island: Bool = false) async -> [FrozenScreen] {
        let me = ProcessInfo.processInfo.processIdentifier
        let overlays = OwnOverlays.ids
        func listsOverlays(_ c: Content?) -> Bool {
            guard let c else { return false }
            return overlays.isSubset(of: Set(c.value.windows.map(\.windowID)))
        }
        var found = ahead
        if !listsOverlays(found) { found = await content() }
        guard let content = found?.value else { return [] }
        let islandID = IslandWindow.current?.id
        let filterFor: (SCDisplay) -> SCContentFilter
        if listsOverlays(found) {
            let left = content.windows.filter { overlays.contains($0.windowID) || (!island && $0.windowID == islandID) }
            filterFor = { SCContentFilter(display: $0, excludingWindows: left) }
        } else {
            let mine = content.applications.filter { $0.processID == me }
            let kept = island ? content.windows.filter { $0.windowID == islandID } : []
            filterFor = { SCContentFilter(display: $0, excludingApplications: mine, exceptingWindows: kept) }
        }
        var out: [FrozenScreen] = []
        for screen in NSScreen.screens {
            let rect = ScreenSpace.rect(of: screen)
            var image: CGImage?
            if let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
               let display = content.displays.first(where: { $0.displayID == id }) {
                let filter = filterFor(display)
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

/// The windows that select and clip mode draw over the screen (their overlays). The picker
/// never picks them and leaves them out of every picture; every other window of T3 Notch (the
/// status dot, the settings window) is picked and pictured as any app's. Set on the main
/// thread, read on the probe's queue.
enum OwnOverlays {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var value: Set<CGWindowID> = []

    static var ids: Set<CGWindowID> {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }
}

/// T3 Notch's windows that take the pointer now, overlays left out. A clear window that takes
/// the pointer (the status dot's hit area) is what a click there reaches; a window that lets
/// clicks through (the dot's drawing, larger than the dot) is not. Set on the main thread
/// before each probe, read on the probe's queue, so the picker never has to ask its own app
/// through Accessibility (its main thread may be too busy to answer in time).
enum OwnPointerWindows {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var value: Set<CGWindowID> = []

    static var ids: Set<CGWindowID> {
        lock.lock(); defer { lock.unlock() }; return value
    }

    @MainActor static func update() {
        let now = Set(NSApp.windows.filter { $0.isVisible && !$0.ignoresMouseEvents && $0.alphaValue > 0 }
            .map { CGWindowID($0.windowNumber) })
        lock.lock(); value = now; lock.unlock()
    }
}

extension CGRect {
    /// True when the two frames look the same on screen (less than 2pt apart on each side).
    func isSame(as o: CGRect) -> Bool {
        abs(minX - o.minX) < 2 && abs(minY - o.minY) < 2 && abs(width - o.width) < 2 && abs(height - o.height) < 2
    }
}
