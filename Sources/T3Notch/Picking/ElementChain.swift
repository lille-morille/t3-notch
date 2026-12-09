import AppKit
import ApplicationServices

// The picker's inside: what the sources find under a point, and the one shape they share.
// Nothing outside `Picking/` uses these types; callers read `Pick` from `ScreenPicker`.

/// What is under a point: the window and the element chain, smallest first.
struct ElementChain: @unchecked Sendable {
    var pid: pid_t = 0
    var windowID: CGWindowID?
    var window: CGRect = .null
    /// Frames, smallest first; the window is last.
    var frames: [CGRect] = []
    /// The element behind each frame (nil for the window entry added at the end).
    var elements: [AXUIElement?] = []
    /// A "role · name" label per frame.
    var labels: [String?] = []
    /// The Accessibility role per frame (nil for the window entry and for picture parts), so
    /// a source can judge the chain without asking the app again (and an eval case can replay it).
    var roles: [String?] = []
    /// The index of the frame you most likely mean (see `AXSource.preferredIndex`).
    var preferred: Int?
    /// The page element behind each frame, when the browser extension answered (else empty
    /// or nil entries). Page elements come first, then the accessibility chain from the web
    /// area up.
    var dom: [DOMNode?] = []
    /// The page's web area (its viewport) in global points, when the chain has one.
    var webArea: CGRect = .null
    /// The web area's element and the page URL, found while building the chain.
    var webAreaElement: AXUIElement?
    /// Frames of ancestors above the 14 levels of `frames`, for the browser extension only.
    var outerFrames: [CGRect] = []
    /// The page's host, when the browser extension found the page without the web area.
    var pageHost: String?
    /// The accessibility hit test found an element (the chain is more than the window).
    var axHit = false
    /// The app was asked to build its element tree just now (see `AXSource`), so the chain may
    /// be coarse: ask again in a moment.
    var treeBuilding = false
    /// Which frames are parts of the picture (`ImageSource`), not elements.
    var fromPicture: [Bool] = []
    /// The text of each frame that was read from the picture (nil elsewhere).
    var texts: [String?] = []
    /// A frame that wraps over lines (a link, a mention): one box per line (nil elsewhere).
    var parts: [[CGRect]?] = []
    /// A frame that is text (a word, a line, a paragraph, a link): its line fragments, one box
    /// per line of text, for the overlay to draw as a text selection. Nil for a frame that is
    /// not text. Only the drawing uses it; what is picked is the frame or its `parts`.
    var lines: [[CGRect]?] = []
    /// The picture's text was read only roughly so far (the whole screen's pass is still on
    /// its way): ask again in a moment for the finer pick.
    var textPending = false

    /// The line boxes of the frame at `i`, when it wraps.
    func parts(at i: Int) -> [CGRect]? { parts.indices.contains(i) ? parts[i] : nil }

    /// The text line fragments of the frame at `i`, when it is text.
    func lines(at i: Int) -> [CGRect]? { lines.indices.contains(i) ? lines[i] : nil }

    /// The text read from the picture at `i`, if any.
    func text(at i: Int) -> String? { texts.indices.contains(i) ? texts[i] : nil }

    /// Whether the frame at `i` is a part of the picture.
    func isPicture(at i: Int) -> Bool { fromPicture.indices.contains(i) && fromPicture[i] }

    /// The page element behind a frame index, if any.
    func dom(at i: Int) -> DOMNode? { dom.indices.contains(i) ? dom[i] : nil }

    /// The Accessibility role behind a frame index, if known.
    func role(at i: Int) -> String? { roles.indices.contains(i) ? roles[i] : nil }

    /// This chain with the page part replaced by `page`, which the extension found.
    func merging(_ page: BrowserBridge.Chain) -> ElementChain {
        var r = self
        // Keep the accessibility chain from the web area outwards; drop what was inside it.
        let tail = frames.indices.filter { dom(at: $0) == nil && frames[$0].contains(webArea.insetBy(dx: 2, dy: 2)) }
        let start = tail.first ?? frames.count
        r.frames = page.frames + frames[start...]
        r.elements = page.frames.map { _ in nil } + elements[start...]
        r.labels = page.labels.map { Optional($0) } + (labels.count == frames.count ? Array(labels[start...]) : frames[start...].map { _ in nil })
        r.dom = page.nodes.map { Optional($0) } + frames[start...].map { _ in nil }
        r.roles = page.frames.map { _ in nil } + (roles.count == frames.count ? Array(roles[start...]) : frames[start...].map { _ in nil })
        r.preferred = page.preferred ?? 0
        r.fromPicture = []
        r.texts = []
        r.parts = []
        r.lines = []
        return r
    }
}

/// One way of finding what is under a point. Each source takes the chain the sources before
/// it found and returns a better one (or the same). `ScreenPicker` runs them in order, off
/// the main thread, so a source may block for a short, bounded time.
protocol ChainSource: AnyObject {
    func refine(_ chain: ElementChain, at p: CGPoint) -> ElementChain
}
