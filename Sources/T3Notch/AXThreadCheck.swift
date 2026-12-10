import AppKit
import ApplicationServices

/// `T3Notch --ax-thread-check <dir>`: shows the ear (island closed) and then the open island on
/// a fake chat, and calls the app's accessibility API from a background thread, as the app's
/// own Accessibility calls do (the crash in `EarHitView.accessibilityRole`, see
/// `OwnAccessibility`): at every view of every window that shows (`pass`). It passes when the
/// app is still alive at the end and the ear still says what it is. It writes `ax-thread.txt`
/// in `<dir>` and quits.
@MainActor
enum AXThreadCheck {
    static var dir: URL? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--ax-thread-check"), args.indices.contains(i + 1) else { return nil }
        return URL(fileURLWithPath: args[i + 1])
    }

    private static var keep: [AnyObject] = []

    static func startIfAsked() -> Bool {
        guard let dir else { return false }
        Store.demo = true
        DispatchQueue.main.async { Task { await run(dir) } }
        return true
    }

    private static func say(_ line: String) {
        print("ax-thread-check: \(line)")
        fflush(stdout)
    }

    private static func run(_ dir: URL) async {
        OverlayUIState.remembersDot = false
        let store = Store()
        let panel = PanelController(store: store)
        panel.ui.dotHiddenByUser = false
        let dot = StatusDotController(store: store, ui: panel.ui, onClick: {}, onRightClick: {})
        keep = [store, panel, dot]
        store.demoConnect()
        let stamp = JSON.string(ISO8601DateFormatter().string(from: Date()))
        store.demoApply(["kind": "snapshot", "snapshot": [
            "snapshotSequence": .number(1),
            "threads": [[
                "id": "t0", "title": "Make the notch calm", "projectId": "p0", "providerInstanceId": "claudeAgent",
                "lineage": ["parentThreadId": .null], "createdAt": stamp, "updatedAt": stamp, "latestUserMessageAt": stamp,
                "latestRunStartedAt": stamp, "latestRunCompletedAt": .null, "latestRunId": "run0",
                "status": "running", "activityRunStatus": "running", "deletedAt": .null, "archivedAt": .null,
                "settledAt": .null, "pinnedAt": .null, "branch": .null, "pendingRuntimeRequest": .null,
            ]],
            "projects": [["id": "p0", "title": "Project", "workspaceRoot": "/tmp/p0"]],
        ]])
        store.focusedThreadId = ChatKey.make("demo", "t0")
        try? await Task.sleep(for: .seconds(1.5))
        say("Accessibility \(AXIsProcessTrusted() ? "granted" : "not granted")")

        // Closed: the ear and its hit windows, where select mode crashed. Open: the island.
        var failures: [String] = []
        let closed = await pass("closed")
        guard let ear = closed.ear else { return finish(dir, ["no ear view: the ear did not show"]) }
        panel.expand(cause: "check")
        try? await Task.sleep(for: .seconds(1.5))
        _ = await pass("open")
        let role = ear.accessibilityRole(), label = ear.accessibilityLabel()
        if role != .button { failures.append("the ear's role is \(role.map { $0.rawValue } ?? "none"), not a button") }
        if (label ?? "").isEmpty { failures.append("the ear has no words") }
        say("the ear: \(role?.rawValue ?? "no role"), \"\(label ?? "")\"")
        finish(dir, failures)
    }

    /// The accessibility methods that AppKit asks a view for in a hit test.
    private nonisolated static let asked = ["isAccessibilityElement", "accessibilityRole", "accessibilityRoleDescription",
                                            "accessibilityLabel", "accessibilityTitle", "accessibilityHelp", "accessibilityValue",
                                            "accessibilityChildren", "accessibilityParent", "accessibilityIdentifier"]

    /// A class of this app that answers one of `asked` itself (not SwiftUI's or AppKit's code).
    private static func overrides(_ o: NSObject) -> Bool {
        let cls: AnyClass = type(of: o)
        guard Bundle(for: cls) == Bundle.main, let parent = class_getSuperclass(cls) else { return false }
        return (asked + ["accessibilityHitTest:", "accessibilityPerformPress"]).contains { name in
            let sel = NSSelectorFromString(name)
            return class_getInstanceMethod(cls, sel) != class_getInstanceMethod(parent, sel)
        }
    }

    /// One pass over the windows that show now, from a background thread. Every view is reached
    /// through the entry points an Accessibility call into this app takes (`OwnAccessibility`):
    /// the app's hit test, the AX API on this app and system-wide, and select mode's sources,
    /// each at the view's middle. The app's own overrides get every method directly too. Views
    /// of AppKit and SwiftUI do not: SwiftUI's hosting view stops the app off the main thread
    /// itself, which is why every call into the app goes to the main thread.
    private static func pass(_ name: String) async -> (calls: Int, ear: NSView?) {
        let windows = NSApp.windows.filter(\.isVisible)
        var views: [NSView] = []
        func walk(_ v: NSView) { views.append(v); v.subviews.forEach(walk) }
        for w in windows { if let root = w.contentView?.superview ?? w.contentView { walk(root) } }
        let primaryTop = NSScreen.screens.first?.frame.maxY ?? 0
        // Each view's middle on the screen: in AppKit's coordinates, and top-left for the AX API.
        let middles: [NSPoint] = views.compactMap { v in
            guard let w = v.window, !v.bounds.isEmpty else { return nil }
            let r = w.convertToScreen(v.convert(v.bounds, to: nil))
            return NSPoint(x: r.midX, y: r.midY)
        }
        let topLeft = middles.map { CGPoint(x: $0.x, y: primaryTop - $0.y) }
        let own = views.filter(overrides)
        let ear = views.first { String(describing: type(of: $0)).contains("EarHitView") }

        nonisolated(unsafe) let (ownViews, app) = (own, NSApp!)
        let calls = await withCheckedContinuation { (done: CheckedContinuation<Int, Never>) in
            DispatchQueue(label: "t3notch.ax-thread-check", qos: .userInteractive).async {
                var calls = 0
                for v in ownViews {
                    for name in asked { calls += send(v, name) }
                    if String(describing: type(of: v)).contains("EarHitView") { calls += send(v, "accessibilityPerformPress") }
                }
                let me = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
                let systemWide = AXUIElementCreateSystemWide()
                AXUIElementSetMessagingTimeout(me, 1)
                AXUIElementSetMessagingTimeout(systemWide, 1)
                let window = WindowSource(), elements = AXSource()
                for (p, q) in zip(middles, topLeft) {
                    calls += hitTest(app, p)
                    var hit: AXUIElement?
                    _ = AXUIElementCopyElementAtPosition(me, Float(q.x), Float(q.y), &hit)
                    _ = AXUIElementCopyElementAtPosition(systemWide, Float(q.x), Float(q.y), &hit)
                    _ = elements.refine(window.refine(ElementChain(), at: q), at: q)
                    calls += 3
                }
                done.resume(returning: calls)
            }
        }
        say("\(name): \(windows.count) windows, \(views.count) views (\(own.count) with their own accessibility), "
            + "ear \(ear == nil ? "not shown" : "shown"), \(calls) calls from a background thread")
        return (calls, ear)
    }

    private static func finish(_ dir: URL, _ failures: [String]) {
        let text = failures.isEmpty ? "ax thread check passed\n" : failures.map { "FAIL: \($0)" }.joined(separator: "\n") + "\n"
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? text.write(to: dir.appendingPathComponent("ax-thread.txt"), atomically: true, encoding: .utf8)
        print(text, terminator: "")
        exit(failures.isEmpty ? 0 : 1)
    }

    /// Sends `name` (no arguments) to `o` as AppKit's accessibility code does, past Swift's
    /// isolation, from whatever thread this is. 1 if `o` answers it.
    private nonisolated static func send(_ o: NSObject, _ name: String) -> Int {
        let sel = NSSelectorFromString(name)
        guard o.responds(to: sel) else { return 0 }
        typealias Call = @convention(c) (NSObject, Selector) -> UnsafeRawPointer?
        _ = unsafeBitCast(o.method(for: sel), to: Call.self)(o, sel)
        return 1
    }

    private nonisolated static func hitTest(_ o: NSObject, _ p: NSPoint) -> Int {
        let sel = NSSelectorFromString("accessibilityHitTest:")
        guard o.responds(to: sel) else { return 0 }
        typealias Call = @convention(c) (NSObject, Selector, NSPoint) -> UnsafeRawPointer?
        _ = unsafeBitCast(o.method(for: sel), to: Call.self)(o, sel, p)
        return 1
    }
}
