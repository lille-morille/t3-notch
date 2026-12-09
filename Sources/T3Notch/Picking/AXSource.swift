import AppKit
import ApplicationServices

// The window under a point (window server) and the accessibility chain inside it. Both run
// on the picker's queue only.

/// The front-most window under the point, of any app, T3 Notch's own windows too, but never
/// its overlays (`OwnOverlays`). Normal windows of background-only apps are skipped: they are
/// click-through layers (such as an agent's cursor layer), never something you work in.
///
/// Above the normal windows are the menu bar, the Dock, menu bar items, menus, popovers,
/// notch apps and T3 Notch's status dot. Such a window can be larger than what it shows (the
/// Dock's window covers the screen) and can let clicks through, so for these the window
/// server's own hit test (the system-wide accessibility element) says whose element is there.
final class WindowSource: ChainSource, @unchecked Sendable {
    private let me = ProcessInfo.processInfo.processIdentifier
    private let systemWide = AXUIElementCreateSystemWide()

    private struct Window {
        let pid: pid_t
        let id: CGWindowID
        let layer: Int
        let frame: CGRect
    }

    func refine(_ chain: ElementChain, at p: CGPoint) -> ElementChain {
        guard let (pid, windowID, window) = windowAt(p) else { return ElementChain() }
        return ElementChain(pid: pid, windowID: windowID, window: window, frames: [window], elements: [nil], labels: [nil])
    }

    private func windowAt(_ p: CGPoint) -> (pid_t, CGWindowID?, CGRect)? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return nil }
        // The open island is above every app, and it can be picked as any app can.
        if let island = IslandWindow.current, island.rect.contains(p) { return (me, island.id, island.rect) }
        let overlays = OwnOverlays.ids
        // Over a window of this app, the window server's hit test runs in this app: on the main
        // thread, not this queue (`OwnAccessibility`).
        let ownHere = OwnAccessibility.ownWindow(at: p, in: list)
        // Front first: every window that holds the point and shows something.
        let windows: [Window] = list.compactMap { w in
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t,
                  let n = (w[kCGWindowNumber as String] as? NSNumber).map({ CGWindowID($0.uint32Value) }),
                  !overlays.contains(n),
                  let layer = w[kCGWindowLayer as String] as? Int, layer >= 0,
                  (w[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  let r = CGRect(dictionaryRepresentation: b as CFDictionary), r.contains(p) else { return nil }
            return Window(pid: pid, id: n, layer: layer, frame: r)
        }
        let ownPointer = OwnPointerWindows.ids
        var asked = false
        for w in windows {
            if w.layer == 0 {
                if w.pid != me, NSRunningApplication(processIdentifier: w.pid)?.activationPolicy == .prohibited { continue }
                return (w.pid, w.id, w.frame)
            }
            // T3 Notch's own window above the normal ones: the one that takes the pointer is
            // what a click reaches; one that lets clicks through is passed, as a click passes it.
            if w.pid == me, !asked {
                if ownPointer.contains(w.id) { return (me, w.id, w.frame) }
                continue
            }
            // Ask the window server once; it answers for every window above the normal ones.
            guard !asked else { continue }
            asked = true
            guard let (pid, hit) = OwnAccessibility.run(ownHere, { hitOwner(at: p) }) else { continue }
            if pid == me {
                // T3 Notch's own window, or an overlay that takes the pointer (then the window
                // under it is wanted). Its own windows are in the list; overlays are not.
                let front = windows.prefix { $0.pid == me || $0.layer != 0 }
                guard let own = front.first(where: { $0.pid == me && ownPointer.contains($0.id) })
                        ?? front.first(where: { $0.pid == me }) else { continue }
                return (me, own.id, own.frame)
            }
            // The app's own window here (the Dock, a menu bar item, a menu), else the window
            // that shows its element (the menu bar shows the front app's menus).
            let own = windows.first { $0.pid == pid } ?? w
            // A window over the whole screen whose element here is only that window (the
            // Notification Centre while banners show) shows nothing at the point: the window
            // under it is wanted, as for a click that passes through.
            if own.layer > 0, let screen = screenHolding(own.frame), own.frame.isSame(as: screen),
               let f = frame(of: hit), f.isSame(as: own.frame) { continue }
            return (pid, own.id, own.frame)
        }
        return nil
    }

    /// The display that holds the middle of `r`, in the window list's space (top-left origin).
    /// Display bounds, not `NSScreen`, which belongs to the main thread.
    private func screenHolding(_ r: CGRect) -> CGRect? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16), n: UInt32 = 0
        guard CGGetActiveDisplayList(16, &ids, &n) == .success else { return nil }
        return ids.prefix(Int(n)).map(CGDisplayBounds).first { $0.contains(CGPoint(x: r.midX, y: r.midY)) }
    }

    private func frame(of e: AXUIElement) -> CGRect? {
        var pos: CFTypeRef?, size: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, kAXPositionAttribute as CFString, &pos) == .success,
              AXUIElementCopyAttributeValue(e, kAXSizeAttribute as CFString, &size) == .success,
              let pos, let size else { return nil }
        var o = CGPoint.zero, z = CGSize.zero
        AXValueGetValue(pos as! AXValue, .cgPoint, &o)
        AXValueGetValue(size as! AXValue, .cgSize, &z)
        return CGRect(origin: o, size: z)
    }

    /// The app whose element the window server finds at the point, and that element, or nil
    /// when it does not answer in time.
    private func hitOwner(at p: CGPoint) -> (pid_t, AXUIElement)? {
        AXUIElementSetMessagingTimeout(systemWide, 0.1)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(systemWide, Float(p.x), Float(p.y), &hit) == .success, let hit else { return nil }
        var pid: pid_t = 0
        guard AXUIElementGetPid(hit, &pid) == .success, pid != 0 else { return nil }
        return (pid, hit)
    }
}

/// The accessibility element under the point and its ancestors up to the window.
final class AXSource: ChainSource, @unchecked Sendable {
    private var manualAccessibilityPids = Set<pid_t>()
    /// Apps that did not answer in time, and until when they get no second try.
    private var slowUntil: [pid_t: Date] = [:]
    private let me = ProcessInfo.processInfo.processIdentifier

    /// On T3 Notch's own window, on the main thread (`OwnAccessibility`).
    func refine(_ result: ElementChain, at p: CGPoint) -> ElementChain {
        OwnAccessibility.run(pid: result.pid) { refineHere(result, at: p) }
    }

    private func refineHere(_ result: ElementChain, at p: CGPoint) -> ElementChain {
        let pid = result.pid
        guard pid != 0, Permission.accessibility.isGranted else { return result }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.08)
        if pid != me { turnOnTree(app, pid: pid) }
        // The app may still be building its tree (0.1 to 1 s in Spotify).
        let treeJustOn = treeOnSince[pid].map { Date().timeIntervalSince($0) < 1.2 } ?? false
        var hit: AXUIElement?
        var error = AXUIElementCopyElementAtPosition(app, Float(p.x), Float(p.y), &hit)
        if error == .cannotComplete, slowUntil[pid].map({ $0 < Date() }) ?? true {
            // The first answer of an app can take longer than the timeout. Ask once more with
            // more time, so a still pointer does not stay on the window. An app that is still
            // silent gets no second try for a moment: the highlight must not lag behind it.
            AXUIElementSetMessagingTimeout(app, 0.3)
            error = AXUIElementCopyElementAtPosition(app, Float(p.x), Float(p.y), &hit)
            slowUntil[pid] = error == .cannotComplete ? Date().addingTimeInterval(2) : nil
        }
        guard error == .success, let element = hit else {
            var r = result
            r.treeBuilding = treeJustOn
            return r
        }
        var chain = chain(from: Self.deepest(under: element, at: p), pid: pid, windowID: result.windowID, window: result.window)
        chain.axHit = true
        chain.treeBuilding = treeJustOn
        return chain
    }

    // MARK: Chromium's element tree

    /// How an app is asked to build the element tree of its pages.
    private enum TreeSwitch {
        /// A native app: its tree is always there.
        case none
        /// An Electron app: `AXManualAccessibility`, which it reports as set but never reads back.
        case electron
        /// A Chromium browser or an app on the Chromium Embedded Framework (Spotify): the
        /// switch VoiceOver uses, `AXEnhancedUserInterface`. Such an app rejects the Electron
        /// switch, and shows only one area for the whole page while its tree is off.
        case chromium
    }
    private var switches: [pid_t: TreeSwitch] = [:]
    /// Apps whose `AXEnhancedUserInterface` this session turned on, to turn off at the end:
    /// the switch makes the app keep its tree up to date (more work on busy pages) and can
    /// slow window animations.
    private var turnedOn = Set<pid_t>()
    /// Apps asked about their switch in this session.
    private var asked = Set<pid_t>()
    /// When this session turned each app's switch on.
    private var treeOnSince: [pid_t: Date] = [:]

    /// Asks the app to build its page tree, once per session.
    private func turnOnTree(_ app: AXUIElement, pid: pid_t) {
        guard asked.insert(pid).inserted else { return }
        switch treeSwitch(of: pid) {
        case .none:
            return
        case .electron:
            guard manualAccessibilityPids.insert(pid).inserted else { return }
            AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        case .chromium:
            var value: CFTypeRef?
            let read = AXUIElementCopyAttributeValue(app, "AXEnhancedUserInterface" as CFString, &value)
            guard read == .success, (value as? Bool) == false else { return }
            // Chromium answers that the switch is not settable, but it takes it.
            AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            turnedOn.insert(pid)
            treeOnSince[pid] = Date()
        }
    }

    /// Select mode ends: every switch this session turned on goes off again.
    func restoreTrees() {
        for pid in turnedOn {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.3)
            AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse)
        }
        turnedOn = []
        asked = []
        treeOnSince = [:]
    }

    private func treeSwitch(of pid: pid_t) -> TreeSwitch {
        if let known = switches[pid] { return known }
        var kind = TreeSwitch.none
        if let bundle = NSRunningApplication(processIdentifier: pid)?.bundleURL {
            let frameworks = bundle.appendingPathComponent("Contents/Frameworks")
            let fm = FileManager.default
            let names = (try? fm.contentsOfDirectory(atPath: frameworks.path)) ?? []
            if names.contains("Electron Framework.framework") {
                kind = .electron
            } else if names.contains("Chromium Embedded Framework.framework") {
                kind = .chromium
            } else if names.contains(where: { name in
                name.hasSuffix(".framework") && ((try? fm.contentsOfDirectory(
                    atPath: frameworks.appendingPathComponent(name).appendingPathComponent("Helpers").path)) ?? [])
                    .contains { $0.hasSuffix("Helper (Renderer).app") }
            }) {
                kind = .chromium
            }
        }
        switches[pid] = kind
        return kind
    }

    /// The hit test of an app can stop at a frame that holds another page (a sandboxed frame
    /// in a Chromium app, a web view in a native app) and not look inside it. This goes on
    /// down from the hit: at each level, the smallest child that holds the point.
    private static func deepest(under start: AXUIElement, at p: CGPoint) -> AXUIElement {
        var element = start
        for _ in 0..<10 {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) == .success,
                  let children = value as? [AXUIElement], !children.isEmpty, children.count <= 200 else { break }
            var best: (AXUIElement, CGFloat)?
            for child in children {
                guard let f = frame(of: child), f.contains(p), f.width >= 4, f.height >= 4 else { continue }
                let area = f.width * f.height
                if best.map({ area < $0.1 }) ?? true { best = (child, area) }
            }
            guard let next = best?.0 else { break }
            element = next
        }
        return element
    }

    /// The element and its ancestors up to the window, smallest first, with labels and the
    /// preferred level.
    func chain(from start: AXUIElement, pid: pid_t, windowID: CGWindowID?, window: CGRect) -> ElementChain {
        var element = start
        var frames: [CGRect] = []
        var elements: [AXUIElement?] = []
        var info: [ElementInfo] = []
        var webArea: (AXUIElement, CGRect)?
        var reachedTop = false
        for _ in 0..<14 {
            let role = Self.string(element, kAXRoleAttribute)
            if role == "AXWebArea", webArea == nil, let f = Self.frame(of: element) { webArea = (element, f) }
            if let f = Self.frame(of: element) {
                let r = f.intersection(window)
                if !r.isNull, r.width >= 16, r.height >= 12,
                   frames.last.map({ !$0.isSame(as: r) }) ?? true {
                    frames.append(r)
                    elements.append(element)
                    info.append(ElementInfo(role: role, roleDescription: Self.string(element, kAXRoleDescriptionAttribute),
                                            name: Self.name(of: element)))
                }
            }
            if role == kAXWindowRole as String { reachedTop = true; break }
            guard let next = Self.parent(of: element) else { reachedTop = true; break }
            element = next
        }
        // A deep page element: go on up for the web area and the frames around the point,
        // which the browser extension needs, without adding levels to the chain.
        var outer: [CGRect] = []
        if !reachedTop, webArea == nil {
            for _ in 0..<40 {
                let role = Self.string(element, kAXRoleAttribute)
                if role == kAXWindowRole as String { break }
                if let f = Self.frame(of: element) {
                    if role == "AXWebArea" { webArea = (element, f); break }
                    let r = f.intersection(window)
                    if !r.isNull, r.width >= 16, r.height >= 12, !(outer.last ?? frames.last ?? .null).isSame(as: r) { outer.append(r) }
                }
                guard let next = Self.parent(of: element) else { break }
                element = next
            }
        }
        var labels = info.map(\.label)
        var roles = info.map(\.role)
        let preferred = Self.preferredIndex(info, frames: frames, window: window)
        if frames.last.map({ !$0.isSame(as: window) }) ?? true {
            frames.append(window); elements.append(nil); labels.append("Window"); roles.append(nil)
        }
        var result = ElementChain(pid: pid, windowID: windowID, window: window, frames: frames, elements: elements,
                                  labels: labels, roles: roles, preferred: preferred)
        result.outerFrames = outer
        if let (e, f) = webArea {
            result.webAreaElement = e
            result.webArea = f.intersection(window)
        }
        return result
    }

    /// The previous or next sibling of `element` with a usable frame, and its chain.
    func siblingChain(of element: AXUIElement, direction: Int, pid: pid_t, windowID: CGWindowID?,
                      window: CGRect) -> ElementChain? {
        OwnAccessibility.run(pid: pid) { siblingHere(of: element, direction: direction, pid: pid, windowID: windowID, window: window) }
    }

    private func siblingHere(of element: AXUIElement, direction: Int, pid: pid_t, windowID: CGWindowID?,
                             window: CGRect) -> ElementChain? {
        var parent: CFTypeRef?, children: CFTypeRef?
        // One key press, not a stream of hovers: a busy app gets more time to answer.
        AXUIElementSetMessagingTimeout(element, 0.3)
        guard AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &parent) == .success,
              let par = parent, CFGetTypeID(par) == AXUIElementGetTypeID(),
              { AXUIElementSetMessagingTimeout(par as! AXUIElement, 0.3); return true }(),
              AXUIElementCopyAttributeValue(par as! AXUIElement, kAXChildrenAttribute as CFString, &children) == .success,
              let list = children as? [AXUIElement],
              let start = list.firstIndex(where: { CFEqual($0, element) }) else { return nil }
        var i = start + direction
        while list.indices.contains(i) {
            AXUIElementSetMessagingTimeout(list[i], 0.08)
            if let f = Self.frame(of: list[i])?.intersection(window), !f.isNull, f.width >= 16, f.height >= 12 {
                return chain(from: list[i], pid: pid, windowID: windowID, window: window)
            }
            i += direction
        }
        return nil
    }

    struct ElementInfo {
        let role: String?
        let roleDescription: String?
        let name: String?

        var label: String? {
            let kind = roleDescription.map { $0.prefix(1).uppercased() + $0.dropFirst() }
            switch (kind, name) {
            case let (k?, n?): return "\(k) · \(n)"
            case let (k?, nil): return k
            case let (nil, n?): return n
            default: return nil
            }
        }
    }

    static let controlRoles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXLink", "AXTextField", "AXTextArea", "AXMenuItem",
        "AXPopUpButton", "AXComboBox", "AXSlider", "AXMenuButton", "AXDisclosureTriangle", "AXSearchField",
        "AXTab", "AXCell", "AXRow",
    ]
    static let wrapperRoles: Set<String> = ["AXGroup", "AXUnknown", "AXLayoutItem", "AXSplitGroup", "AXScrollArea"]

    /// The element you most likely mean under the pointer: the nearest control a few levels
    /// up (a click on a button's label means the button), else the smallest element that is
    /// not an unnamed wrapper. Never more than 80% of the window: then the smallest element.
    static func preferredIndex(_ info: [ElementInfo], frames: [CGRect], window: CGRect) -> Int? {
        guard !info.isEmpty else { return nil }
        var pick: Int?
        if let i = info.prefix(4).firstIndex(where: { $0.role.map(controlRoles.contains) ?? false }) {
            pick = i
        } else {
            pick = info.firstIndex { !($0.role.map(wrapperRoles.contains) ?? true) || $0.name != nil }
        }
        guard let i = pick else { return 0 }
        let area = frames[i].width * frames[i].height, windowArea = window.width * window.height
        return windowArea > 0 && area > 0.8 * windowArea ? 0 : i
    }

    /// Text selected in the app in front, as a chain whose first frame is the selection's
    /// bounds. Nil when nothing is selected, the bounds are unknown, or it is a password.
    static func selectionNow() -> ElementChain? {
        guard Permission.accessibility.isGranted, let front = NSWorkspace.shared.frontmostApplication else { return nil }
        return OwnAccessibility.run(pid: front.processIdentifier) { selection(in: front) }
    }

    private static func selection(in front: NSRunningApplication) -> ElementChain? {
        let app = AXUIElementCreateApplication(front.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.1)
        var focused: CFTypeRef?, range: CFTypeRef?, bounds: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let f = focused, CFGetTypeID(f) == AXUIElementGetTypeID() else { return nil }
        let e = f as! AXUIElement
        AXUIElementSetMessagingTimeout(e, 0.1) // a timeout does not carry over from `app`
        guard string(e, kAXRoleAttribute) != "AXSecureTextField", string(e, kAXSubroleAttribute) != "AXSecureTextField",
              let text = string(e, kAXSelectedTextAttribute), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              AXUIElementCopyAttributeValue(e, kAXSelectedTextRangeAttribute as CFString, &range) == .success, let range,
              AXUIElementCopyParameterizedAttributeValue(e, kAXBoundsForRangeParameterizedAttribute as CFString,
                                                         range, &bounds) == .success, let bounds
        else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(bounds as! AXValue, .cgRect, &rect), rect.width >= 2, rect.height >= 2 else { return nil }
        let pid = front.processIdentifier
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]],
              let w = list.first(where: { w in
                  (w[kCGWindowOwnerPID as String] as? pid_t) == pid && (w[kCGWindowLayer as String] as? Int) == 0
                      && (w[kCGWindowBounds as String] as? [String: CGFloat])
                          .flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) }?
                          .contains(CGPoint(x: rect.midX, y: rect.midY)) == true
              }),
              let window = (w[kCGWindowBounds as String] as? [String: CGFloat])
                  .flatMap({ CGRect(dictionaryRepresentation: $0 as CFDictionary) })
        else { return nil }
        // A little air around the text, inside the window.
        let padded = rect.insetBy(dx: -4, dy: -3).intersection(window)
        guard !padded.isNull else { return nil }
        return ElementChain(pid: pid, windowID: (w[kCGWindowNumber as String] as? NSNumber).map { CGWindowID($0.uint32Value) },
                            window: window, frames: [padded, window], elements: [e, nil], labels: ["Selected text", "Window"])
    }

    static func frame(of e: AXUIElement) -> CGRect? {
        var pos: CFTypeRef?, size: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, kAXPositionAttribute as CFString, &pos) == .success,
              AXUIElementCopyAttributeValue(e, kAXSizeAttribute as CFString, &size) == .success,
              let pos, let size else { return nil }
        var origin = CGPoint.zero, extent = CGSize.zero
        guard AXValueGetValue(pos as! AXValue, .cgPoint, &origin),
              AXValueGetValue(size as! AXValue, .cgSize, &extent) else { return nil }
        return CGRect(origin: origin, size: extent)
    }

    /// The title of the window that holds `e`.
    static func windowTitle(of e: AXUIElement?) -> String? {
        guard let e else { return nil }
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, kAXWindowAttribute as CFString, &v) == .success,
              let v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return string(v as! AXUIElement, kAXTitleAttribute).flatMap { $0.isEmpty ? nil : $0 }
    }

    static func parent(of e: AXUIElement) -> AXUIElement? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, kAXParentAttribute as CFString, &v) == .success,
              let v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    static func string(_ e: AXUIElement, _ attr: String) -> String? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, attr as CFString, &v) == .success else { return nil }
        return v as? String
    }

    /// A short name: the title, else the description, else a short text value.
    static func name(of e: AXUIElement) -> String? {
        for attr in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] {
            if let s = string(e, attr)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                return s.count > 40 ? String(s.prefix(39)) + "…" : s
            }
        }
        return nil
    }
}
