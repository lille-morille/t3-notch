import Foundation

/// Each candidate chat's latest message, for routing (`RouteChat.lastMessage`).
///
/// T3's shell rows carry `latestVisibleMessage: null`: the thread detail owns the message
/// bodies. So routing reads each candidate's latest message with `orchestration.getThreadProjection`
/// and only its messages, once per change of the chat (its last activity), and keeps it here.
/// Without it the model told the chats apart by title, project and branch only, mostly kept the
/// last opened chat, and the `linked` signal never fired (see scripts/route-eval/README.md).
///
/// The loads start at the select start (`RouteSession.init`), on the candidate chats only; a pick
/// waits for the ones still loading at most `RouteMessages.wait`. The parsing runs off the main
/// thread: the main thread sends the requests and keeps the results.
@MainActor
final class RouteMessages {
    struct Entry: Sendable {
        /// The chat's last activity when the message was read: a later activity reads it again.
        var stamp: Double
        var text: String?
        var at: Date?
    }

    /// By chat key.
    private(set) var entries: [String: Entry] = [:]
    private var loading: [String: Task<Void, Never>] = [:]

    /// The most chats read at once on one server.
    nonisolated static let parallel = 6
    /// The longest a pick waits for loads that are still going.
    nonisolated static let wait: Duration = .milliseconds(400)
    /// The most characters kept, as the eval keeps (`LAST_MESSAGE_CHARS` in generate.py).
    nonisolated static let maxChars = 200
    /// The most entries kept: the 30 candidates of a few lists.
    nonisolated static let maxEntries = 300

    /// The chats with the messages read so far.
    func fill(_ chats: [RouteChat]) -> [RouteChat] {
        chats.map { c in
            guard !c.isNew, let e = entries[c.key] else { return c }
            var c = c
            c.lastMessage = e.text
            c.lastMessageAt = e.at
            return c
        }
    }

    /// How many of `chats` have a message read (for the log).
    func count(_ chats: [RouteChat]) -> Int {
        chats.filter { !$0.isNew && !(entries[$0.key]?.text ?? "").isEmpty }.count
    }

    /// Reads the latest message of each chat that has none yet or changed since. The task ends
    /// when every load (new or already going) is done.
    @discardableResult
    func refresh(_ chats: [RouteChat], store: Store?) -> Task<Void, Never> {
        var waits: [Task<Void, Never>] = []
        var due: [String: [(key: String, id: String, stamp: Double)]] = [:]
        for c in chats where !c.isNew {
            let stamp = c.activityAt?.timeIntervalSince1970 ?? 0
            if let e = entries[c.key], e.stamp >= stamp { continue }
            if let t = loading[c.key] { waits.append(t); continue }
            guard let i = c.key.firstIndex(of: "/") else { continue }
            due[String(c.key[..<i]), default: []].append((c.key, String(c.key[c.key.index(after: i)...]), stamp))
        }
        for (env, list) in due {
            guard let rpc = store?.rpc(for: env) else { continue }
            // `parallel` requests at a time on each server.
            let workers = (0..<min(Self.parallel, list.count)).map { w in
                Task { [weak self] in
                    for i in stride(from: w, to: list.count, by: Self.parallel) {
                        await self?.load(list[i].key, id: list[i].id, stamp: list[i].stamp, rpc: rpc)
                    }
                }
            }
            let task = Task { for w in workers { await w.value } }
            for item in list { loading[item.key] = task }
            waits.append(task)
        }
        return Task { for t in waits { await t.value } }
    }

    private func load(_ key: String, id: String, stamp: Double, rpc: RPCClient) async {
        defer { if loading[key] != nil { loading[key] = nil } }
        let payload: JSON = ["threadId": .string(id), "fields": ["messages"],
                             "acceptPrunedOffWindowMessages": true, "omitCheckpointFiles": true]
        guard let projection = try? await rpc.call("orchestration.getThreadProjection", payload) else { return }
        let latest = await Task.detached(priority: .userInitiated) { Self.latest(in: projection) }.value
        entries[key] = Entry(stamp: stamp, text: latest?.text, at: latest?.at)
        if entries.count > Self.maxEntries {
            for k in entries.sorted(by: { $0.value.stamp < $1.value.stamp }).prefix(entries.count - Self.maxEntries).map(\.key) {
                entries[k] = nil
            }
        }
    }

    /// The latest finished message of the user or the agent, without T3's context chips, as the
    /// eval reads it from T3's database (`last_message` in generate.py).
    nonisolated static func latest(in projection: JSON) -> (text: String, at: Date?)? {
        var best: (text: String, at: Double)?
        for m in projection["messages"].array ?? [] {
            guard let role = m["role"].string, role == "user" || role == "assistant",
                  m["streaming"].bool != true, m["notification"].isNull,
                  let at = m["createdAt"].epochMs ?? m["updatedAt"].epochMs, at > (best?.at ?? -1) else { continue }
            let text = stripChips(m["text"].string ?? "")
            guard !text.isEmpty else { continue }
            best = (text, at)
        }
        return best.map { (String($0.text.prefix(maxChars)), Date(timeIntervalSince1970: $0.at / 1000)) }
    }

    private nonisolated static let chips: [NSRegularExpression] = [
        #"<selected-ui[^>]*>.*?</selected-ui>"#,
        #"!?\[[^\]]*\]\(t3-context://[^)]*\)"#,
        // T3 writes this in place of a message that is only pictures: not the user's words.
        #"\[User attached one or more files without additional text\.[^\]]*\]"#,
    ].compactMap { try? NSRegularExpression(pattern: $0, options: .dotMatchesLineSeparators) }

    nonisolated static func stripChips(_ text: String) -> String {
        var s = text
        for re in chips {
            s = re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: " ")
        }
        return s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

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
            chats = RouteSession.chats(store, lastOpened: last)
            if chats.count >= Routing.maxChats { break }
            try? await Task.sleep(for: .milliseconds(300))
        }
        // The links' chats come in later; wait a little more for them.
        try? await Task.sleep(for: .seconds(2))
        chats = RouteSession.chats(store, lastOpened: store.targetThreadId ?? store.routeIndex.latest(1).first ?? "")
        say("\(chats.count) candidates on \(Set(chats.compactMap { $0.key.split(separator: "/").first }).count) servers")
        for round in 1...2 {
            let started = ContinuousClock.now
            await store.routeMessages.refresh(chats, store: store).value
            let ms = Int(((ContinuousClock.now - started).seconds * 1000).rounded())
            let filled = store.routeMessages.fill(chats)
            let lengths = filled.map { $0.lastMessage?.count ?? 0 }
            say("round \(round): \(ms) ms, \(store.routeMessages.count(chats)) of \(chats.count) with a message, "
                + "lengths \(lengths.map(String.init).joined(separator: ","))")
        }
        // `--route-messages-out <file>`: each chat's id and message, mode 600, to compare with
        // what the eval reads from T3's database. Private: keep it out of the repo.
        if let i = CommandLine.arguments.firstIndex(of: "--route-messages-out"), CommandLine.arguments.indices.contains(i + 1) {
            let rows = store.routeMessages.fill(chats).map { c -> [String: Any] in
                ["id": c.key.split(separator: "/").last.map(String.init) ?? c.key, "text": c.lastMessage ?? NSNull(),
                 "at": c.lastMessageAt.map { $0.timeIntervalSince1970 * 1000 } ?? NSNull()]
            }
            let url = URL(fileURLWithPath: CommandLine.arguments[i + 1])
            FileManager.default.createFile(atPath: url.path, contents: try? JSONSerialization.data(withJSONObject: rows),
                                           attributes: [.posixPermissions: 0o600])
            say("wrote \(rows.count) rows")
        }
    }
}
