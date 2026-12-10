import Foundation

/// `T3Notch --header-live [--titles]`: every place that shows a chat's state, on the real chat
/// lists of this Mac and its linked machines, read-only (`Store.readOnly`), and quits. For each
/// place it prints how many chats the one rule (`Store.chatState`, `Store.shown`) shows other
/// than the rules before it, which it keeps here only to compare. Titles only with
/// `--titles`: they go to the terminal, never to a file.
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

    // MARK: The rules before the one rule, to compare

    private static let runs: Set<String> = ["preparing", "queued", "starting", "running", "waiting"]

    /// The list row's words before: the request, else the run status as it came.
    private static func oldRow(_ t: JSON) -> String? {
        if let request = t["pendingRuntimeRequest"].object {
            return request["kind"]?.string == "user_input" ? "Awaiting Input" : "Pending Approval"
        }
        switch t["activityRunStatus"].string ?? t["status"].string {
        case "preparing", "starting": return "Setting up"
        case "running", "queued": return "Working"
        case "waiting": return "Waiting"
        case "failed": return "Failed"
        default: return nil
        }
    }

    /// The ear's waiting set before: a blocking request on a top-level chat, settled or not.
    private static func oldWaits(_ t: JSON) -> Bool {
        let request = t["pendingRuntimeRequest"]
        return request["id"].string != nil && (request["blocking"].bool ?? true) && Store.listed(t)
    }

    /// The active list before: `settledAt` decided when `settledOverride` was not set.
    private static func oldActive(_ t: JSON, now: Double) -> Bool {
        if let until = t["snoozedUntil"].epochMs, until > now { return false }
        switch t["settledOverride"].string {
        case "settled": return false
        case "unsettled": return true
        default: return t["settledAt"].isNull
        }
    }

    /// The dot for a chat in focus before.
    private static func oldDot(_ t: JSON) -> Store.Indicator {
        if t["pendingRuntimeRequest"]["id"].string != nil {
            return t["pendingRuntimeRequest"]["kind"].string == "user_input" ? .awaitingInput : .needsYou
        }
        let runtime = t["activityRunStatus"].string ?? t["status"].string ?? "idle"
        if runs.contains(runtime) { return .running }
        return runtime == "failed" ? .failed : .idle
    }

    private static func newDot(_ t: JSON) -> Store.Indicator {
        let state = Store.chatState(t)
        if state == .input { return .awaitingInput }
        if state == .approval { return .needsYou }
        return Store.indicator(for: state, t) ?? .idle
    }

    /// The top row's counts before (`f969f60`): settled by `settledAt` too, no usage limit.
    private static func oldCount(_ t: JSON, now: Double) -> String? {
        guard Store.listed(t), !t["pinnedAt"].isNull || oldActive(t, now: now) else { return nil }
        let status = t["status"].string ?? ""
        let tasks = t["pendingBackgroundTasks"].array ?? []
        let parked = status != "failed" && tasks.contains {
            $0["awaited"].bool == true || ["subagent", "background_task"].contains($0["kind"].string ?? "")
        }
        guard !t["latestRunId"].isNull || parked else { return nil }
        let runtime = parked ? "idle" : (t["activityRunStatus"].string ?? status)
        switch runtime {
        case "running" where t["blockedOnThreadWait"].bool == true: return nil
        case "preparing", "queued", "starting", "running", "waiting": return "working"
        case "failed":
            if t["lastErrorClass"].string == "usage_limit" { return nil }
            guard status == "failed" else { return "failed" }
            guard let seen = t["lastVisitedAt"].epochMs else { return "failed" }
            let at = t["latestRunCompletedAt"].epochMs ?? t["latestRunStartedAt"].epochMs ?? t["latestRunRequestedAt"].epochMs
            return at.map { $0 > seen } ?? true ? "failed" : nil
        default: return nil
        }
    }

    private static func newCount(_ t: JSON, now: Double) -> String? {
        guard Store.shown(t, now: now) else { return nil }
        switch Store.chatState(t) {
        case .preparing, .working: return "working"
        case .failed: return "failed"
        default: return nil
        }
    }

    // MARK: Run

    private static func run(titles: Bool) async {
        guard T3Runtime.current() != nil else { say("T3 is not running here"); return }
        let store = Store()
        store.start()
        guard await wait(20, { store.connection == .connected }) else { say("not connected: \(store.connection)"); return }
        _ = await wait(5, { !store.linked.isEmpty })
        _ = await wait(25, { store.linked.values.allSatisfy { $0.state != .connecting } })
        _ = await wait(5, { !store.threads.isEmpty })
        // The lists come in parts: read them once the count has held for 3 s.
        var count = -1, held = Date()
        _ = await wait(40, {
            if store.threads.count != count { count = store.threads.count; held = Date() }
            return Date().timeIntervalSince(held) >= 3
        })
        let machines = store.linked.values.map { "\($0.label) \($0.state)" }.sorted()
        let now = Date().timeIntervalSince1970 * 1000
        let rows = Array(store.threads.values)
        let top = rows.filter(Store.listed)
        say("\(rows.count) chats, \(top.count) top-level; linked: \(machines.isEmpty ? "none" : machines.joined(separator: ", "))")

        func title(_ t: JSON) -> String { t["title"].string ?? "Untitled chat" }
        /// One place: how many chats change, by old → new, with the titles.
        func place(_ name: String, _ chats: [JSON], _ old: (JSON) -> String?, _ new: (JSON) -> String?) {
            var changes: [String: [String]] = [:]
            var before: [String: Int] = [:], after: [String: Int] = [:]
            for t in chats {
                let o = old(t), n = new(t)
                if let o { before[o, default: 0] += 1 }
                if let n { after[n, default: 0] += 1 }
                if o != n { changes["\(o ?? "nothing") → \(n ?? "nothing")", default: []].append(title(t)) }
            }
            func tally(_ d: [String: Int]) -> String {
                d.isEmpty ? "none" : d.sorted { $0.key < $1.key }.map { "\($0.value) \($0.key)" }.joined(separator: ", ")
            }
            let changed = changes.values.reduce(0) { $0 + $1.count }
            say("\(name): \(changed) change. Before: \(tally(before)). After: \(tally(after)).")
            for (change, list) in changes.sorted(by: { $0.value.count > $1.value.count }) {
                var line = "  \(list.count) \(change)"
                if titles { line += ": " + list.sorted().prefix(12).joined(separator: " | ") + (list.count > 12 ? " | …" : "") }
                say(line)
            }
        }

        // The list of chats shows every top-level chat, settled ones below.
        place("list rows", top, oldRow, { Store.chatState($0)?.label.0 })
        place("list section", top, { oldActive($0, now: now) ? "active" : "settled or snoozed" },
              { Store.isActiveRow($0, now: now) ? "active" : "settled or snoozed" })
        // The ear's count and the elsewhere row: the waiting set and what each chat asks.
        place("ear count (waiting set)", rows, { oldWaits($0) ? "waits" : nil }, { Store.waits($0, now: now) ? "waits" : nil })
        place("elsewhere row words", rows.filter { Store.waits($0, now: now) || oldWaits($0) },
              { oldWaits($0) ? ($0["pendingRuntimeRequest"]["kind"].string == "user_input" ? "Question" : "Approve") : nil },
              { Store.waits($0, now: now) ? (Store.chatState($0) == .input ? "Question" : "Approve") : nil })
        // The ear's dot and the title line's glyph, for each chat as if it were the focused one.
        place("dot for a chat in focus", top, { "\(oldDot($0))" }, { "\(newDot($0))" })
        place("top row counts", rows, { oldCount($0, now: now) }, { newCount($0, now: now) })

        // Child chats that ask, rolled up to their parents (`ChildWaits`).
        let asking = rows.filter { ChildWaits.ask($0) != nil }
        let viaChild = top.filter { Store.waitsViaChild($0) && Store.waits($0, now: now) }
        say("child waits: \(asking.count) child chats ask (\(asking.map { ChildWaits.ask($0) ?? "" }.sorted().joined(separator: ", "))); "
            + "\(rows.filter { $0[ChildWaits.requestField].string != nil }.count) chats marked; \(viaChild.count) list rows wait only through a child; "
            + "\(rows.filter { $0[ChildWaits.underParentField].bool == true }.count) delegated tasks show under their parent"
            + (titles && !viaChild.isEmpty ? ": " + viaChild.map(title).sorted().joined(separator: " | ") : ""))
        // Finished chats not seen: the list's check (T3's "Done").
        let done = top.filter { Store.chatState($0) == nil && Store.finishedUnseen($0, shownAt: nil) }
        say("done: \(done.count) list rows show the check, \(done.filter { Store.isActiveRow($0, now: now) }.count) of them in the active list")
        let shown = store.otherCounts(leaving: store.waitingElsewhere.count == 1 ? store.waitingElsewhere.first : nil)
        say("the island shows now: \(shown); the ear counts \(store.waiting.count) waiting")
    }
}
