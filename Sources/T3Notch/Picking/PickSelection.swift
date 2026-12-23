import ApplicationServices
import CoreGraphics
import NotchSelection

/// What is picked: the levels under a point and the one shown, or what is picked in their
/// place (dragged words, a dragged box, text selected in the app). The live picker holds one,
/// and each saved pick keeps its own copy, so both answer by the same rules.
///
/// Rects are global and top-left-origin.
struct PickSelection: Equatable {
    /// One step of the chain: an element, a part of the picture, the window or the screen.
    struct Level: Equatable {
        var frame: CGRect
        var element: AXUIElement?
        var label: String?
        var dom: DOMNode?
        /// A part of the picture, not an element.
        var fromPicture = false
        /// The text read from the picture here (nil where none was read).
        var text: String?
        /// The line boxes when it wraps (a link over two lines), else nil.
        var parts: [CGRect]?

        var source: PickSource {
            if dom != nil { return .dom }
            if element != nil { return .ax }
            return fromPicture ? (text != nil ? .ocr : .vision) : .window
        }
    }

    /// The last answer, for the clip's context.
    private(set) var probe = ElementChain()
    /// What a scroll moves through, smallest first, each frame different from the others.
    private(set) var levels: [Level] = []
    /// The level of the answer's preferred element, if any.
    private var preferred: Int?
    /// The level you want: how many steps up the chain. It is kept as you move between
    /// elements and can be past the end of a short chain.
    var depth = 0
    /// The element you scrolled to. It stays picked while it is under the pointer, even when
    /// the chain below it gets longer or shorter. None before the first scroll.
    private var anchor: CGRect?
    /// A dragged box.
    var region: CGRect?
    /// The words a drag over text selects (while it goes on, and as the pick after it).
    var textRun: TextRun?
    /// Text selected in the app in front, while the pointer is on it.
    var preset: ElementChain?
    /// The chain where the drag over text started, for the words' context.
    var dragChain: ElementChain?

    // MARK: Reading

    /// Dragged words, a dragged box, selected text, or the element at the level shown.
    var frame: CGRect? {
        textRun?.bounds ?? region ?? preset?.frames.first ?? (levels.isEmpty ? nil : levels[level].frame)
    }

    /// The level shown, always inside the chain: the anchored element while it is under the
    /// pointer, else `depth` clamped to the chain.
    private var level: Int {
        if let anchor, let i = index(of: anchor) { return i }
        // Before any scroll, start at the element you most likely mean, not the smallest.
        if anchor == nil, depth == 0, let preferred { return preferred }
        return min(max(depth, 0), max(levels.count - 1, 0))
    }

    /// A short "role · name" label. None for a dragged box.
    var label: String? {
        if let textRun { return "Text · " + ScreenPicker.excerpt(textRun.text) }
        guard region == nil else { return nil }
        if preset != nil { return "Selected text" }
        return frame.flatMap(level(at:))?.label
    }

    /// The line boxes when the pick is a unit that wraps over lines (a link, a mention): the
    /// overlay outlines these in place of the frame. Dragged words are a `textRun`.
    var outlines: [CGRect]? {
        guard textRun == nil, region == nil, preset == nil else { return nil }
        return frame.flatMap(level(at:))?.parts
    }

    /// Dragged words or a dragged box are the pick: they have no levels.
    var hasRegion: Bool { region != nil || textRun != nil }

    /// How the part at `rect` was picked: the pick itself, one of its levels, or a box.
    func source(of rect: CGRect) -> PickSource {
        if let textRun, textRun.bounds.isSame(as: rect) { return .text }
        if let region, region.isSame(as: rect) { return .region }
        if let first = preset?.frames.first, first.isSame(as: rect) { return .text }
        return level(at: rect)?.source ?? .region
    }

    func level(at rect: CGRect) -> Level? { index(of: rect).map { levels[$0] } }
    private func index(of rect: CGRect) -> Int? { levels.firstIndex { $0.frame.isSame(as: rect) } }

    // MARK: Changing

    /// Takes an answer. A frame that comes again further out is dropped (the outer one stays,
    /// so the window is always last): each level then looks different. The level wanted stays.
    mutating func take(_ result: ElementChain, screens: [CGRect]) {
        let labels = result.labels.count == result.frames.count ? result.labels : result.frames.map { _ in nil }
        var unique: [Level] = []
        for (i, r) in result.frames.enumerated().reversed() where !unique.contains(where: { $0.frame.isSame(as: r) }) {
            unique.append(Level(frame: r, element: result.elements.indices.contains(i) ? result.elements[i] : nil, label: labels[i],
                                dom: result.dom(at: i), fromPicture: result.isPicture(at: i), text: result.text(at: i),
                                parts: result.parts(at: i)))
        }
        unique.reverse()
        // One level above the window: the whole screen it is on.
        if let outer = unique.last?.frame,
           let screen = screens.max(by: { $0.shared(with: outer) < $1.shared(with: outer) }),
           !unique.contains(where: { $0.frame.isSame(as: screen) }) {
            unique.append(Level(frame: screen, label: "Screen"))
        }
        probe = result
        levels = unique
        preferred = result.preferred.flatMap { p in result.frames.indices.contains(p) ? index(of: result.frames[p]) : nil }
    }

    /// Moves one level up (+1) or down (−1) from the level shown, from the smallest element
    /// outwards. Gives the new level, or nil at either end, where nothing changes.
    mutating func step(_ step: Int) -> Int? {
        // Dragged words: one level up is the smallest level that holds them (the line, the
        // paragraph, an element); there is nothing smaller.
        if let run = textRun, region == nil {
            let words = run.bounds.insetBy(dx: 2, dy: 2)
            guard step > 0, let i = levels.firstIndex(where: { $0.frame.contains(words) }) else { return nil }
            textRun = nil
            show(i)
            return i
        }
        guard !levels.isEmpty else { return nil }
        let target = min(max(level + step, 0), levels.count - 1)
        guard !levels[target].frame.isSame(as: levels[level].frame) else { return nil }
        show(target)
        return target
    }

    /// Picks a frame of the chain, as a scroll to it would.
    mutating func show(_ frame: CGRect) {
        if let i = index(of: frame) { show(i) }
    }

    /// An element you scroll to stays picked while it is under the pointer.
    private mutating func show(_ i: Int) {
        depth = i
        anchor = levels[i].frame
    }

    /// Starts again at the element you most likely mean, as before any scroll.
    mutating func resetLevel() {
        anchor = nil
        depth = 0
    }

    /// A dragged box takes the place of anything else.
    mutating func choose(region rect: CGRect) {
        clearRegion()
        region = rect
        dragChain = nil
    }

    /// Back to the level under the pointer.
    mutating func clearRegion() {
        region = nil
        textRun = nil
        preset = nil
    }
}

extension CGRect {
    /// The area this shares with `other`.
    func shared(with other: CGRect) -> CGFloat {
        let r = intersection(other)
        return r.isNull ? 0 : r.width * r.height
    }
}
