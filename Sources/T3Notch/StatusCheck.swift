import AppKit
import NotchRouter

/// `T3Notch --status-check <dir>`: puts fake chats in the store and checks the states that the
/// list, the counts and the ear show, against T3's sidebar rules:
///
/// - Child chats (`ChildWaits`): a subagent's approval or user-only question, a chain of
///   subagents, a side chat, a task delegated from another environment, and the cases T3 leaves
///   out (a question the coordinator answers, a provider-native subagent, a child whose run
///   ended). The parent waits and counts once; ⏎ on it opens the child.
/// - Finished chats not seen (`Store.finishedUnseen`, T3's "Done"): a muted check, which goes
///   when T3 or the island shows the chat.
/// - Snoozes that end: the ear's count and the top row's counts change at the end, from one timer.
///
/// It writes `status.txt` and pictures of the list in `<dir>`, and quits. It connects to nothing.
@MainActor
enum StatusCheck {
    static var dir: URL? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--status-check"), args.indices.contains(i + 1) else { return nil }
        return URL(fileURLWithPath: args[i + 1])
    }

    private static var keep: [AnyObject] = []
    private static let stamps = ISO8601DateFormatter()

    static func startIfAsked() -> Bool {
        guard let dir else { return false }
        Store.demo = true
        DispatchQueue.main.async { Task { await run(dir) } }
        return true
    }

    private static func say(_ line: String) {
        print("status-check: \(line)")
        fflush(stdout)
    }

    private static func run(_ dir: URL) async {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        OverlayUIState.remembersDot = false
        let store = Store()
        let panel = PanelController(store: store)
        panel.ui.dotHiddenByUser = false
        let dot = StatusDotController(store: store, ui: panel.ui, onClick: {}, onRightClick: {})
        keep = [store, panel, dot]
        store.demoConnect()
        store.demoApply(["kind": "snapshot", "snapshot": [
            "snapshotSequence": .number(1), "threads": [],
            "projects": [["id": "p0", "title": "Notch", "workspaceRoot": "/tmp/notch"],
                         ["id": "p1", "title": "Router", "workspaceRoot": "/tmp/router"]],
        ]])
        var failures: [String] = []
        failures += await childWaits(store, panel, dir)
        failures += await finishedUnseen(store, panel, dir)
        failures += await snoozeEnds(store)
        failures += await windowRecovery(panel, dot)
        let text = failures.isEmpty ? "status check passed\n" : failures.map { "FAIL: \($0)" }.joined(separator: "\n") + "\n"
        try? text.write(to: dir.appendingPathComponent("status.txt"), atomically: true, encoding: .utf8)
        print(text, terminator: "")
        exit(failures.isEmpty ? 0 : 1)
    }

    // MARK: Fake chats

    /// A chat as T3's shell stream sends it. `status` "idle" is a run that ended ("completed").
    private static func chat(_ id: String, _ title: String, status: String = "idle", minutesAgo: Double = 5,
                             _ more: [String: JSON] = [:]) -> JSON {
        let stamp = JSON.string(stamps.string(from: Date().addingTimeInterval(-minutesAgo * 60)))
        let runs: Set<String> = ["preparing", "starting", "running", "waiting"]
        let status = status == "idle" ? "completed" : status
        var o: [String: JSON] = [
            "id": .string(id), "title": .string(title), "projectId": "p0", "providerInstanceId": "claudeAgent",
            "lineage": ["parentThreadId": .null], "createdAt": stamp, "updatedAt": stamp, "latestUserMessageAt": stamp,
            "latestRunId": .string("run-\(id)"), "latestRunStartedAt": stamp,
            "latestRunCompletedAt": runs.contains(status) ? .null : stamp,
            "status": .string(status), "activityRunStatus": runs.contains(status) ? .string(status) : .null,
            "deletedAt": .null, "archivedAt": .null, "settledAt": .null, "pinnedAt": .null, "branch": .null,
            "pendingRuntimeRequest": .null,
        ]
        o.merge(more) { $1 }
        return .object(o)
    }

    private static func request(_ id: String, _ kind: String, userOnly: Bool = false) -> JSON {
        var o: [String: JSON] = ["id": .string("r-\(id)"), "kind": .string(kind), "blocking": true,
                                 "createdAt": .string(stamps.string(from: Date()))]
        if userOnly { o["userOnly"] = true }
        return .object(o)
    }

    private static func subagent(of parent: String, _ more: [String: JSON] = [:]) -> [String: JSON] {
        ["lineage": ["parentThreadId": .string(parent), "relationshipToParent": "subagent"]].merging(more) { $1 }
    }

    private static func put(_ store: Store, _ t: JSON, env: String = "demo") {
        store.demoApply(["kind": "thread.updated", "location": "active", "thread": t], environmentId: env,
                        label: env == "demo" ? nil : "Server")
    }

    private static func remove(_ store: Store, _ id: String, env: String = "demo") {
        store.demoApply(["kind": "thread.removed", "threadId": .string(id)], environmentId: env)
    }

    private static func key(_ id: String, env: String = "demo") -> String { ChatKey.make(env, id) }

    // MARK: 1. Child chats

    private static func childWaits(_ store: Store, _ panel: PanelController, _ dir: URL) async -> [String] {
        var failures: [String] = []
        let soon = JSON.string(stamps.string(from: Date().addingTimeInterval(3600)))
        let before = JSON.string(stamps.string(from: Date().addingTimeInterval(-60)))
        // The child comes before its parent, as a snapshot may send them.
        put(store, chat("c1", "Subagent: run the tests", status: "running", subagent(of: "p1", ["pendingRuntimeRequest": request("c1", "approval")])))
        put(store, chat("p1", "Ship the release", minutesAgo: 30))
        put(store, chat("p2", "Fix the flaky test", minutesAgo: 31))
        put(store, chat("c2", "Subagent: read the logs", status: "running", subagent(of: "p2", ["pendingRuntimeRequest": request("c2", "user_input")])))
        put(store, chat("p3", "Pick a name", minutesAgo: 32))
        put(store, chat("c3", "Subagent: ask Henrik", status: "running", subagent(of: "p3", ["pendingRuntimeRequest": request("c3", "user_input", userOnly: true)])))
        put(store, chat("p4", "Port the router", minutesAgo: 33))
        put(store, chat("c4", "Subagent: plan", status: "running", subagent(of: "p4")))
        put(store, chat("c5", "Subagent of a subagent", status: "running", subagent(of: "c4", ["pendingRuntimeRequest": request("c5", "approval")])))
        put(store, chat("p6", "Write the docs", minutesAgo: 34))
        put(store, chat("s6", "Side chat", status: "running", ["lineage": ["parentThreadId": "p6", "sideChat": true],
                                                              "pendingRuntimeRequest": request("s6", "user_input")]))
        put(store, chat("p7", "Clean the cache", minutesAgo: 35))
        put(store, chat("c7", "Provider subagent", status: "running", subagent(of: "p7", ["creationSource": "provider",
                                                                                          "pendingRuntimeRequest": request("c7", "approval")])))
        put(store, chat("c7b", "Subagent that ended", subagent(of: "p7", ["pendingRuntimeRequest": request("c7b", "approval")])))
        put(store, chat("p8", "Deploy to the server", minutesAgo: 36))
        put(store, chat("d8", "Delegated: deploy", status: "running", ["delegatedFrom": ["environmentId": "demo", "threadId": "p8"],
                                                                        "pendingRuntimeRequest": request("d8", "approval")]), env: "remote")
        put(store, chat("p9", "Review the branch", minutesAgo: 37))
        for c in ["c9a", "c9b"] {
            put(store, chat(c, "Subagent: review", status: "running", subagent(of: "p9", ["pendingRuntimeRequest": request(c, "approval")])))
        }
        put(store, chat("p10", "Snoozed chat", minutesAgo: 38, ["snoozedUntil": soon, "snoozedAt": before]))
        put(store, chat("c10", "Subagent: migrate", status: "running", subagent(of: "p10", ["pendingRuntimeRequest": request("c10", "approval")])))
        put(store, chat("f1", "Forked orchestrator", minutesAgo: 39,
                        ["lineage": ["parentThreadId": "p1", "relationshipToParent": "fork"]]))
        put(store, chat("wf1", "Workflow step", minutesAgo: 40,
                        ["lineage": ["parentThreadId": "p1", "workflowStep": true]]))
        put(store, chat("w0", "Make the notch calm", status: "running", minutesAgo: 1))
        store.focusedThreadId = key("w0")
        try? await Task.sleep(for: .seconds(0.5))

        let states: [(String, String, Store.ChatState?)] = [
            ("a subagent's approval", "p1", .approval),
            ("a subagent's question the coordinator answers", "p2", nil),
            ("a subagent's question only you can answer", "p3", .input),
            ("a subagent of a subagent: the top chat", "p4", .approval),
            ("a subagent of a subagent: the middle one", "c4", .approval),
            ("a side chat's question", "p6", .input),
            ("a provider-native subagent, and a child whose run ended", "p7", nil),
            ("a task delegated to another environment", "p8", .approval),
            ("two subagents", "p9", .approval),
            ("a snoozed chat whose subagent asks", "p10", .approval),
        ]
        for (name, id, want) in states {
            let got = store.threads[key(id)].flatMap(Store.chatState)
            if got != want { failures.append("child waits, \(name): \(got.map { "\($0)" } ?? "no state") instead of \(want.map { "\($0)" } ?? "no state")") }
        }
        let waiting = Set(["p1", "p3", "p4", "p6", "p8", "p9", "p10"].map { key($0) })
        if Set(store.waiting) != waiting {
            failures.append("child waits, ear count: \(store.waiting.sorted()) instead of \(waiting.sorted())")
        }
        let counts = store.otherCounts()
        if counts.approve != 5 || counts.question != 2 {
            failures.append("child waits, top row: \(counts.approve) to approve and \(counts.question) questions, not 5 and 2")
        }
        let listed = store.sidebarThreads.compactMap { $0["key"].string }
        if listed.contains(key("d8", env: "remote")) { failures.append("child waits: the delegated task has its own row in the list") }
        if listed.contains(where: { $0.contains("/c") || $0.contains("/s6") || $0.contains("/wf1") }) { failures.append("child waits: a child chat has its own row") }
        if !listed.contains(key("f1")) { failures.append("child waits: a forked chat is missing from the list") }
        let searchKeys = store.pickerRows(query: "Forked").compactMap { $0["key"].string }
        if !searchKeys.contains(key("f1")) { failures.append("child waits: a forked chat is missing from ⌘K search") }
        for (parent, child) in [("p1", "c1"), ("p4", "c5"), ("p6", "s6"), ("p8", "d8")] {
            let want = child == "d8" ? key(child, env: "remote") : key(child)
            if store.chatToOpen(key(parent)) != want { failures.append("child waits, ⏎ on \(parent): opens \(store.chatToOpen(key(parent))), not \(want)") }
        }
        if store.chatToOpen(key("w0")) != key("w0") { failures.append("child waits: ⏎ on a chat without a child opens another chat") }
        if store.threads[key("p9")]?[ChildWaits.countField].double != 2 { failures.append("child waits: p9 does not say two children ask") }

        // Pictures: the list with the parents.
        panel.expand(cause: "check")
        try? await Task.sleep(for: .seconds(0.6))
        panel.setPicker(true)
        try? await Task.sleep(for: .seconds(1.2))
        save(panel, dir.appendingPathComponent("1a-child-waits.png"))
        panel.ui.picker.query = "Review"
        try? await Task.sleep(for: .seconds(0.8))
        save(panel, dir.appendingPathComponent("1a-two-children.png"))
        panel.ui.picker.query = ""
        panel.setPicker(false)
        panel.hide(cause: "check")
        try? await Task.sleep(for: .seconds(0.6))

        // Answered: the child's request goes, and so does the parent's wait.
        put(store, chat("c1", "Subagent: run the tests", status: "running", subagent(of: "p1")))
        remove(store, "d8", env: "remote")
        remove(store, "c5")
        try? await Task.sleep(for: .seconds(0.3))
        for id in ["p1", "p4", "c4", "p8"] where store.threads[key(id)].flatMap(Store.chatState) == .approval {
            failures.append("child waits, \(id) after its child's request went: still waits")
        }
        if store.waiting.contains(key("p1")) { failures.append("child waits: p1 still in the ear count after the answer") }
        if store.threads[key("p8")]?[ChildWaits.requestField] != .null { failures.append("child waits: p8 keeps its mark") }
        say("child waits: \(states.count) states, the ear count, the top row, ⏎ and the answer checked")
        for id in ["c1", "p1", "p2", "c2", "p3", "c3", "p4", "c4", "p6", "s6", "p7", "c7", "c7b", "p8", "p9", "c9a", "c9b", "p10", "c10"] {
            remove(store, id)
        }
        return failures
    }

    // MARK: 2. Finished chats not seen

    /// T3's "Done" (`hasUnseenCompletion`): a muted check in place of the time, which goes once
    /// T3 or the island shows the chat.
    private static func finishedUnseen(_ store: Store, _ panel: PanelController, _ dir: URL) async -> [String] {
        var failures: [String] = []
        func at(_ minutesAgo: Double) -> JSON { .string(stamps.string(from: Date().addingTimeInterval(-minutesAgo * 60))) }
        let cases: [(String, JSON, Bool)] = [
            ("a run that ended after T3 showed the chat", chat("f1", "Write the release notes", minutesAgo: 5, ["lastVisitedAt": at(10)]), true),
            ("a run that ended before", chat("f2", "Rename the settings", minutesAgo: 12, ["lastVisitedAt": at(6)]), false),
            ("a chat T3 never showed", chat("f3", "Try the new model", minutesAgo: 7), false),
            ("a stopped run", chat("f4", "Stopped work", minutesAgo: 8, ["status": "interrupted", "lastVisitedAt": at(20)]), false),
            ("an older server, no end time", .object(chat("f5", "Old server chat", minutesAgo: 9, ["lastVisitedAt": at(30)]).object!
                .filter { $0.key != "latestRunCompletedAt" }), true),
            ("a read mark T3 can not read", chat("f6", "Odd read mark", minutesAgo: 10, ["lastVisitedAt": "soon"]), true),
            ("a chat that works", chat("f7", "Busy chat", status: "running", minutesAgo: 11, ["lastVisitedAt": at(30)]), false),
            ("a failure", chat("f8", "Failed chat", status: "failed", minutesAgo: 13, ["lastVisitedAt": at(30)]), false),
        ]
        for (_, t, _) in cases { put(store, t) }
        put(store, chat("w0", "Make the notch calm", status: "running", minutesAgo: 1))
        store.focusedThreadId = key("w0")
        try? await Task.sleep(for: .seconds(0.4))
        // What the row shows (`ThreadRow.trailingStatus`): words first, so one mark per row.
        func unseen(_ id: String) -> Bool {
            guard let t = store.threads[key(id)], Store.chatState(t) == nil else { return false }
            return Store.finishedUnseen(t, shownAt: store.shownInIsland[key(id)])
        }
        for (name, t, want) in cases {
            let id = t["id"].string ?? ""
            if unseen(id) != want { failures.append("done, \(name): \(want ? "no check" : "a check")") }
        }
        panel.expand(cause: "check")
        try? await Task.sleep(for: .seconds(0.6))
        panel.setPicker(true)
        try? await Task.sleep(for: .seconds(1.2))
        save(panel, dir.appendingPathComponent("1b-done.png"))
        // Opened in the island: the check goes, though T3's read mark stays as it was.
        store.focusedThreadId = key("f1")
        try? await Task.sleep(for: .seconds(0.3))
        if unseen("f1") { failures.append("done: the check stays after the island showed the chat") }
        store.focusedThreadId = key("w0")
        // T3 showed it: a newer read mark.
        put(store, chat("f5", "Old server chat", minutesAgo: 9, ["lastVisitedAt": at(0)]))
        try? await Task.sleep(for: .seconds(0.3))
        if unseen("f5") { failures.append("done: the check stays after T3 showed the chat") }
        panel.setPicker(false)
        panel.hide(cause: "check")
        try? await Task.sleep(for: .seconds(0.6))
        for (_, t, _) in cases { remove(store, t["id"].string ?? "") }
        say("done: \(cases.count) cases, a picture, and the check going on an open")
        return failures
    }

    // MARK: 3. Snoozes that end

    /// A snooze ends with no change to the row: the one timer takes the chat back into the ear's
    /// count and the top row's counts at its end, and then waits for the next end.
    private static func snoozeEnds(_ store: Store) async -> [String] {
        var failures: [String] = []
        func at(_ seconds: Double) -> JSON { .string(stamps.string(from: Date().addingTimeInterval(seconds))) }
        let ends = (question: Date().addingTimeInterval(2), work: Date().addingTimeInterval(3.5))
        // A question asked before the snooze stays hidden until the snooze ends, as in T3.
        put(store, chat("z1", "Snoozed question", status: "running", ["snoozedAt": at(-60), "snoozedUntil": .string(stamps.string(from: ends.question)),
                                                                     "pendingRuntimeRequest": ["id": "r-z1", "kind": "user_input", "blocking": true, "createdAt": at(-120)]]))
        put(store, chat("z2", "Snoozed work", status: "running", ["snoozedAt": at(-60), "snoozedUntil": .string(stamps.string(from: ends.work))]))
        put(store, chat("w0", "Make the notch calm", status: "running", minutesAgo: 1))
        store.focusedThreadId = key("w0")
        try? await Task.sleep(for: .seconds(0.2))
        let working = store.otherCounts().working
        if store.waiting.contains(key("z1")) { failures.append("snooze: the snoozed question counts before its end") }
        func near(_ a: Double?, _ b: Date) -> Bool { a.map { abs($0 / 1000 - b.timeIntervalSince1970) < 1 } ?? false }
        if !near(store.snoozeTimerAtForCheck, ends.question) { failures.append("snooze: the timer is not set for the first end") }
        while Date() < ends.question.addingTimeInterval(0.6) { try? await Task.sleep(for: .milliseconds(50)) }
        if !store.waiting.contains(key("z1")) { failures.append("snooze: the ear does not count the question 0.6 s after its snooze ended") }
        if !near(store.snoozeTimerAtForCheck, ends.work) { failures.append("snooze: the timer is not set for the next end") }
        while Date() < ends.work.addingTimeInterval(0.6) { try? await Task.sleep(for: .milliseconds(50)) }
        if store.otherCounts().working != working + 1 { failures.append("snooze: the top row does not count the work 0.6 s after its snooze ended") }
        if store.snoozeTimerAtForCheck != nil { failures.append("snooze: a timer is left with no snooze") }
        for id in ["z1", "z2"] { remove(store, id) }
        say("snooze: the ear and the top row count each chat at its snooze end, one timer at a time")
        return failures
    }

    /// A Space switch or wake can leave a window off screen even if the display
    /// and the chat did not change. Exercise the real panels with no mouse input.
    private static func windowRecovery(_ panel: PanelController, _ dot: StatusDotController) async -> [String] {
        guard panel.mode == .hidden, dot.visibleForCheck else { return ["recovery: expected the closed notch"] }
        let sensor = NotchHoverSensor()
        sensor.setActive(true)
        defer { sensor.setActive(false) }
        let center = NSWorkspace.shared.notificationCenter
        let frame = dot.panelForCheck.frame
        let hits = dot.hitWindowsForCheck.map(\.frame)
        let sensors = sensor.rectsForCheck
        var failures: [String] = []
        for event in [NSWorkspace.screensDidWakeNotification, NSWorkspace.activeSpaceDidChangeNotification] {
            dot.panelForCheck.orderOut(nil)
            dot.hitWindowsForCheck.forEach { $0.orderOut(nil) }
            sensor.windowsForCheck.forEach { $0.orderOut(nil) }
            center.post(name: event, object: NSWorkspace.shared)
            await Task.yield()
            if !dot.panelForCheck.isVisible || dot.panelForCheck.frame != frame { failures.append("recovery: missing dot after \(event.rawValue)") }
            if dot.hitWindowsForCheck.map(\.frame) != hits { failures.append("recovery: missing clicks after \(event.rawValue)") }
            if sensor.rectsForCheck != sensors || sensor.windowsForCheck.contains(where: { !$0.isVisible }) {
                failures.append("recovery: missing hover after \(event.rawValue)")
            }
        }
        panel.ui.dotHiddenByUser = true
        center.post(name: NSWorkspace.screensDidWakeNotification, object: NSWorkspace.shared)
        try? await Task.sleep(for: .milliseconds(100))
        if dot.visibleForCheck || !dot.hitWindowsForCheck.isEmpty { failures.append("recovery: showed a hidden dot") }
        panel.ui.dotHiddenByUser = false
        return failures
    }

    // MARK: Pictures

    /// The island's window from the screen, or as it draws itself without Screen Recording.
    private static func save(_ panel: PanelController, _ url: URL) {
        let capture = Process()
        capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        capture.arguments = ["-x", "-o", "-l", String(panel.panel.windowNumber), url.path]
        if (try? capture.run()) != nil {
            capture.waitUntilExit()
            if capture.terminationStatus == 0, let image = NSImage(contentsOf: url), image.isValid {
                say("saved \(url.lastPathComponent)")
                return
            }
        }
        guard let view = panel.panel.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
        say("saved \(url.lastPathComponent) (drawn, no glass)")
    }
}
