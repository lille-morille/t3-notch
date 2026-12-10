import AppKit
import Darwin

/// `T3Notch --idle-check [--idle-seconds S]` measures what the app costs while it waits: the
/// island closed, the status dot showing, and no change to the focused chat. It runs the real
/// island and dot on a fake store with 3,000 chats, as many as a Mac with a linked server has
/// (as `--demo` does: no T3, nothing sent, the installed copy keeps running). The focused chat
/// asks a question, so the island keeps its answers. In parts:
///
/// - quiet: nothing changes;
/// - busy: other chats change four times a second, as busy agents in T3 make them do;
/// - focused: the focused chat's agent works, and its row changes four times a second;
/// - pointer: the pointer moves 60 times a second away from the notch, as it does while you
///   work in other apps. A helper process posts the moves at the pointer's own place, so the
///   pointer stays where it is and the posting costs this process nothing.
///
/// It then measures one change of the dot's count (the ear animates), one open and close of
/// the island, and the encoding of all chats as the saved shell of a linked server.
///
/// `--idle-hover` adds a test of "Open on hover" at the end: it moves the real pointer onto the
/// notch and back.
///
/// For each part it prints the CPU time, the wake-ups and how often the closed island and the
/// dot drew their views. It fails (status 1) when the closed island or the dot draws at all
/// while only other chats change, when a moved pointer reaches the app, or when the CPU use
/// goes over the limits below.
@MainActor
enum IdleCheck {
    /// How often each view's body ran. Read only by this check.
    nonisolated(unsafe) static var islandBodies = 0
    nonisolated(unsafe) static var dotBodies = 0
    /// Pointer events that a global monitor brought to the app.
    nonisolated(unsafe) static var globalMouseEvents = 0

    /// CPU limits in percent of one core, for each part.
    static let quietLimit = 0.3
    static let busyLimit = 0.6
    /// CPU limits in milliseconds for one ear change, one open and close, and one save.
    static let earLimit = 60.0
    static let openLimit = 800.0
    /// The island's body runs a few times for an open, not on each frame of its animation.
    static let openBodiesLimit = 10
    /// A peek and its close: the pointer's small one, and the full one of a finished chat.
    static let peekLimit = 400.0
    static let saveLimit = 60.0
    static let chats = 3000

    static var asked: Bool { CommandLine.arguments.contains("--idle-check") }

    private static var seconds: Double {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--idle-seconds"), args.indices.contains(i + 1),
              let s = Double(args[i + 1]), s > 0 else { return 10 }
        return s
    }

    // The objects live for the whole run.
    private static var store: Store?
    private static var panel: PanelController?
    private static var dot: StatusDotController?

    /// Starts the check when asked. True when it runs in place of the app.
    static func startIfAsked() -> Bool {
        if let i = CommandLine.arguments.firstIndex(of: "--idle-post-moves"), CommandLine.arguments.count > i + 1 {
            postMoves(for: Double(CommandLine.arguments[i + 1]) ?? 10)
        }
        guard asked else { return false }
        Store.demo = true
        DispatchQueue.main.async { Task { await run() } }
        return true
    }

    private static func run() async {
        // A pointer that rests on a notch peeks the island, as it should, and the closed parts
        // would measure an open one.
        if NSScreen.screens.contains(where: { NotchHoverSensor.rect(for: $0).map { NSMouseInRect(NSEvent.mouseLocation, $0, false) } ?? false }) {
            print("FAIL: the pointer is on a notch, so the island peeks; move it off and run again")
            exit(1)
        }
        let store = Store()
        let panel = PanelController(store: store)
        let dot = StatusDotController(store: store, ui: panel.ui, onClick: {}, onRightClick: {})
        (self.store, self.panel, self.dot) = (store, panel, dot)
        store.demoConnect()
        store.demoApply(["kind": "snapshot", "snapshot": [
            "snapshotSequence": .number(1), "threads": .array((0..<chats).map { thread($0, tick: 0) }),
            "projects": .array((0..<5).map { .object(["id": .string("p\($0)"), "title": .string("Project \($0)"),
                                                      "workspaceRoot": .string("/tmp/p\($0)")]) }),
        ]])
        store.focusedThreadId = ChatKey.make("demo", "t0")
        // Let the first layout, the dot's entry and the timers' first run pass.
        try? await Task.sleep(for: .seconds(3))
        let length = seconds
        // One long sleep, so the check itself wakes nothing.
        let quiet = await measure(for: length) { try? await Task.sleep(for: .seconds(length)) }
        var tick = 0
        let busy = await measure(for: length) {
            // Four changes a second, each to another chat than the focused one.
            for _ in 0..<4 {
                tick += 1
                store.demoApply(["kind": "thread.updated", "location": "active",
                                 "thread": thread(1 + tick % (chats - 1), tick: tick)])
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        // The focused chat's agent works: its row changes, its status stays "running".
        let focused = await measure(for: length) {
            for _ in 0..<4 {
                tick += 1
                store.demoApply(["kind": "thread.updated", "location": "active", "thread": thread(0, tick: tick, running: true)])
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        let pointer = await measure(for: length) {
            let helper = Process()
            helper.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
            helper.arguments = ["--idle-post-moves", String(length)]
            try? helper.run()
            while helper.isRunning { try? await Task.sleep(for: .milliseconds(250)) }
        }
        var failures: [String] = []
        print(String(format: "visible: dot %@ (%d waiting), island %@, answers kept for %d requests",
                     dot.visibleForCheck ? "showing" : "hidden", store.waitingCount,
                     panel.mode == .hidden ? "closed" : "open", panel.answerRequestsForCheck))
        if store.waitingCount != 3 { failures.append("the dot counts \(store.waitingCount) waiting chats, not 3") }
        if panel.answerRequestsForCheck == 0 { failures.append("the island keeps no answers, so the busy part misses their upkeep") }
        let sensors = panel.hoverSensor.rectsForCheck
        print("hover: sensors over \(sensors.count) notches \(sensors.map { NSStringFromRect($0) }), global mouse monitor \(panel.mouseMonitorForCheck ? "on" : "off")")
        if Settings.expandOnHover, sensors.isEmpty, NSScreen.screens.contains(where: { NotchHoverSensor.rect(for: $0) != nil }) {
            failures.append("open on hover is on, but no notch has a sensor")
        }
        if panel.mouseMonitorForCheck { failures.append("a global mouse monitor runs while the island is closed") }
        print("key tap \(panel.keyTap.isRunning ? "on" : "off")")
        if panel.keyTap.isRunning { failures.append("the key tap runs while the island is closed") }
        for (name, m, limit) in [("quiet", quiet, quietLimit), ("busy", busy, busyLimit), ("focused", focused, busyLimit),
                                 ("pointer", pointer, quietLimit)] {
            print(String(format: "%@: cpu %.2f%% (%.1f ms/s), wake-ups %.1f/s, island bodies %d, dot bodies %d, pointer events %d",
                         name, m.cpu, m.cpu * 10, m.wakeups, m.island, m.dot, m.mouse))
            if m.cpu > limit { failures.append(String(format: "%@ cpu %.2f%% > %.2f%%", name, m.cpu, limit)) }
            if m.island > 0 { failures.append("\(name): the closed island drew \(m.island) times") }
            if m.dot > 0 { failures.append("\(name): the dot drew \(m.dot) times") }
            if m.mouse > 0 { failures.append("\(name): \(m.mouse) pointer moves reached the app") }
        }
        if !dot.visibleForCheck { failures.append("the dot did not show") }
        failures += await costs(store: store, panel: panel, tick: &tick)
        // Last: the island peeks, and the dot makes way for it.
        if CommandLine.arguments.contains("--idle-hover"), let rect = sensors.first {
            if let failure = await hoverTest(rect, panel: panel) { failures.append(failure) }
        }
        if failures.isEmpty {
            print("idle check passed")
            exit(0)
        }
        failures.forEach { print("FAIL: \($0)") }
        exit(1)
    }

    /// What one ear change, one open and close of the island, and one save of the shell cost.
    private static func costs(store: Store, panel: PanelController, tick: inout Int) async -> [String] {
        var failures: [String] = []
        // A chat starts and stops waiting: the count in the ear changes and animates.
        var waits = false
        let ear = await measure(for: 8) {
            waits.toggle()
            tick += 1
            store.demoApply(["kind": "thread.updated", "location": "active", "thread": thread(9, tick: tick, waits: waits)])
            try? await Task.sleep(for: .seconds(2))
        }
        let earMs = ear.cpu * 10 * 2
        // The island opens, settles, closes and settles.
        let open = await measure(for: 8) {
            panel.expand()
            try? await Task.sleep(for: .seconds(1))
            panel.hide()
            try? await Task.sleep(for: .seconds(1))
        }
        let openMs = open.cpu * 10 * 2
        // The pointer's small peek, then a finished chat's full peek: each shows, settles,
        // closes and settles.
        var peeks: [(String, Double, Int)] = []
        for (name, compact) in [("small peek", true), ("full peek", false)] {
            let peek = await measure(for: 8) {
                panel.peek(autoHide: false, compact: compact, cause: "check")
                try? await Task.sleep(for: .seconds(1))
                panel.hide(cause: "check")
                try? await Task.sleep(for: .seconds(1))
            }
            peeks.append((name, peek.cpu * 10 * 2, peek.island))
        }
        // All chats encoded as the saved shell of a linked server is, and read back.
        let rows = Array(store.threads.values)
        let before = cpuSeconds()
        let data = JSON.object(["threads": .array(rows), "projects": []]).encoded()
        let saveMs = (cpuSeconds() - before) * 1000
        let same = (try? JSON.parse(data))?["threads"].array == rows
        print(String(format: "ear: %.1f ms per count change, island bodies %d, dot bodies %d", earMs, ear.island, ear.dot))
        print(String(format: "open: %.1f ms per open and close, island bodies %d", openMs, open.island))
        for (name, ms, bodies) in peeks {
            print(String(format: "%@: %.1f ms per peek and close, island bodies %d", name, ms, bodies))
        }
        print(String(format: "save: %.1f ms for %d chats (%d KB), read back %@", saveMs, rows.count, data.count / 1024,
                     same ? "the same" : "different"))
        if earMs > earLimit { failures.append(String(format: "one ear change costs %.1f ms > %.0f ms", earMs, earLimit)) }
        if openMs > openLimit { failures.append(String(format: "one open and close costs %.1f ms > %.0f ms", openMs, openLimit)) }
        // Four opens in the 8 seconds.
        if open.island > 4 * openBodiesLimit {
            failures.append("the island drew \(open.island / 4) times for one open and close, more than \(openBodiesLimit)")
        }
        for (name, ms, bodies) in peeks {
            if ms > peekLimit { failures.append(String(format: "one %@ and close costs %.1f ms > %.0f ms", name, ms, peekLimit)) }
            if bodies > 4 * openBodiesLimit {
                failures.append("the island drew \(bodies / 4) times for one \(name) and close, more than \(openBodiesLimit)")
            }
        }
        if saveMs > saveLimit { failures.append(String(format: "the save costs %.1f ms > %.0f ms", saveMs, saveLimit)) }
        if !same { failures.append("the saved shell does not read back the same") }
        return failures
    }

    /// `--idle-hover`: puts the pointer on the notch, waits for the island's peek, and puts the
    /// pointer back. It moves the real pointer, so it runs only when asked.
    private static func hoverTest(_ rect: NSRect, panel: PanelController) async -> String? {
        guard let primary = NSScreen.screens.first, let back = CGEvent(source: nil)?.location else { return "no pointer" }
        func move(_ p: CGPoint) {
            CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)?
                .post(tap: .cghidEventTap)
        }
        // CoreGraphics counts y down from the top.
        let y = primary.frame.maxY - rect.midY
        // A slow pass over the notch on the way to a tab under it: no peek.
        for i in 0...20 {
            move(CGPoint(x: rect.minX - 20 + (rect.width + 40) * CGFloat(i) / 20, y: y))
            try? await Task.sleep(for: .milliseconds(40))
        }
        move(CGPoint(x: rect.maxX + 20, y: primary.frame.maxY - rect.minY + 20))
        try? await Task.sleep(for: .milliseconds(600))
        let passed = panel.mode == .hidden
        print("hover: the pointer passed over the notch, island \(passed ? "stayed closed" : "peeked")")
        if !passed {
            panel.hide(cause: "check")
            move(back)
            return "a pointer that passed over the notch opened the island"
        }
        // From the side of the notch onto it, as a hand moves.
        move(CGPoint(x: rect.minX - 40, y: y))
        try? await Task.sleep(for: .milliseconds(100))
        move(CGPoint(x: rect.midX, y: y))
        try? await Task.sleep(for: .milliseconds(800))
        let peeked = panel.mode == .peek
        move(back)
        print("hover: the pointer rested on the notch, island \(peeked ? "peeked" : "stayed closed")")
        return peeked ? nil : "a rest on the notch did not open the island"
    }

    private struct Measure { var cpu: Double; var wakeups: Double; var island: Int; var dot: Int; var mouse: Int }

    /// Runs `step` again and again for `length` seconds and measures the time.
    private static func measure(for length: Double, step: () async -> Void) async -> Measure {
        let start = (Date(), cpuSeconds(), wakeups(), islandBodies, dotBodies, globalMouseEvents)
        let end = start.0.addingTimeInterval(length)
        while Date() < end { await step() }
        let elapsed = Date().timeIntervalSince(start.0)
        return Measure(cpu: (cpuSeconds() - start.1) / elapsed * 100, wakeups: Double(wakeups() - start.2) / elapsed,
                       island: islandBodies - start.3, dot: dotBodies - start.4, mouse: globalMouseEvents - start.5)
    }

    /// The helper: posts a pointer move 60 times a second for `length` seconds, each at the
    /// pointer's place now, so nothing on the screen moves. Then quits.
    private static func postMoves(for length: Double) -> Never {
        let end = Date().addingTimeInterval(length)
        while Date() < end {
            if let at = CGEvent(source: nil)?.location,
               let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: at, mouseButton: .left) {
                move.post(tap: .cghidEventTap)
            }
            usleep(16_667)
        }
        exit(0)
    }

    private static let stamps = ISO8601DateFormatter()

    /// A chat row as T3's shell stream sends it. Its times move with `tick`. Two chats wait for
    /// an approval all the time, and the focused one asks a question, so the dot shows a count.
    /// Chat 3's title has every kind of character that the encoding escapes.
    private static func thread(_ i: Int, tick: Int, running: Bool = false, waits: Bool = false) -> JSON {
        let base = Date().addingTimeInterval(Double(-i * 600 + tick))
        let stamp = stamps.string(from: base)
        return .object([
            "id": .string("t\(i)"), "title": .string(i == 3 ? "Fix \"quotes\"\n\ttab \u{1} back\\slash / é 🚀" : "Chat number \(i)"), "projectId": .string("p\(i % 5)"),
            "providerInstanceId": "claudeAgent", "lineage": ["parentThreadId": .null],
            "createdAt": .string(stamp), "updatedAt": .string(stamp), "latestUserMessageAt": .string(stamp),
            "latestRunStartedAt": .string(stamp), "latestRunCompletedAt": tick % 2 == 0 ? .string(stamp) : .null,
            "status": running ? "running" : i == 0 ? "idle" : (tick % 2 == 0 ? "idle" : "running"),
            "activityRunStatus": running ? "running" : i == 0 ? "idle" : (tick % 2 == 0 ? "idle" : "running"),
            "deletedAt": .null, "archivedAt": .null, "settledAt": i > 40 ? .string(stamp) : .null, "pinnedAt": .null,
            "branch": .null, "opens": ["openedAt": .number(base.timeIntervalSince1970 * 1000)],
            "pendingRuntimeRequest": i == 0 ? ["id": "r0", "kind": "user_input", "blocking": true]
                : i == 5 || i == 7 || waits ? ["id": .string("r\(i)"), "kind": "approval", "blocking": true] : .null,
        ])
    }

    private static func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func s(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1_000_000 }
        return s(usage.ru_utime) + s(usage.ru_stime)
    }

    /// The task's wake-ups so far: from interrupts and from the platform's idle.
    private static func wakeups() -> UInt64 {
        var info = task_power_info()
        var count = mach_msg_type_number_t(MemoryLayout<task_power_info>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_POWER_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return info.task_interrupt_wakeups + info.task_platform_idle_wakeups
    }
}
