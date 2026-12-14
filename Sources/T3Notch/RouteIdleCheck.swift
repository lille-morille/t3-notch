import AppKit

/// `T3Notch --route-idle-check <chats>` measures what routing costs the main thread, on a fake
/// store with that many chats (3,000 is about a Mac with a linked server). No T3, no window, no
/// key from the Keychain, no call that leaves the Mac: the decision call goes to a closed local
/// port and fails at once, and the learned cases and the send log go to a new temporary folder
/// that is removed at the end. The routing settings come from the argument domain; what routing
/// writes to the app's settings (`written`) is put back at the end, so nothing is saved.
///
/// Each round is one select: its start (`RouterSession`), one pick (`capture`) and one send
/// (`send`, `landed`, the send log). Between rounds other chats change, as busy agents make
/// them. It prints the main thread's CPU time per start, pick and send (median, 90th percentile
/// and worst), with the time it was awake (wall time, which a busy Mac stretches). It fails
/// (status 1) when the 90th percentile of the CPU time of any of them is `limit` ms or more (not
/// the worst: the first round makes the caches), when the routing index gives other chats than a
/// pass through every chat (`sameAsFullPass`), or when the fresh-link signal is wrong.
@MainActor
enum RouteIdleCheck {
    static let limit = 5.0
    static let rounds = 20
    /// The settings a select writes: the routing memory and the key's state.
    static let written = ["routeLastPicks", "routeCorrections", "routeKeyState"]

    static func runIfAsked() {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--route-idle-check") else { return }
        guard args.indices.contains(i + 1), let n = Int(args[i + 1]), n > 0 else {
            print("route-idle-check: give the number of chats, as in --route-idle-check 3000"); exit(2)
        }
        Store.demo = true
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("t3notch-route-idle-\(getpid())")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        setenv("T3NOTCH_ROUTE_EVAL_DIR", dir.path, 1)
        UserDefaults.standard.setVolatileDomain([
            "routeSelections": true,
            "routeEndpoint": "http://127.0.0.1:9/decide",
            "routeRules": "When no chat fits the selection, start a new chat: in Project 3 for work things and in "
                + "Project 7 for personal things. Start new work chats with Opus 5.5 at high effort.",
            "routeLastPicks": [[String]](), "routeCorrections": [[String]](),
        ], forName: UserDefaults.argumentDomain)
        RouteKey.testKey = "route-idle-check"
        let domain = Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName
        let before = UserDefaults.standard.persistentDomain(forName: domain) ?? [:]
        Task { @MainActor in
            let code = await run(chats: n)
            try? FileManager.default.removeItem(at: dir)
            RouteSignals.waitForMemory()
            for key in written { UserDefaults.standard.set(before[key], forKey: key) }
            exit(code)
        }
        RunLoop.main.run()
    }

    private static let stamps: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    /// Fake chats on two environments: most on the linked one, as on a Mac with a server. A
    /// chat that an agent works on (`tick` > 0) has its activity now, so it moves to the top of
    /// the candidate list.
    private static func thread(_ i: Int, tick: Int) -> (env: String, row: JSON) {
        let env = i % 4 == 0 ? "demo" : "linked"
        let at = tick > 0 ? Date().addingTimeInterval(Double(tick) / 1000) : Date().addingTimeInterval(Double(-i * 300))
        let stamp = stamps.string(from: at)
        let text = i % 9 == 0 ? "The preview runs at http://fry:4600/board, open it and check the card." :
            "Done. I changed \(i % 7) files and the tests pass; see src/board/view\(i % 13).tsx."
        return (env, .object([
            "id": .string("t\(i)"), "title": .string("Chat number \(i) about part \(i % 37)"),
            "projectId": .string("p\(i % 40)"), "providerInstanceId": "claudeAgent", "lineage": ["parentThreadId": .null],
            "createdAt": .string(stamp), "updatedAt": .string(stamp), "latestUserMessageAt": .string(stamp),
            "latestRunStartedAt": .string(stamp), "latestRunCompletedAt": .string(stamp),
            "status": "idle", "activityRunStatus": "idle", "deletedAt": .null, "archivedAt": .null,
            "settledOverride": i > 200 ? "settled" : .null,
            "settledAt": i > 200 ? .string(stamp) : .null, "pinnedAt": .null, "branch": .string("feat/part-\(i % 37)"),
            "opens": ["openedAt": .number(at.timeIntervalSince1970 * 1000 - 60_000)],
            "latestVisibleMessage": ["text": .string(text), "updatedAt": .string(stamp)],
        ]))
    }

    private static func run(chats n: Int) async -> Int32 {
        let store = Store()
        store.demoConnect()
        var byEnv: [String: [JSON]] = [:]
        for i in 0..<n {
            var t = thread(i, tick: 0)
            if i == 3 || i == 4, case .object(var o) = t.row { o["title"] = " Same title "; t.row = .object(o) }
            byEnv[t.env, default: []].append(t.row)
        }
        let projects: [JSON] = (0..<40).map { .object(["id": .string("p\($0)"), "title": .string("Project \($0)"),
                                                       "workspaceRoot": .string("/tmp/p\($0)")]) }
        for (env, rows) in byEnv {
            store.demoApply(["kind": "snapshot", "snapshot": ["snapshotSequence": .number(1), "threads": .array(rows),
                                                             "projects": .array(projects)]], environmentId: env)
        }
        store.focusedThreadId = ChatKey.make("demo", "t0")
        let effort: JSON = ["id": "effort", "label": "Reasoning", "type": "select", "role": "reasoning",
                            "options": [["id": "low", "label": "Low"], ["id": "high", "label": "High"]]]
        let providers: [JSON] = [["instanceId": "claudeAgent", "enabled": true, "status": "ready", "models": [
            ["slug": "claude-opus-5-5", "name": "Claude Opus 5.5", "shortName": "Opus 5.5",
             "capabilities": ["optionDescriptors": [effort]]]]]]
        for env in ["demo", "linked"] { store.setRouteModelsForCheck(env, providers: providers, rules: Routing.rules) }
        print("route-idle-check: \(store.threads.count) chats, \(projects.count) projects on 2 environments")

        let image = fakeImage()
        let busy = MainBusy()
        var starts: [MainBusy.Sample] = [], picks: [MainBusy.Sample] = [], sends: [MainBusy.Sample] = []
        var tick = 0
        var linkFailure: String?
        // Let the store's first work pass.
        try? await Task.sleep(for: .milliseconds(500))
        for round in 0..<rounds {
            // Busy agents: four other chats change between selects.
            for _ in 0..<4 {
                tick += 1
                let t = thread(1 + (tick * 37) % (n - 1), tick: tick)
                store.demoApply(["kind": "thread.updated", "location": "active", "thread": t.row], environmentId: t.env)
            }
            try? await Task.sleep(for: .milliseconds(100))

            busy.reset()
            guard let route = store.routerSession() else { print("route-idle-check: no routing session"); return 1 }
            route.onState = { _ in }
            try? await Task.sleep(for: .milliseconds(150))
            starts.append(busy.sample)

            busy.reset()
            route.capture(RouterCapture(image: image, app: "Arc", window: "Board - fry", host: "fry:4600", path: "/board",
                                        element: "Card Title; components Card < Board; file src/board/view3.tsx", pickedBy: "element",
                                        shownChat: store.routeShownChat(app: "Arc", window: "Board - fry")))
            try? await Task.sleep(for: .milliseconds(600))
            picks.append(busy.sample)
            // The fresh-link signal, found off the main thread: the candidates whose latest
            // message, at most an hour old, names the page's port.
            let expected = store.routeCandidates(lastOpened: route.lastOpened).filter {
                ($0.lastMessage ?? "").contains("fry:4600") && $0.lastMessageAt.map { -$0.timeIntervalSinceNow <= 3600 } == true
            }.map(\.key).sorted()
            if expected.isEmpty || route.trace?.signals.linked != expected {
                linkFailure = "the fresh links in round \(round) are \(route.trace?.signals.linked ?? []), not \(expected)"
            }

            busy.reset()
            let to = await route.send(note: round % 2 == 0 ? "" : "the title is cut off").value
            store.routeLanded(route.landed(at: to ?? route.lastOpened), at: to ?? route.lastOpened)
            if let t = route.trace {
                let dest = to ?? route.lastOpened
                let titles = Dictionary(t.chats.map { ($0.key, $0.title) }, uniquingKeysWith: { a, _ in a })
                RouteLearning.logSend(t, to: dest, title: store.title(of: dest) ?? "Chat", messageId: nil, how: route.how,
                                      draft: ChatDraft(text: "the title is cut off"), titles: titles)
            }
            try? await Task.sleep(for: .milliseconds(300))
            sends.append(busy.sample)
        }
        busy.stop()
        // The index, kept per changed chat, gives what a pass through every chat gives.
        var failures = sameAsFullPass(store) + settlementChanges() + (linkFailure.map { [$0] } ?? [])
        for (name, v) in [("start", starts), ("pick", picks), ("send", sends)] {
            let cpu = v.map(\.cpu).sorted(), awake = v.map(\.awake).sorted()
            let p90 = cpu[min(cpu.count - 1, cpu.count * 9 / 10)]
            print(String(format: "%@: main thread CPU median %.2f ms, p90 %.2f ms, worst %.2f ms (awake median %.2f ms, worst %.2f ms)",
                         name, cpu[cpu.count / 2], p90, cpu.last ?? 0, awake[awake.count / 2], awake.last ?? 0))
            if p90 >= limit { failures.append(String(format: "a %@ takes %.0f ms or more of the main thread", name, limit)) }
        }
        print(failures.isEmpty ? String(format: "PASS: start, pick and send under %.0f ms of main thread CPU (p90)", limit)
              : "FAIL: " + failures.joined(separator: "; "))
        return failures.isEmpty ? 0 : 1
    }

    /// A cached suggestion must expire without a shell update. A manual selection
    /// and a later return to the active list must still work.
    private static func settlementChanges() -> [String] {
        let store = Store()
        store.demoConnect()
        let now = Date(), stamp = now.timeIntervalSince1970 * 1000
        let current = "demo/current", other = "demo/other"
        let active: JSON = ["id": "current", "title": "Orchestrator", "projectId": "p", "latestUserMessageAt": .number(stamp)]
        var row: [String: JSON] = ["id": "other", "title": "Previous orchestrator", "projectId": "p",
            "latestUserMessageAt": .number(stamp), "settledAt": .number(stamp), "settledOverride": "settled"]
        store.demoApply(["kind": "snapshot", "snapshot": ["snapshotSequence": .number(1), "threads": [active, .object(row)],
            "projects": [["id": "p", "title": "Garden", "workspaceRoot": "/tmp/garden"]]]])
        store.focusedThreadId = current
        var failures: [String] = []
        let recent = store.routeCandidates(lastOpened: current, now: now)
        if recent.last?.key != other || recent.last?.status != "settled" { failures.append("missing fresh follow-up") }
        let later = now.addingTimeInterval(1801)
        if store.routeCandidates(lastOpened: current, now: later).map(\.key) != [current] { failures.append("stale cached route") }
        if store.routeCandidates(lastOpened: other, now: later).first?.key != other { failures.append("lost explicit target") }
        row["settledAt"] = .number(stamp - 3_600_000)
        func update() { store.demoApply(["kind": "thread.updated", "location": "active", "thread": .object(row)]) }
        update()
        let prior = SearchPrior.make(RouterPrior(scores: [other: 1], chosen: [other]))
        if store.pickerRows(query: "", prior: prior).contains(where: { $0["key"].string == other }) {
            failures.append("an old pick revived a settled suggestion")
        }
        if !store.pickerRows(query: "previous", prior: prior).contains(where: { $0["key"].string == other }) {
            failures.append("settled chat missing in text search")
        }
        row["settledOverride"] = .null
        row["settledAt"] = .null
        update()
        if !store.routeCandidates(lastOpened: current).contains(where: { $0.key == other }) { failures.append("lost reactivated chat") }
        return failures
    }

    /// The routing index against passes through every chat, as routing made them before it:
    /// the candidate list, the new-chat projects' order and the chat a T3 Code window names.
    private static func sameAsFullPass(_ store: Store) -> [String] {
        var out: [String] = []
        let rows = store.threads
        for last in [ChatKey.make("demo", "t0"), ChatKey.make("linked", "t1001"), ChatKey.make("linked", "t2999")] {
            func recent(_ t: JSON) -> Double { max(t["opens"]["openedAt"].double ?? 0, Store.activityMs(t) ?? 0) }
            let all = store.sidebarThreads
            // The fixture has more than a full page of active chats. None of
            // the settled rows can displace one, even after a new run.
            var keys = all.filter { $0["key"].string == last }.compactMap { $0["key"].string }
            for t in all.filter({ $0["settledOverride"].string != "settled" }).sorted(by: { recent($0) > recent($1) }) where keys.count < Router.maxChats {
                if let k = t["key"].string, k != last { keys.append(k) }
            }
            if store.routeCandidates(lastOpened: last).map(\.key) != keys { out.append("the candidate list differs for \(last)") }
        }
        var latest: [String: Double] = [:]
        for t in rows.values { latest[Store.projectKey(for: t), default: 0] = max(latest[Store.projectKey(for: t)] ?? 0, Store.activityMs(t) ?? 0) }
        let order = store.projects.values.sorted {
            let (a, b) = (latest[$0["key"].string ?? ""] ?? 0, latest[$1["key"].string ?? ""] ?? 0)
            return a != b ? a > b : ($0["title"].string ?? "") < ($1["title"].string ?? "")
        }.compactMap { $0["key"].string }
        if store.newChatProjects.compactMap({ $0["key"].string }) != order { out.append("the new-chat projects' order differs") }
        // Chats 3 and 4 have one title (see `run`), so their title names no one chat.
        let titles = ["Project 7 / Chat number 7 about part 7", "Chat number 8 about part 8", "Other / Chat number 9 about part 9",
                      "Project 3 / Chat number 3", "Same title", "Project 4 / Same title", "Chat number", ""]
        for title in titles {
            let scan = Store.chat(named: title, in: rows, projectTitle: { store.projectTitle(for: $0) })
            if store.chat(named: title) != scan { out.append("the chat for the window title \"\(title)\" differs") }
        }
        return out
    }

    private static func fakeImage() -> CGImage {
        let ctx = CGContext(data: nil, width: 900, height: 420, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.95, green: 0.95, blue: 0.97, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 900, height: 420))
        ctx.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.9, alpha: 1))
        ctx.fill(CGRect(x: 40, y: 300, width: 500, height: 60))
        return ctx.makeImage()!
    }
}

/// The main thread's time: its CPU time, and the wall time from each wake of its run loop to its
/// next wait (`awake`). Read on the main thread.
@MainActor
private final class MainBusy {
    struct Sample { var cpu: Double; var awake: Double }
    private var cpuAtReset = 0.0
    private var total: Double = 0
    private var woke: CFAbsoluteTime?
    private var observer: CFRunLoopObserver?

    init() {
        let o = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue,
                                                   true, 0) { [weak self] _, activity in
            MainActor.assumeIsolated {
                guard let self else { return }
                let now = CFAbsoluteTimeGetCurrent()
                if activity == .afterWaiting { self.woke = now }
                else if let w = self.woke { self.total += now - w; self.woke = nil }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), o, .commonModes)
        observer = o
    }

    /// Since the last reset, in ms, with the part of the current wake so far.
    var sample: Sample {
        Sample(cpu: Self.cpu() - cpuAtReset, awake: (total + (woke.map { CFAbsoluteTimeGetCurrent() - $0 } ?? 0)) * 1000)
    }
    func reset() { total = 0; woke = CFAbsoluteTimeGetCurrent(); cpuAtReset = Self.cpu() }
    /// The calling thread's CPU time in ms.
    private static func cpu() -> Double {
        var t = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &t)
        return Double(t.tv_sec) * 1000 + Double(t.tv_nsec) / 1_000_000
    }
    func stop() { if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) } }
}
