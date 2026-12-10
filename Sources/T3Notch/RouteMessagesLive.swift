import Foundation

/// `T3Notch --route-messages-live <seconds>`: reads the latest messages of routing's candidate
/// chats from the real servers, with the saved tokens and read-only (`Store.readOnly`), and
/// quits. It waits at most `<seconds>` for the chats to load. Prints counts and times only: no
/// title or message.
@MainActor
enum RouteMessagesLive {
    static func runIfAsked() {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--route-messages-live") else { return }
        let seconds = args.indices.contains(i + 1) ? Double(args[i + 1]) ?? 20 : 20
        Store.readOnly = true
        Task { @MainActor in
            await run(seconds: seconds)
            exit(0)
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds + 60))
            say("gave up")
            exit(1)
        }
        RunLoop.main.run()
    }

    private static func say(_ line: String) {
        print("route-messages-live: \(line)")
        fflush(stdout)
    }

    private static func run(seconds: Double) async {
        guard T3Runtime.current() != nil else { say("T3 is not running here"); return }
        let store = Store()
        store.start()
        let end = Date().addingTimeInterval(seconds)
        var chats: [RouteChat] = []
        while Date() < end {
            let last = store.targetThreadId ?? store.routeIndex.latest(1).first ?? ""
            chats = store.routeCandidates(lastOpened: last)
            if chats.count >= Router.maxChats { break }
            try? await Task.sleep(for: .milliseconds(300))
        }
        // The links' chats come in later; wait a little more for them.
        try? await Task.sleep(for: .seconds(2))
        chats = store.routeCandidates(lastOpened: store.targetThreadId ?? store.routeIndex.latest(1).first ?? "")
        say("\(chats.count) candidates on \(Set(chats.compactMap { $0.key.split(separator: "/").first }).count) servers")
        for round in 1...2 {
            let started = ContinuousClock.now
            await store.routeMessages.refresh(chats, servers: store.routeServers(for: chats)).value
            let ms = Int(((ContinuousClock.now - started).seconds * 1000).rounded())
            let filled = store.routeMessages.fill(chats)
            let lengths = filled.map { $0.lastMessage?.count ?? 0 }
            say("round \(round): \(ms) ms, \(store.routeMessages.count(chats)) of \(chats.count) with a message, "
                + "\(store.routeMessages.hosts(chats).count) with addresses, "
                + "lengths \(lengths.map(String.init).joined(separator: ","))")
        }
        // `--route-messages-out <file>`: each chat's id and message, mode 600, to compare with
        // what the eval reads from T3's database. Private: keep it out of the repo.
        if let i = CommandLine.arguments.firstIndex(of: "--route-messages-out"), CommandLine.arguments.indices.contains(i + 1) {
            let hosts = store.routeMessages.hosts(chats)
            let rows = store.routeMessages.fill(chats).map { c -> [String: Any] in
                ["id": c.key.split(separator: "/").last.map(String.init) ?? c.key, "text": c.lastMessage ?? NSNull(),
                 "at": c.lastMessageAt.map { $0.timeIntervalSince1970 * 1000 } ?? NSNull(),
                 "earlier": c.earlierMessages ?? [], "hosts": hosts[c.key] ?? []]
            }
            let url = URL(fileURLWithPath: CommandLine.arguments[i + 1])
            FileManager.default.createFile(atPath: url.path, contents: try? JSONSerialization.data(withJSONObject: rows),
                                           attributes: [.posixPermissions: 0o600])
            say("wrote \(rows.count) rows")
        }
    }
}
