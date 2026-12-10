import AppKit
import ApplicationServices

/// The text a drag runs over in an app's Accessibility tree: the largest ancestor of the text
/// under the press whose content is only text, in one column (a chat message, an article body,
/// a list). A drag from a word in it runs on through its paragraphs, headings and list items
/// as one text (`DragSwitch`).
///
/// - Text is paragraphs, headings, list items, links, code spans, inline marks and list
///   markers (`textRoles`, `blockRoles`). A control, an image, a field or any other role stops
///   the climb: the ancestor below it is the container.
/// - One column: no two pieces of text sit side by side with a wide gap between them (a
///   second column, a name and a time at the two ends of a row).
/// - List markers (bullets, numbers) are part of the container but not of the words a drag
///   selects: their frames come back as `markers`, so the words read from the picture there
///   are left out.
enum TextContainer {
    /// Leaves that are text.
    static let textRoles: Set<String> = ["AXStaticText", "AXLink", "AXListMarker"]
    /// Elements that hold text and nothing else when their children do.
    static let blockRoles: Set<String> = ["AXGroup", "AXList", "AXHeading", "AXLink", "AXParagraph", "AXBlockQuote"]
    /// The most elements a climb walks: a whole page is not one text.
    static let maxNodes = 400

    struct Found {
        /// The container's frame, global points.
        var frame: CGRect
        /// The frames of its list markers.
        var markers: [CGRect]
    }

    /// The container for a drag that starts at `p` on `chain` (its elements, smallest first),
    /// or nil when the smallest element is not text. Each level up walks only what the level
    /// below did not hold, and all levels share one budget of `maxNodes`. Runs off the main
    /// thread, except for T3 Notch's own windows (`OwnAccessibility`).
    static func find(_ chain: ElementChain, at p: CGPoint) -> Found? {
        let levels = chain.elements.enumerated().compactMap { i, e in e.map { (i, $0) } }
        guard !levels.isEmpty else { return nil }
        return OwnAccessibility.run(pid: chain.pid) { () -> Found? in
            var best: Found?
            var content = Content()
            var budget = maxNodes
            var below: AXUIElement?
            for (i, e) in levels {
                guard let role = AXSource.string(e, kAXRoleAttribute),
                      textRoles.contains(role) || blockRoles.contains(role),
                      walk(e, skipping: below, into: &content, budget: &budget), !content.leaves.isEmpty,
                      oneColumn(content.leaves) else { break }
                let f = AXSource.frame(of: e) ?? chain.frames[i]
                guard f.insetBy(dx: -4, dy: -4).contains(p) else { break }
                best = Found(frame: chain.window.isNull ? f : f.intersection(chain.window), markers: content.markers)
                below = e
            }
            return best
        }
    }

    private struct Content {
        var leaves: [CGRect] = []
        var markers: [CGRect] = []
    }

    /// Adds the text leaves and list markers under `e` to `content`, leaving out `done` (the
    /// level below, walked already). False when something under it is not text or the budget
    /// runs out.
    private static func walk(_ e: AXUIElement, skipping done: AXUIElement?, into content: inout Content, budget: inout Int) -> Bool {
        var todo: [(AXUIElement, Int)] = [(e, 0)]
        while let (node, depth) = todo.popLast() {
            if let done, CFEqual(node, done) { continue }
            budget -= 1
            guard budget >= 0, depth <= 16, let role = AXSource.string(node, kAXRoleAttribute) else { return false }
            // A static text's own children are its inline text boxes: not walked.
            if role == "AXListMarker" || role == "AXStaticText" {
                if let f = AXSource.frame(of: node), f.width > 0, f.height > 0 {
                    if role == "AXListMarker" { content.markers.append(f) } else { content.leaves.append(f) }
                }
                continue
            }
            var value: CFTypeRef?
            let children = AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &value) == .success
                ? (value as? [AXUIElement]) ?? [] : []
            if role == "AXLink", children.isEmpty {
                if let f = AXSource.frame(of: node), f.width > 0, f.height > 0 { content.leaves.append(f) }
                continue
            }
            guard blockRoles.contains(role) else { return false }
            for c in children { todo.append((c, depth + 1)) }
        }
        return true
    }

    /// No two leaves side by side on one row with a gap wider than a column gap: words of one
    /// line sit a space apart, two columns far apart.
    static func oneColumn(_ leaves: [CGRect]) -> Bool {
        for (n, a) in leaves.enumerated() {
            for b in leaves[(n + 1)...] {
                let h = min(a.height, b.height)
                let overlapY = min(a.maxY, b.maxY) - max(a.minY, b.minY)
                guard overlapY > h / 2 else { continue }
                let gap = max(a.minX, b.minX) - min(a.maxX, b.maxX)
                if gap > max(24, 2 * h) { return false }
            }
        }
        return true
    }
}
