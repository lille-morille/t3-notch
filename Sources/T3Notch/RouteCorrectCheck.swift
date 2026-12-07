import AppKit

/// `T3Notch --route-correct-check <wrong thread id> <right thread id> [--note "…"] [--wait s]
/// [--busy "…"]`:
/// runs a wrong-route correction (`RouteCorrection.correct`) against the running T3, as the
/// notice's shortcut does, with no island. It sends the note to the wrong chat (after `--busy`, a
/// long task, so the note queues), waits `--wait`
/// seconds (default 2), corrects it to the right chat, and prints each run's state and the outcome.
/// It sends real messages: use throwaway chats only. It uses the island's session, as the island
/// does at its start. Set `T3NOTCH_ROUTE_EVAL_DIR` to a scratch folder: it logs the send there.
@MainActor
enum RouteCorrectCheck {
    static func runIfAsked() {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--route-correct-check"), args.indices.contains(i + 2) else { return }
        func value(_ flag: String) -> String? {
            args.firstIndex(of: flag).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
        }
        let wrong = args[i + 1], right = args[i + 2]
        let note = value("--note") ?? "Throwaway test of T3 Notch: reply with the single word pong."
        let wait = value("--wait").flatMap(Double.init) ?? 2
        let busy = value("--busy")
        Task { @MainActor in exit(await run(wrong: wrong, right: right, note: note, wait: wait, busy: busy)) }
        RunLoop.main.run()
    }

    static func run(wrong: String, right: String, note: String, wait: Double, busy: String?) async -> Int32 {
        guard ProcessInfo.processInfo.environment["T3NOTCH_ROUTE_EVAL_DIR"] != nil else {
            print("route-correct-check: set T3NOTCH_ROUTE_EVAL_DIR to a scratch folder"); return 2
        }
        // Only where the island was used: `Store` then does what the island does at its start.
        guard Auth.hasToken else { print("route-correct-check: no session; start the island once"); return 1 }
        let store = Store()
        store.start()
        func key(_ id: String) -> String? { store.threads.keys.first { $0 == id || $0.hasSuffix("/" + id) } }
        for _ in 0..<100 where key(wrong) == nil || key(right) == nil { try? await Task.sleep(for: .milliseconds(100)) }
        guard let w = key(wrong), let r = key(right) else { print("route-correct-check: chats not found in T3"); return 1 }
        func states(_ k: String) async -> String {
            let runs = await store.runs(of: k) ?? []
            return runs.suffix(3).map { "\($0["status"].string ?? "?")" }.joined(separator: ",")
        }
        print("before: wrong runs [\(await states(w))], right runs [\(await states(r))]")
        // `--busy`: a long task first, so the note waits in the queue behind its run.
        if let busy {
            guard await store.send(busy, to: w) else { print("route-correct-check: busy send failed"); return 1 }
            try? await Task.sleep(for: .seconds(1.5))
        }
        guard await store.send(note, to: w), let messageId = store.lastSentMessageId else {
            print("route-correct-check: send failed: \(store.lastSendError ?? "?")"); return 1
        }
        let trace = RouteTrace(selection: RouteSelection(jpeg: nil, comment: note), chats: [], signals: RouteCaseSignals(),
                               lastOpened: w)
        let send = RouteLearning.logSend(trace, to: w, title: store.title(of: w) ?? w, messageId: messageId, how: "model",
                                         draft: ChatDraft(text: note), titles: [:])
        try? await Task.sleep(for: .seconds(wait))
        let run = (await store.runs(of: w) ?? []).first { $0["userMessageId"].string == messageId }
        print("sent: the note's run is \(run?["status"].string ?? "not made yet")")
        let out = await RouteCorrection.correct(send, to: r, store: store)
        print("outcome: \(out.summary)")
        try? await Task.sleep(for: .seconds(2))
        print("after: wrong runs [\(await states(w))], right runs [\(await states(r))]")
        return out.resent ? 0 : 1
    }
}
