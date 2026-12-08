import AppKit
import SwiftUI

/// Where the ear puts the dot and the text around the notch. A hidden dev switch: the defaults
/// key `earLayout` (`defaults write <bundle id> earLayout c`, or the launch argument
/// `-earLayout c`), read at launch. There is no setting for it in the app.
enum EarVariant: String, CaseIterable {
    /// Dot and text right of the notch, as before.
    case a
    /// The dot in a left ear, the count and a finished chat's title in a right ear.
    case b
    /// The dot and the count right of the notch, a finished chat's title under the notch.
    case c
    /// Even ears on both sides (dot left, count right), a finished chat's title under the notch.
    case d

    @MainActor static var current = EarVariant(rawValue: UserDefaults.standard.string(forKey: "earLayout") ?? "") ?? .a

    var summary: String {
        switch self {
        case .a: return "dot and text right of the notch"
        case .b: return "dot in a left ear, text in a right ear"
        case .c: return "dot right, a finished chat's title under the notch"
        case .d: return "even ears both sides, a finished chat's title under the notch"
        }
    }
}

/// What the closed notch shows around itself: the status, the count of chats that wait, the
/// mark of waiting selections and a finished chat's title.
struct EarInput: Equatable {
    /// `.hidden`: no ear.
    var indicator: Store.Indicator
    var count = 0
    var marked = false
    var notice: String?
    /// What the dot means, in words, while the pointer is on the ear or the notch. A finished
    /// chat's notice comes first: it says what it is about and a click opens it.
    var hint: String?
    var realNotch = true
}

/// The closed notch's black shape and where its content goes, for one `EarInput` and
/// `EarVariant`. The ear's window and the island both draw from it, so the island grows out of
/// the very shape the ear had, and shrinks back into it. All x values are from the notch's
/// middle; y goes down from the top of the screen.
struct EarSpec: Equatable {
    var notch: CGSize
    /// The black's reach beyond the notch's left and right edge on the menu bar's row.
    var left: CGFloat = 0
    var right: CGFloat = 0
    /// A part below the notch, centred on it: its width, and how far it reaches below the row.
    var chinWidth: CGFloat
    var chinDepth: CGFloat = 0

    var indicator: Store.Indicator = .hidden
    var dotX: CGFloat = 0
    var dotShown = false
    /// The count's text and its leading edge.
    var count: String?
    var countX: CGFloat = 0
    var countColor: Store.Indicator = .idle
    var mark = false
    var markX: CGFloat = 0
    var notice: String?
    /// The notice is a finished chat's title, after a check. Else it is the dot's words
    /// (`EarInput.hint`): no check, and the part before ": " in the dot's colour.
    var noticeCheck = true
    /// The title's room: x from the notch's middle, y from the top.
    var noticeRect: CGRect = .zero
    var realNotch = true

    var shown: Bool { indicator != .hidden }

    // MARK: Sizes

    /// The ear's room for the dot beside the notch.
    static let dotLobe: CGFloat = 36
    /// The widest a title makes an ear beside the notch. A longer title ends in "…".
    static let maxNotice: CGFloat = 180
    /// The concave curve where the black meets the top of the screen, as the notch has.
    static let shoulder: CGFloat = 6
    /// The notch's bottom corner radius.
    static let radius: CGFloat = 10
    /// How far the part under the notch reaches below it, for a title.
    static let chinDepth: CGFloat = 24

    // The count: small, in tabular digits, in the dot's colour.
    nonisolated(unsafe) static let countFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
    /// Beside the dot (A, C): how far it reaches back into the dot's room, and the air after it.
    static let countTuck: CGFloat = 6
    static let countTrail: CGFloat = 6
    /// In an ear of its own (B, D): the air on each side.
    static let lobePad: CGFloat = 10
    static let markWidth: CGFloat = 14

    // The notice: a check and the title.
    nonisolated(unsafe) static let noticeFont = NSFont.systemFont(ofSize: 12, weight: .medium)
    static let noticeLead: CGFloat = 10
    static let checkWidth: CGFloat = 11
    static let checkGap: CGFloat = 5
    static let noticeTrail: CGFloat = 12

    /// The count shows for two or more chats that wait, while the dot says that one does.
    static func showsCount(_ indicator: Store.Indicator, _ count: Int) -> Bool {
        count >= 2 && (indicator == .needsYou || indicator == .awaitingInput)
    }

    static func countText(_ count: Int) -> String { count > 99 ? "99+" : "\(count)" }

    static func textWidth(_ text: String, _ font: NSFont) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }

    /// The width a title needs with its check (if any) and air, before any cut.
    static func noticeNeed(_ title: String, check: Bool = true) -> CGFloat {
        noticeLead + (check ? checkWidth + checkGap : 0) + textWidth(title, noticeFont) + noticeTrail
    }

    /// The window that holds the ear: room for the largest shape of every variant, centred on
    /// the notch, so the window never changes size while the ear moves.
    static func canvas(notch: CGSize) -> CGSize {
        CGSize(width: notch.width + 2 * (maxNotice + shoulder + 4), height: notch.height + chinDepth + 4)
    }

    // MARK: Layout

    init(notch: CGSize) {
        self.notch = notch
        chinWidth = notch.width
    }

    static func make(_ input: EarInput, variant: EarVariant, notch: CGSize) -> EarSpec {
        var s = EarSpec(notch: notch)
        s.realNotch = input.realNotch
        guard input.indicator != .hidden else { return s }
        s.indicator = input.indicator
        s.countColor = input.indicator
        s.dotShown = true
        let half = notch.width / 2
        let counted = showsCount(input.indicator, input.count)
        let countText = counted ? Self.countText(input.count) : nil
        let countW = countText.map { textWidth($0, countFont) } ?? 0
        // Without a hardware notch there is no black to hold a title or to grow: the dot stands
        // where the drawn notch ends, with its count, as in A.
        let variant = input.realNotch ? variant : .a
        let notice = input.realNotch ? input.notice : nil
        let hint = input.realNotch && notice == nil ? input.hint : nil
        s.count = countText
        s.mark = input.marked

        /// The count and the mark after the dot in its ear (A, C): returns the ear's width.
        func besideDot() -> CGFloat {
            var x = half + dotLobe
            if counted {
                s.countX = x - countTuck
                x += countW - countTuck + countTrail
            }
            if input.marked {
                // Close to the dot, which has air on its right; the count has less.
                s.markX = x + (counted ? -1 : -6)
                x += markWidth
            }
            return x - half
        }
        /// The count and the mark in an ear of their own right of the notch (B, D), centred in
        /// `width` when that is wider: returns the width they need.
        func ownEar(width: CGFloat? = nil) -> CGFloat {
            guard counted || input.marked else { return 0 }
            let content = countW + (counted && input.marked ? 2 : 0) + (input.marked ? markWidth - 2 : 0)
            let need = max(30, content + 2 * lobePad)
            var x = half + ((width ?? need) - content) / 2
            if counted { s.countX = x; x += countW + 2 }
            if input.marked { s.markX = x - 2 }
            return need
        }
        /// A title in the ear right of the notch (A, B), or the dot's words (B).
        func noticeRight(_ title: String, check: Bool = true) {
            s.right = min(maxNotice, noticeNeed(title, check: check))
            s.noticeRect = CGRect(x: half + noticeLead, y: 0, width: s.right - noticeLead - noticeTrail, height: notch.height)
            s.notice = title
            s.noticeCheck = check
            s.count = nil
            s.mark = false
        }
        /// The dot's words after the dot, in its ear (A): the dot stays, as the words are about it.
        func hintBesideDot(_ words: String) {
            let lead = dotLobe - 4
            let room = min(maxNotice - noticeTrail, textWidth(words, noticeFont) + 2)
            s.right = lead + room + noticeTrail
            s.noticeRect = CGRect(x: half + lead, y: 0, width: room, height: notch.height)
            s.notice = words
            s.noticeCheck = false
            s.count = nil
            s.mark = false
        }
        /// A title, or the dot's words, under the notch, `maxWidth` wide at most (C, D).
        func noticeBelow(_ title: String, maxWidth: CGFloat, check: Bool = true) {
            s.noticeCheck = check
            s.chinWidth = min(maxWidth, max(notch.width, noticeNeed(title, check: check) + 2))
            s.chinDepth = chinDepth
            let inner = s.chinWidth - 2 * 12
            s.noticeRect = CGRect(x: -inner / 2, y: notch.height, width: inner, height: chinDepth - 4)
            s.notice = title
        }

        switch variant {
        case .a:
            s.dotX = half + dotLobe / 2
            if let notice {
                noticeRight(notice)
                // The title takes the dot's place; the dot comes back after it.
                s.dotShown = false
            } else if let hint {
                hintBesideDot(hint)
            } else {
                s.right = besideDot()
            }
        case .b:
            s.left = dotLobe
            s.dotX = -(half + dotLobe / 2)
            if let notice { noticeRight(notice) } else if let hint { noticeRight(hint, check: false) } else { s.right = ownEar() }
        case .c:
            s.dotX = half + dotLobe / 2
            s.right = besideDot()
            if let notice { noticeBelow(notice, maxWidth: notch.width) } else if let hint { noticeBelow(hint, maxWidth: notch.width, check: false) }
        case .d:
            let w = max(dotLobe, ownEar())
            _ = ownEar(width: w)
            s.left = w
            s.right = w
            s.dotX = -(half + w / 2)
            if let notice { noticeBelow(notice, maxWidth: notch.width + 2 * w) } else if let hint { noticeBelow(hint, maxWidth: notch.width + 2 * w, check: false) }
        }
        return s
    }

    /// The black's parts in screen points (bottom-left origin), for the ear's hit windows: the
    /// ears beside the notch and the part below it, never the notch itself.
    func hitRects(notchRect n: NSRect) -> [NSRect] {
        guard shown else { return [] }
        guard realNotch else {
            return [NSRect(x: n.midX + dotX - Self.dotLobe / 2, y: n.minY, width: Self.dotLobe, height: n.height)]
        }
        var rects: [NSRect] = []
        if left > 0 { rects.append(NSRect(x: n.minX - left, y: n.minY, width: left, height: n.height)) }
        if right > 0 { rects.append(NSRect(x: n.maxX, y: n.minY, width: right, height: n.height)) }
        if chinDepth > 0 { rects.append(NSRect(x: n.midX - chinWidth / 2, y: n.minY - chinDepth, width: chinWidth, height: chinDepth)) }
        return rects
    }

    /// The black shape for this spec: the closed notch with its ear.
    func shape(probe: ShapeProbe.Target? = nil) -> NotchShape {
        NotchShape(notch: notch.width, band: notch.height, left: left, right: right, chin: chinWidth, depth: chinDepth,
                   radius: Self.radius, shoulder: realNotch ? Self.shoulder : 0, probe: probe)
    }
}

/// The notch, its ears and the island as one black shape. Closed (`progress` 0) it is the bar on
/// the menu bar's row: the notch plus `left` and `right` beyond its edges, and for a title under
/// the notch a part `chin` wide that goes `depth` below the bar. Open (`progress` 1) it fills the
/// rect: the island. The rect's middle is the notch's middle and its top is the top of the screen.
///
/// The open and the close animate `progress` only. The body starts as the whole bar, edge to
/// edge, and grows out of the bar's bottom: each side goes from the bar's edge to the open edge,
/// the bottom from the bar's bottom to the rect's, and the corners from the bar's to the open
/// ones, all by the same progress. So the body is never narrower than the bar over it, and the
/// outline is one rounded shape with its top flush with the screen on every frame. A part under
/// the notch stays until the body's bottom passes it, and its corners and fillets shrink to
/// nothing as it goes in. Concave shoulders join the shape's top to the top of the screen.
///
/// `hold` is the ear the island opened from, while it is shown. It does not animate: it comes
/// on when the open starts, where it equals the ear, and goes when the close starts, where the
/// open island covers any ear. So an ear that changes as the island opens (a finished chat's
/// title that the open ends) is still the bar the body grows from, and the close does not spring it.
struct NotchShape: Shape {
    struct Hold: Equatable {
        var left: CGFloat, right: CGFloat, chin: CGFloat, depth: CGFloat
    }

    var notch: CGFloat
    var band: CGFloat
    var left: CGFloat
    var right: CGFloat
    var chin: CGFloat
    var depth: CGFloat = 0
    /// The bottom corners of the part under the notch.
    var radius: CGFloat
    var shoulder: CGFloat
    /// The bar's bottom corners.
    var bandRadius: CGFloat = EarSpec.radius
    /// The open island's bottom corners.
    var openRadius: CGFloat = 26
    /// 0 closed, 1 open. A spring may take it a little past either end.
    var progress: CGFloat = 0
    var hold: Hold?
    var probe: ShapeProbe.Target?

    /// The largest concave fillet where the body meets the part under the notch.
    static let fillet: CGFloat = 6
    /// Progress animates in thousandths. SwiftUI ends a spring once its offset and speed are
    /// small in the animated units: in units of 0 to 1, a 1 % overshoot already counts as
    /// settled, and the shape snapped the last points back in one frame.
    static let progressUnits: CGFloat = 1000

    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<CGFloat, AnimatablePair<CGFloat, CGFloat>>> {
        get { AnimatablePair(AnimatablePair(left, right), AnimatablePair(chin, AnimatablePair(depth, progress * Self.progressUnits))) }
        set {
            left = newValue.first.first
            right = newValue.first.second
            chin = newValue.second.first
            depth = newValue.second.second.first
            progress = newValue.second.second.second / Self.progressUnits
        }
    }

    /// The closed bar the body grows from: the held ear while the island is shown, else the ear.
    var bar: Hold {
        Hold(left: max(hold?.left ?? left, 0), right: max(hold?.right ?? right, 0),
             chin: max(hold?.chin ?? chin, 0), depth: max(hold?.depth ?? depth, 0))
    }

    struct Growth {
        /// How far the body reaches left and right of the notch's middle.
        var left: CGFloat, right: CGFloat
        /// Down from the top of the screen.
        var bottom: CGFloat
        var radius: CGFloat
        var width: CGFloat { left + right }
    }

    /// The body at this progress. Each value goes from the bar's to the open island's by the
    /// same progress, so the edges and the bottom move together and stay in step.
    func body(in rect: CGRect) -> Growth {
        let p = max(progress, 0), b = bar
        let half = rect.width / 2
        let barLeft = notch / 2 + b.left, barRight = notch / 2 + b.right
        let l = max(0, barLeft + (half - barLeft) * p), r = max(0, barRight + (half - barRight) * p)
        let bottom = max(band, band + (rect.height - band) * p)
        let corner = bandRadius + (openRadius - bandRadius) * min(p, 1)
        return Growth(left: l, right: r, bottom: bottom, radius: min(max(corner, 0), bottom / 2, (l + r) / 2))
    }

    func path(in rect: CGRect) -> Path {
        let mid = rect.midX, top = rect.minY, h = band
        let b = bar, body = body(in: rect)
        let bodyRect = CGRect(x: mid - body.left, y: top, width: body.width, height: body.bottom)
        // How far the part under the notch shows below the body: until the body's bottom passes it.
        let chinBottom = h + b.depth
        let out = b.depth > 0 && b.chin > 0 ? chinBottom - body.bottom : 0
        var cornerLeft = body.radius, cornerRight = body.radius
        // One path, filled with the nonzero rule: the parts overlap with the same winding, and
        // the curves only touch them, so the fill is their union with no seam and no costly
        // boolean operation on each frame.
        var shape = Path()
        var extra = Path()
        if out > 0.01 {
            let chinRect = CGRect(x: mid - b.chin / 2, y: top, width: b.chin, height: chinBottom)
            // Its corners and the fillets beside it share how far it shows, so both shrink to
            // nothing as the body takes it in.
            let full = radius + Self.fillet
            let chinCorner = min(out >= full ? radius : out * radius / full, b.chin / 2)
            let room = out - chinCorner
            // Beside it, the body's corner and the fillet share the room to the part's side. The
            // corner gets its full size back as the part goes in, so nothing changes at once
            // when the part has gone.
            let goes = min(out / b.depth, 1)
            func side(_ gap: CGFloat) -> (CGFloat, CGFloat) {
                let g = max(gap, 0), full = body.radius + Self.fillet
                let fit = g >= full ? body.radius : g * body.radius / full
                let corner = body.radius + (fit - body.radius) * goes
                return (corner, min(Self.fillet, room, max(0, g - corner)))
            }
            let (cl, fl) = side(chinRect.minX - bodyRect.minX)
            let (cr, fr) = side(bodyRect.maxX - chinRect.maxX)
            cornerLeft = cl
            cornerRight = cr
            shape.addPath(UnevenRoundedRectangle(bottomLeadingRadius: chinCorner, bottomTrailingRadius: chinCorner, style: .continuous)
                .path(in: chinRect))
            // Fillets where the part meets the body's bottom.
            let y = top + body.bottom
            if fr > 0.01 {
                let x = chinRect.maxX
                extra.move(to: CGPoint(x: x, y: y))
                extra.addLine(to: CGPoint(x: x + fr, y: y))
                extra.addArc(tangent1End: CGPoint(x: x, y: y), tangent2End: CGPoint(x: x, y: y + fr), radius: fr)
                extra.closeSubpath()
            }
            if fl > 0.01 {
                let x = chinRect.minX
                extra.move(to: CGPoint(x: x, y: y))
                extra.addLine(to: CGPoint(x: x - fl, y: y))
                extra.addArc(tangent1End: CGPoint(x: x, y: y), tangent2End: CGPoint(x: x, y: y + fl), radius: fl)
                extra.closeSubpath()
            }
        }
        shape.addPath(UnevenRoundedRectangle(bottomLeadingRadius: cornerLeft, bottomTrailingRadius: cornerRight, style: .continuous)
            .path(in: bodyRect))
        // Shoulders: the top's outer ends curve into the top of the screen, as large as the
        // reach beyond the notch allows, so a shape no wider than the notch has none.
        let leftEdge = bodyRect.minX, rightEdge = bodyRect.maxX
        let sl = min(max(shoulder, 0), max(0, mid - notch / 2 - leftEdge) / 2)
        let sr = min(max(shoulder, 0), max(0, rightEdge - (mid + notch / 2)) / 2)
        if sr > 0.01 {
            extra.move(to: CGPoint(x: rightEdge, y: top))
            extra.addLine(to: CGPoint(x: rightEdge + sr, y: top))
            extra.addArc(tangent1End: CGPoint(x: rightEdge, y: top), tangent2End: CGPoint(x: rightEdge, y: top + h), radius: sr)
            extra.closeSubpath()
        }
        if sl > 0.01 {
            extra.move(to: CGPoint(x: leftEdge, y: top))
            extra.addLine(to: CGPoint(x: leftEdge - sl, y: top))
            extra.addArc(tangent1End: CGPoint(x: leftEdge, y: top), tangent2End: CGPoint(x: leftEdge, y: top + h), radius: sl)
            extra.closeSubpath()
        }
        if !extra.isEmpty { shape.addPath(extra) }
        if ShapeProbe.on, let probe {
            let bounds = shape.boundingRect
            switch probe {
            case .ear: ShapeProbe.ear = bounds
            case .island:
                ShapeProbe.island = CGRect(x: bounds.minX - mid, y: bounds.minY - top, width: bounds.width, height: bounds.height)
                ShapeProbe.islandGeometry = .init(left: body.left, right: body.right, bottom: body.bottom, radius: body.radius,
                                                  barLeft: notch / 2 + b.left, barRight: notch / 2 + b.right,
                                                  openHalf: rect.width / 2, chinOut: max(out, 0))
            }
        }
        return shape
    }
}

/// The ear's content (the dot, the count, the mark, a finished chat's title) at fixed places in
/// a canvas centred on the notch (`EarSpec.canvas`). Nothing in it reflows: each part keeps its
/// place and size and fades in or out, and the black shape over it shows it as it grows.
struct EarFace: View {
    let spec: EarSpec
    let canvas: CGSize
    var hovering = false
    var animate = true

    var body: some View {
        let mid = canvas.width / 2
        let row = spec.notch.height / 2
        ZStack(alignment: .topLeading) {
            Color.clear
            if spec.dotShown {
                StatusDotGlyph(indicator: spec.indicator, animate: animate)
                    .background {
                        // Shows the clickable ear on hover.
                        Circle().fill(.white.opacity(hovering ? 0.16 : 0))
                            .frame(width: 26, height: 26)
                            .scaleEffect(hovering ? 1 : 0.6)
                    }
                    .position(x: mid + spec.dotX, y: row)
                    .transition(.opacity.combined(with: .scale(0.5)))
            }
            if let count = spec.count {
                let w = EarSpec.textWidth(count, EarSpec.countFont) + 2
                Text(count)
                    .font(Font(EarSpec.countFont))
                    .foregroundStyle(StatusDotGlyph.color(spec.countColor))
                    .contentTransition(.numericText())
                    .fixedSize()
                    .frame(width: w, alignment: .leading)
                    .position(x: mid + spec.countX + w / 2, y: row)
                    .transition(.opacity)
            }
            if spec.mark {
                Image(systemName: "paperclip")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.7))
                    .frame(width: EarSpec.markWidth, alignment: .leading)
                    .position(x: mid + spec.markX + EarSpec.markWidth / 2, y: row)
                    .transition(.opacity)
            }
            if let notice = spec.notice {
                let r = spec.noticeRect
                HStack(spacing: EarSpec.checkGap) {
                    if spec.noticeCheck {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white.opacity(0.6))
                            .frame(width: EarSpec.checkWidth)
                    }
                    noticeText(notice)
                        .font(Font(EarSpec.noticeFont))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .fixedSize(horizontal: r.width >= EarSpec.noticeNeed(notice, check: spec.noticeCheck) - EarSpec.noticeLead - EarSpec.noticeTrail,
                           vertical: true)
                .frame(width: r.width, height: r.height, alignment: spec.chinDepth > 0 ? .center : .leading)
                .position(x: mid + r.midX, y: r.midY)
                .transition(.opacity)
            }
        }
        .frame(width: canvas.width, height: canvas.height)
        .animation(Motion.snappy, value: hovering)
    }

    /// A title in white; the dot's words with the part before ": " in the dot's colour.
    private func noticeText(_ text: String) -> Text {
        guard !spec.noticeCheck, let colon = text.range(of: ": ") else {
            return Text(text).foregroundColor(.white.opacity(0.9))
        }
        return Text(text[..<colon.upperBound]).foregroundColor(StatusDotGlyph.color(spec.indicator))
            + Text(text[colon.upperBound...]).foregroundColor(.white.opacity(0.9))
    }
}
