import AppKit
import ApplicationServices

/// T3's own message field, read and written through Accessibility. T3 keeps a chat's draft in
/// its window only (`apps/web/src/composerDraftStore.ts`, in local storage), so no server call
/// reaches it. The field is the text area named "Message <chat title>".
///
/// All calls run on one background queue: an app that hangs must not hold the island.
final class T3Composer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "t3notch.composer", qos: .userInitiated)
    private var cached: AXUIElement?
    private var cachedPid: pid_t = 0

    /// The field's draft, or nil when T3's window shows no message field for this chat.
    func read(pid: pid_t, chatTitle: String, _ done: @escaping @MainActor (T3Draft?) -> Void) {
        queue.async {
            var draft: T3Draft?
            if let field = self.field(pid: pid, chatTitle: chatTitle), let raw = Self.string(field, kAXValueAttribute) {
                let parts = self.parts(of: field)
                draft = T3Draft.parse(raw, inline: parts.inline, above: parts.above)
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { done(draft) } }
        }
    }

    /// Presses T3's own send button for this chat's field, as a click would: T3 sends its
    /// draft with its pictures. False when there is no such button or T3 did not take the press.
    func submit(pid: pid_t, chatTitle: String, _ done: @escaping @MainActor (Bool) -> Void) {
        queue.async {
            var pressed = false
            if let field = self.field(pid: pid, chatTitle: chatTitle), let button = self.parts(of: field).submit {
                pressed = AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { done(pressed) } }
        }
    }

    /// Replaces the field's text. `done` gets the text as the field has it afterwards (its
    /// editor may write line breaks its own way), or nil when T3 did not take it.
    func write(_ text: String, caret: Int? = nil, pid: pid_t, chatTitle: String, _ done: @escaping @MainActor (String?) -> Void = { _ in }) {
        queue.async {
            var now: String?
            if let field = self.field(pid: pid, chatTitle: chatTitle),
               AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, text as CFString) == .success {
                // T3's editor takes the new text in its own time. A caret set before that makes
                // it draw its old text again, so wait a moment and read what it kept.
                usleep(60_000)
                now = Self.string(field, kAXValueAttribute)
                Self.place(caret: caret, in: field, length: (now ?? text).utf16.count)
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { done(now) } }
        }
    }

    /// Puts the caret of T3's field where the island has it, without a change of the text.
    func place(caret: Int?, pid: pid_t, chatTitle: String) {
        queue.async {
            guard let field = self.field(pid: pid, chatTitle: chatTitle),
                  let text = Self.string(field, kAXValueAttribute) else { return }
            Self.place(caret: caret, in: field, length: text.utf16.count)
        }
    }

    /// The caret goes to the island's place, or to the end of the text.
    private static func place(caret: Int?, in field: AXUIElement, length: Int) {
        var range = CFRange(location: min(max(caret ?? length, 0), length), length: 0)
        guard let value = AXValueCreate(.cfRange, &range) else { return }
        AXUIElementSetAttributeValue(field, kAXSelectedTextRangeAttribute as CFString, value)
    }

    /// The message field of the chat with this title. A field for another chat is not it: a
    /// write there would put the text in the wrong chat.
    private func field(pid: pid_t, chatTitle: String) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        if pid != cachedPid { cached = nil; cachedPid = pid }
        func fits(_ e: AXUIElement) -> Bool {
            guard Self.string(e, kAXRoleAttribute) == kAXTextAreaRole as String,
                  let name = Self.string(e, kAXDescriptionAttribute) else { return false }
            return name.hasSuffix(chatTitle) && name.count > chatTitle.count
        }
        if let cached, fits(cached) { return cached }
        cached = nil
        // You are typing there: the field has the keyboard.
        var focused: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
           let focused, CFGetTypeID(focused) == AXUIElementGetTypeID(), fits(focused as! AXUIElement) {
            cached = (focused as! AXUIElement)
            return cached
        }
        // Else look for it. It sits at the bottom of the window, so go through the last
        // children first, and give up after a bounded number of elements.
        var window: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXMainWindowAttribute as CFString, &window) == .success,
              let window, CFGetTypeID(window) == AXUIElementGetTypeID() else { return nil }
        var stack = [window as! AXUIElement], seen = 0
        while let e = stack.popLast(), seen < 2500 {
            seen += 1
            if fits(e) { cached = e; return e }
            var children: CFTypeRef?
            if AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &children) == .success,
               let list = children as? [AXUIElement] {
                stack.append(contentsOf: list) // popLast takes the last child first
            }
        }
        return nil
    }

    // MARK: Pictures and files in T3's field

    /// The composer around the field: the nearest ancestor that also holds the send button.
    /// Kept with the field, so a read looks it up once.
    private var composerOf: (field: AXUIElement, box: AXUIElement?)?

    /// The names T3 gives its send button (`ComposerPrimaryActions.tsx`, `ChatComposer.tsx`).
    /// A press on one of them sends the draft as it is.
    private static let sendNames: Set<String> = ["Submit message", "Queue message", "Steer message", "Compact and send", "Send message"]

    /// What the composer holds beside the text: attachments in the text (an inline chip, its
    /// button named "Image attachment, <name>, <size>"), pictures above the text (a button
    /// named "Preview <name>"), and the send button.
    ///
    /// A file reference in the text (`@` in T3) is a button named "Preview <path>" too, but
    /// inside the field (`ComposerPromptEditorTiptap.tsx`). It is no picture: it is held as
    /// T3's own, so the island writes nothing over it and T3 sends the message.
    private func parts(of field: AXUIElement) -> (inline: [T3Attachment], above: [String], submit: AXUIElement?) {
        let box: AXUIElement?
        if let known = composerOf, CFEqual(known.field, field) {
            box = known.box
        } else {
            var found: AXUIElement?
            var e = field
            for _ in 0..<8 {
                guard let up = Self.element(e, kAXParentAttribute) else { break }
                e = up
                if Self.walk(up, limit: 600, { Self.sendNames.contains($0.name) && $0.button }) { found = up; break }
            }
            composerOf = (field, found) // also when not found: the search is not repeated each round
            box = found
        }
        // Without the composer, at least the chips in the text.
        guard let box else {
            var inline: [T3Attachment] = []
            Self.walk(field, limit: 400) { node in
                if let a = T3Attachment(label: node.name) { inline.append(a) }
                return false
            }
            return (inline, [], nil)
        }
        // The "Preview" buttons inside the field itself: references, not pictures above it.
        var references: [String: Int] = [:]
        Self.walk(field, limit: 400) { node in
            if node.button, node.name.hasPrefix("Preview ") { references[node.name, default: 0] += 1 }
            return false
        }
        var inline: [T3Attachment] = [], above: [String] = [], submit: AXUIElement?
        _ = Self.walk(box, limit: 800) { node in
            if let a = T3Attachment(label: node.name) { inline.append(a) }
            else if node.button, let n = references[node.name], n > 0 {
                references[node.name] = n - 1
                inline.append(T3Attachment(reference: String(node.name.dropFirst(8))))
            }
            else if node.button, node.name.hasPrefix("Preview ") { above.append(String(node.name.dropFirst(8))) }
            else if node.button, submit == nil, Self.sendNames.contains(node.name) { submit = node.element }
            return false
        }
        return (inline, above, submit)
    }

    /// Goes through the elements under `root` in document order, at most `limit` of them,
    /// until `stop` says so. One call per element reads its role, names and children.
    @discardableResult
    private static func walk(_ root: AXUIElement, limit: Int,
                             _ stop: ((element: AXUIElement, name: String, button: Bool)) -> Bool) -> Bool {
        let attributes = [kAXRoleAttribute, kAXDescriptionAttribute, kAXTitleAttribute, kAXChildrenAttribute] as CFArray
        var stack = [root], seen = 0
        while let e = stack.popLast(), seen < limit {
            seen += 1
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(e, attributes, [], &values) == .success,
                  let list = values as? [Any], list.count == 4 else { continue }
            let role = list[0] as? String
            let name = (list[1] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (list[2] as? String) ?? ""
            if stop((e, name, role == kAXButtonRole as String)) { return true }
            if let children = list[3] as? [AXUIElement] { stack.append(contentsOf: children.reversed()) }
        }
        return false
    }

    private static func element(_ e: AXUIElement, _ attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, attribute as CFString, &value) == .success, let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func string(_ e: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }
}

/// A picture or file in T3's message field. The island cannot read its data (it lives in
/// T3's window), only its name, its size and where it sits.
struct T3Attachment: Equatable, Sendable {
    let name: String
    let size: String?
    let picture: Bool

    /// From an inline chip's name: "Image attachment, <name>, <size>" or "File attachment, ...".
    init?(label: String) {
        let kinds = [("Image attachment, ", true), ("File attachment, ", false), ("Preview video attachment, ", false)]
        guard let kind = kinds.first(where: { label.hasPrefix($0.0) }) else { return nil }
        let rest = label.dropFirst(kind.0.count)
        if let comma = rest.range(of: ", ", options: .backwards) {
            name = String(rest[..<comma.lowerBound]); size = String(rest[comma.upperBound...])
        } else {
            name = String(rest); size = nil
        }
        picture = kind.1
    }

    init(name: String, size: String?, picture: Bool) {
        self.name = name; self.size = size; self.picture = picture
    }

    /// A file reference chip in T3's field, named by its path. It shows the file's name.
    init(reference path: String) {
        name = (path as NSString).lastPathComponent
        size = nil
        picture = false
    }
}

/// T3's draft as the island shows it: the text without the words of T3's chips, and each
/// attachment at its place (UTF-16 offset in `text`).
struct T3Draft: Sendable {
    var text: String
    var attachments: [(attachment: T3Attachment, offset: Int)] = []

    var held: [T3Attachment] { attachments.map(\.attachment) }

    /// T3's field reads its chips as words: the name and the size, each on a line of its own
    /// ("look\nimage.png\n19 KB\nhere"). Those words go, and the chip takes their place. A
    /// picture above the text that no chip names sits at the start, as T3 shows it. A chip
    /// whose words are not found goes at the end, and the text stays as it is.
    static func parse(_ raw: String, inline: [T3Attachment], above: [String]) -> T3Draft {
        var out = "", rest = Substring(raw)
        var placed: [(T3Attachment, Int)] = [], lost: [T3Attachment] = []
        for chip in inline {
            var hit: Range<Substring.Index>?
            for name in [truncated(chip.name), chip.name] {
                let words = chip.size.map { name + "\n" + $0 } ?? name
                if let r = rest.range(of: words) { hit = r; break }
            }
            if hit == nil { hit = rest.range(of: "\u{FFFC}") }
            guard var range = hit else { lost.append(chip); continue }
            if range.lowerBound > rest.startIndex, rest[rest.index(before: range.lowerBound)] == "\n" {
                range = rest.index(before: range.lowerBound)..<range.upperBound
            }
            if range.upperBound < rest.endIndex, rest[range.upperBound] == "\n" {
                range = range.lowerBound..<rest.index(after: range.upperBound)
            }
            out += rest[..<range.lowerBound]
            placed.append((chip, out.utf16.count))
            rest = rest[range.upperBound...]
        }
        out += rest
        var names = inline.map(\.name)
        let first: [(T3Attachment, Int)] = above.compactMap { name in
            if let i = names.firstIndex(of: name) { names.remove(at: i); return nil }
            return (T3Attachment(name: name, size: nil, picture: true), 0)
        }
        let end = out.utf16.count
        return T3Draft(text: out, attachments: first + placed + lost.map { ($0, end) })
    }

    /// T3 shows a long name with "…" in its middle (`middleTruncateAttachmentName`).
    static func truncated(_ name: String, max: Int = 36) -> String {
        let characters = Array(name)
        guard characters.count > max else { return name }
        let available = max - 1
        let suffix = Swift.min(available - 1, available >= 18 ? 14 : (available + 1) / 2)
        return String(characters.prefix(available - suffix)) + "…" + String(characters.suffix(suffix))
    }
}

extension Clip {
    /// The island's chip for an attachment in T3's field. Its mark stands in for the picture.
    static func fromT3(_ attachment: T3Attachment, at offset: Int) -> Clip {
        Clip(png: Data(), thumbnail: mark(attachment.picture ? "photo" : "doc"), offset: offset, t3: attachment)
    }

    private static func mark(_ symbol: String) -> NSImage {
        NSImage(size: NSSize(width: 48, height: 48), flipped: false) { rect in
            NSColor(white: 1, alpha: 0.12).setFill()
            rect.fill()
            let config = NSImage.SymbolConfiguration(pointSize: 26, weight: .regular)
                .applying(NSImage.SymbolConfiguration(paletteColors: [NSColor(white: 1, alpha: 0.8)]))
            if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(config) {
                let size = image.size
                image.draw(in: NSRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2, width: size.width, height: size.height))
            }
            return true
        }
    }
}
