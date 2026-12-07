import AppKit
import Darwin

/// `T3Notch --idle-check [--idle-seconds S]` measures what the app costs while it waits: the
/// island closed, the status dot showing, and no change to the focused chat. It runs the real
/// island and dot on a fake store with 300 chats (as `--demo` does: no T3, nothing sent, the
/// installed copy keeps running) in two parts:
///
/// - quiet: nothing changes;
/// - busy: other chats change four times a second, as busy agents in T3 make them do.
///
/// For each part it prints the CPU time, the wake-ups and how often the closed island and the
/// dot drew their views. It fails (status 1) when the closed island or the dot draws at all
/// while only other chats change, or when the CPU use goes over the limits below.
@MainActor
enum IdleCheck {
    /// How often each view's body ran. Read only by this check.
    nonisolated(unsafe) static var islandBodies = 0
    nonisolated(unsafe) static var dotBodies = 0

    /// CPU limits in percent of one core, for each part.
    static let quietLimit = 0.3
    static let busyLimit = 0.6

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
        guard asked else { return false }
        Store.demo = true
        DispatchQueue.main.async { Task { await run() } }
        return true
    }

    private static func run() async {
        let store = Store()
        let panel = PanelController(store: store)
        let dot = StatusDotController(store: store, ui: panel.ui, onClick: {}, onRightClick: {})
        (self.store, self.panel, self.dot) = (store, panel, dot)
        store.demoConnect()
        store.demoApply(["kind": "snapshot", "snapshot": [
            "snapshotSequence": .number(1), "threads": .array((0..<300).map { thread($0, tick: 0) }),
            "projects": .array((0..<5).map { .object(["id": .string("p\($0)"), "title": .string("Project \($0)"),
                                                      "workspaceRoot": .string("/tmp/p\($0)")]) }),
        ]])
        store.focusedThreadId = Store.key("demo", "t0")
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
                                 "thread": thread(1 + tick % 299, tick: tick)])
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        var failures: [String] = []
        print(String(format: "visible: dot %@, island %@", dot.visibleForCheck ? "showing" : "hidden",
                     panel.mode == .hidden ? "closed" : "open"))
        for (name, m, limit) in [("quiet", quiet, quietLimit), ("busy", busy, busyLimit)] {
            print(String(format: "%@: cpu %.2f%% (%.1f ms/s), wake-ups %.1f/s, island bodies %d, dot bodies %d",
                         name, m.cpu, m.cpu * 10, m.wakeups, m.island, m.dot))
            if m.cpu > limit { failures.append(String(format: "%@ cpu %.2f%% > %.2f%%", name, m.cpu, limit)) }
            if m.island > 0 { failures.append("\(name): the closed island drew \(m.island) times") }
            if m.dot > 0 { failures.append("\(name): the dot drew \(m.dot) times") }
        }
        if !dot.visibleForCheck { failures.append("the dot did not show") }
        if failures.isEmpty {
            print("idle check passed")
            exit(0)
        }
        failures.forEach { print("FAIL: \($0)") }
        exit(1)
    }

    private struct Measure { var cpu: Double; var wakeups: Double; var island: Int; var dot: Int }

    /// Runs `step` again and again for `length` seconds and measures the time.
    private static func measure(for length: Double, step: () async -> Void) async -> Measure {
        let start = (Date(), cpuSeconds(), wakeups(), islandBodies, dotBodies)
        let end = start.0.addingTimeInterval(length)
        while Date() < end { await step() }
        let elapsed = Date().timeIntervalSince(start.0)
        return Measure(cpu: (cpuSeconds() - start.1) / elapsed * 100, wakeups: Double(wakeups() - start.2) / elapsed,
                       island: islandBodies - start.3, dot: dotBodies - start.4)
    }

    private static let stamps = ISO8601DateFormatter()

    /// A chat row as T3's shell stream sends it. Its times move with `tick`.
    private static func thread(_ i: Int, tick: Int) -> JSON {
        let base = Date().addingTimeInterval(Double(-i * 600 + tick))
        let stamp = stamps.string(from: base)
        return .object([
            "id": .string("t\(i)"), "title": .string("Chat number \(i)"), "projectId": .string("p\(i % 5)"),
            "providerInstanceId": "claudeAgent", "lineage": ["parentThreadId": .null],
            "createdAt": .string(stamp), "updatedAt": .string(stamp), "latestUserMessageAt": .string(stamp),
            "latestRunStartedAt": .string(stamp), "latestRunCompletedAt": tick % 2 == 0 ? .string(stamp) : .null,
            "status": i == 0 ? "idle" : (tick % 2 == 0 ? "idle" : "running"),
            "activityRunStatus": i == 0 ? "idle" : (tick % 2 == 0 ? "idle" : "running"),
            "deletedAt": .null, "archivedAt": .null, "settledAt": i > 40 ? .string(stamp) : .null, "pinnedAt": .null,
            "branch": .null, "pendingRuntimeRequest": .null,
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
