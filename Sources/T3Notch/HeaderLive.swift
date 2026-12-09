import Foundation

/// `T3Notch --header-live [--titles]`: the island's top-row counts (`Store.otherCounts`) on the
/// real chat lists of this Mac and its linked machines, read-only (`Store.readOnly`), and quits.
/// For each state it prints how many chats count, and for the chats that a looser rule would
/// count (any failed run, any run, any finished run never opened since) why they do not. Titles
/// only with `--titles`: they go to the terminal, never to a file.
@MainActor
enum HeaderLive {
    static func runIfAsked() {
        guard CommandLine.arguments.contains("--header-live") else { return }
        Store.readOnly = true
        Task { @MainActor in
            await run(titles: CommandLine.arguments.contains("--titles"))
            exit(0)
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(90))
            say("gave up after 90 s")
            exit(1)
        }
        RunLoop.main.run()
    }

    private static func say(_ line: String) {
        print("header-live: \(line)")
        fflush(stdout)
    }

    private static func wait(_ seconds: Double, _ ok: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if ok() { return true }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return ok()
    }

    private static func run(titles: Bool) async {
        guard T3Runtime.current() != nil else { say("T3 is not running here"); return }
        let store = Store()
        store.start()
        guard await wait(20, { store.connection == .connected }) else { say("not connected: \(store.connection)"); return }
        _ = await wait(5, { !store.linked.isEmpty })
        _ = await wait(25, { store.linked.values.allSatisfy { $0.state != .connecting } })
        _ = await wait(5, { !store.threads.isEmpty })
        try? await Task.sleep(for: .seconds(2))
        let machines = store.linked.values.map { "\($0.label) \($0.state)" }.sorted()
        say("\(store.threads.count) chats; linked: \(machines.isEmpty ? "none" : machines.joined(separator: ", "))")

        let now = Date().timeIntervalSince1970 * 1000
        let waits = Set(store.waiting)
        var counted: [String: [String]] = [:]
        // Why each chat a looser rule would count does not count, by state.
        var skipped: [String: [String: Int]] = [:]
        func title(_ t: JSON) -> String { t["title"].string ?? "Untitled chat" }
        func why(_ t: JSON) -> String {
            if !t["archivedAt"].isNull { return "archived" }
            if !t["deletedAt"].isNull { return "deleted" }
            if !t["lineage"]["parentThreadId"].isNull { return "child of another chat" }
            if t["pinnedAt"].isNull && !Store.isActiveRow(t, now: now) {
                if let until = t["snoozedUntil"].epochMs, until > now { return "snoozed" }
                return "settled"
            }
            if t["lastErrorClass"].string == "usage_limit" { return "usage limit" }
            if t["latestRunId"].isNull { return "never ran" }
            return "seen since, or T3 shows it otherwise"
        }
        for (key, t) in store.threads {
            if waits.contains(key) {
                counted[store.asks(key) == "Question" ? "question" : "approve", default: []].append(title(t))
                continue
            }
            let state = Store.headerState(t, now: now)
            switch state {
            case .working: counted["working", default: []].append(title(t))
            case .failed: counted["failed", default: []].append(title(t))
            case nil: break
            }
            let runtime = t["activityRunStatus"].string ?? t["status"].string ?? ""
            if state != .failed, runtime == "failed" || t["status"].string == "failed" {
                skipped["failed", default: [:]][why(t), default: 0] += 1
            }
            if state != .working, ["preparing", "queued", "starting", "running", "waiting"].contains(runtime) {
                skipped["working", default: [:]][why(t), default: 0] += 1
            }
            if let done = t["latestRunCompletedAt"].epochMs, let seen = t["lastVisitedAt"].epochMs, done > seen {
                skipped["done, never opened since (no longer counted)", default: [:]][why(t), default: 0] += 1
            }
        }
        // What the island shows: the focused chat and the one the elsewhere row names are left out.
        let shown = store.otherCounts(leaving: store.waitingElsewhere.count == 1 ? store.waitingElsewhere.first : nil)
        say("the island shows: \(shown)")
        for state in ["question", "approve", "failed", "working"] {
            let list = counted[state] ?? []
            say("\(state): \(list.count) chats" + (titles && !list.isEmpty ? ": " + list.sorted().joined(separator: " | ") : ""))
        }
        for (state, reasons) in skipped.sorted(by: { $0.key < $1.key }) {
            let parts = reasons.sorted { $0.value > $1.value }.map { "\($0.value) \($0.key)" }
            say("not counted as \(state): " + parts.joined(separator: ", "))
        }
    }
}
