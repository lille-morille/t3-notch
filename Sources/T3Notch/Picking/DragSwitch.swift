import AppKit

/// Whether a drag in select mode selects words or a box, and where the box starts. The one
/// place that decides it: `mode` takes the drag's start, the pointer and the start's text flow
/// and gives text or box. All numbers are start values, here, so they are easy to tune.
///
/// - A press that moves less than `clickSlop` is a click: it picks the hovered unit.
/// - A drag that starts on text selects words in the text flow (`TextFlow`): the text block
///   under the press and the blocks joined to it, and all the text of the Accessibility
///   container that holds only text (`TextContainer`: a chat message, an article). Off text,
///   it is a box.
/// - Text to box: the pointer goes more than `outY` above or below, or more than `outX` left or
///   right of the flow's bounds. Prose (a flow of more than one line) has the wide margins
///   (`proseOutY`, `proseOutX`), so a drag over text can run on well past a line end; a small
///   flow (a control, a one-line title) the tight ones, so a drag over the next buttons or
///   down over a card is a box soon. The box starts at the start word's outer corner,
///   opposite the drag's direction, `boxInset` out, so it does not cut the word.
/// - Box to text, in the same drag: the pointer comes back within `backY` and `backX` (prose:
///   `proseBackY`, `proseBackX`) of the flow's bounds. The gap between the two bands keeps a
///   pointer on the edge from flipping.
/// - The box key (`boxKey`) forces a box at once and stops the way back while it is down.
enum DragSwitch {
    enum Mode: Equatable { case text, box }

    /// Movement (pt) under which a press and release is a click.
    static let clickSlop: CGFloat = 5
    /// Distance (pt) past a small flow's bounds where text becomes a box.
    static let outY: CGFloat = 28
    static let outX: CGFloat = 44
    /// Distance (pt) from a small flow's bounds where a box becomes text again.
    static let backY: CGFloat = 12
    static let backX: CGFloat = 20
    /// The same for prose.
    static let proseOutY: CGFloat = 72
    static let proseOutX: CGFloat = 120
    static let proseBackY: CGFloat = 36
    static let proseBackX: CGFloat = 60
    /// How far (pt) outside the start word the box starts.
    static let boxInset: CGFloat = 3
    /// How long (s) the box takes to show when text becomes a box.
    static let boxFade: Double = 0.06
    /// Blocks join into one flow when the gap between them is at most this many line heights.
    static let flowGap: CGFloat = 3

    /// The mode for the pointer at `pointer`. `flow` is the text flow under the press (nil: the
    /// drag did not start on text). `boxKey` is the box key held now.
    static func mode(current: Mode, start: CGPoint, pointer: CGPoint, flow: TextFlow?, boxKey: Bool) -> Mode {
        guard let flow, !flow.bounds.isNull, !boxKey else { return .box }
        let b = flow.bounds
        let dx = max(b.minX - pointer.x, pointer.x - b.maxX, 0)
        let dy = max(b.minY - pointer.y, pointer.y - b.maxY, 0)
        let (oX, oY, bX, bY) = flow.prose ? (proseOutX, proseOutY, proseBackX, proseBackY) : (outX, outY, backX, backY)
        switch current {
        case .text: return dx > oX || dy > oY ? .box : .text
        case .box: return dx <= bX && dy <= bY ? .text : .box
        }
    }

    /// The box from the press to `pointer`. From text (`word`, the start word), it starts at
    /// the word's outer corner opposite the drag's direction, so the box holds the word;
    /// without a word (off text, or the box key down at the press) at the press itself.
    static func box(start: CGPoint, pointer: CGPoint, word: CGRect?) -> CGRect {
        var origin = start
        if let w = word, !w.isNull {
            origin.x = pointer.x >= start.x ? w.minX - boxInset : w.maxX + boxInset
            origin.y = pointer.y >= start.y ? w.minY - boxInset : w.maxY + boxInset
        }
        return CGRect(x: min(origin.x, pointer.x), y: min(origin.y, pointer.y),
                      width: abs(pointer.x - origin.x), height: abs(pointer.y - origin.y))
    }

    /// Whether the box key is down in `flags`. It is Option, as a block selection in a text
    /// editor. While the select keys are held and Option is one of them, Option is down the
    /// whole time and can not say anything, so the box key is the first of ⌘ and ⇧ that the
    /// hold does not use.
    static func boxKey(_ flags: CGEventFlags, holdKeys: NSEvent.ModifierFlags, held: Bool) -> Bool {
        flags.contains(key(holdKeys: holdKeys, held: held))
    }

    static func key(holdKeys: NSEvent.ModifierFlags, held: Bool) -> CGEventFlags {
        guard held, holdKeys.contains(.option) else { return .maskAlternate }
        return holdKeys.contains(.command) ? .maskShift : .maskCommand
    }
}

/// The text a drag from a point selects in: the text block under the press, the blocks
/// joined to it and the text container that holds it (`ImageSource.textFlow`), or the text
/// element that holds the press.
struct TextFlow: Equatable {
    /// The bounds of the flow, global points.
    var bounds: CGRect
    /// The word under the press.
    var startWord: CGRect?
    /// More than one line of text, not a control or a pill: the wide margins.
    var prose = false
    /// The container's list markers (bullets, numbers): the words read there are not selected.
    var markers: [CGRect] = []
}
