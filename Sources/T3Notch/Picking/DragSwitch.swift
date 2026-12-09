import AppKit

/// Whether a drag in select mode selects words or a box, and where the box starts. The one
/// place that decides it: `mode` takes the drag's start, the pointer and the start's text flow
/// and gives text or box. All numbers are start values, here, so they are easy to tune.
///
/// - A press that moves less than `clickSlop` is a click: it picks the hovered unit.
/// - A drag that starts on text selects words in the text flow (`TextFlow`): the text block
///   under the press and the blocks joined to it. Off text, it is a box.
/// - Text to box: the pointer goes more than `outY` above or below, or more than `outX` left or
///   right of the flow's bounds. The box starts at the start word's outer corner, opposite the
///   drag's direction, `boxInset` out, so it does not cut the word.
/// - Box to text, in the same drag: the pointer comes back within `backY` and `backX` of the
///   flow's bounds. The gap between the two bands keeps a pointer on the edge from flipping.
/// - The box key (`boxKey`) forces a box at once and stops the way back while it is down.
enum DragSwitch {
    enum Mode: Equatable { case text, box }

    /// Movement (pt) under which a press and release is a click.
    static let clickSlop: CGFloat = 5
    /// Distance (pt) past the flow's bounds where text becomes a box.
    static let outY: CGFloat = 28
    static let outX: CGFloat = 44
    /// Distance (pt) from the flow's bounds where a box becomes text again.
    static let backY: CGFloat = 12
    static let backX: CGFloat = 20
    /// How far (pt) outside the start word the box starts.
    static let boxInset: CGFloat = 3
    /// How long (s) the box takes to show when text becomes a box.
    static let boxFade: Double = 0.06
    /// Blocks join into one flow when the gap between them is at most this many line heights.
    static let flowGap: CGFloat = 2

    /// The mode for the pointer at `pointer`. `flow` is the bounds of the text flow under the
    /// press (nil: the drag did not start on text). `boxKey` is the box key held now.
    static func mode(current: Mode, start: CGPoint, pointer: CGPoint, flow: CGRect?, boxKey: Bool) -> Mode {
        guard let flow, !flow.isNull, !boxKey else { return .box }
        let dx = max(flow.minX - pointer.x, pointer.x - flow.maxX, 0)
        let dy = max(flow.minY - pointer.y, pointer.y - flow.maxY, 0)
        switch current {
        case .text: return dx > outX || dy > outY ? .box : .text
        case .box: return dx <= backX && dy <= backY ? .text : .box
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

/// The text a drag from a point selects in: the text block under the press and the blocks
/// joined to it (`ImageSource.textFlow`), or the text element that holds the press.
struct TextFlow: Equatable {
    /// The bounds of the flow, global points.
    var bounds: CGRect
    /// The word under the press.
    var startWord: CGRect?
}
