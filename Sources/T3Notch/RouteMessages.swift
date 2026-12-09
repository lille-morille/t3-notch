import Foundation

/// Each candidate chat's last messages, for routing (`RouteChat.lastMessage`, `earlierMessages`),
/// and the addresses they named, for the `host` signal (`RouteSignals.hosted`).
///
/// T3's shell rows carry `latestVisibleMessage: null`: the thread detail owns the message
/// bodies. So routing reads each candidate's latest message with `orchestration.getThreadProjection`
/// and only its messages, once per change of the chat (its last activity), and keeps it here.
/// Without it the model told the chats apart by title, project and branch only, mostly kept the
/// last opened chat, and the `linked` signal never fired (see scripts/route-eval/README.md).
/// The two messages before the last come from the same read: with them the eval's held-out half
/// went from 73 to 77 of 104 right (scripts/route-eval/README.md).
/// The addresses are not sent: as a list per chat they did not raise the held-out half when T3
/// sends few turns, and the card showed more wrong chats. One chat naming the page's address is a
/// hard match instead.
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
        /// The messages before the last, newest first.
        var earlier: [String] = []
        /// The `host:port` addresses its messages named in the last 2 days, newest first.
        var hosts: [String] = []
    }

    /// By chat key.
    private(set) var entries: [String: Entry] = [:]
    private var loading: [String: Task<Void, Never>] = [:]

    /// The most chats read at once on one server.
    nonisolated static let parallel = 6
    /// The longest a pick waits for loads that are still going.
    nonisolated static let wait: Duration = .milliseconds(400)
    /// The most characters kept of a message, as the eval keeps (`LAST_MESSAGE_CHARS` in generate.py).
    nonisolated static let maxChars = 200
    /// The messages kept per chat, the last one with them (`MESSAGES`).
    nonisolated static let messages = 3
    /// The most addresses kept per chat (`HOSTS`), and how far back they count (`SIGNAL_HOURS`).
    nonisolated static let maxHosts = 6
    nonisolated static let hostWindow: TimeInterval = 48 * 3600
    /// The most entries kept: the 30 candidates of a few lists.
    nonisolated static let maxEntries = 300

    /// The chats with the messages read so far.
    func fill(_ chats: [RouteChat]) -> [RouteChat] {
        chats.map { c in
            guard !c.isNew, let e = entries[c.key] else { return c }
            var c = c
            c.lastMessage = e.text
            c.lastMessageAt = e.at
            c.earlierMessages = e.earlier.isEmpty ? nil : e.earlier
            return c
        }
    }

    /// The addresses each chat's messages named, by chat key, for the `host` signal.
    func hosts(_ chats: [RouteChat]) -> [String: [String]] {
        chats.reduce(into: [:]) { out, c in
            if !c.isNew, let h = entries[c.key]?.hosts, !h.isEmpty { out[c.key] = h }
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
        let read = await Task.detached(priority: .userInitiated) { Self.read(projection, now: Date()) }.value
        entries[key] = Entry(stamp: stamp, text: read.texts.first, at: read.at, earlier: Array(read.texts.dropFirst()),
                             hosts: read.hosts)
        if entries.count > Self.maxEntries {
            for k in entries.sorted(by: { $0.value.stamp < $1.value.stamp }).prefix(entries.count - Self.maxEntries).map(\.key) {
                entries[k] = nil
            }
        }
    }

    /// The latest finished message of the user or the agent, without T3's context chips, as the
    /// eval reads it from T3's database (`last_message` in generate.py).
    nonisolated static func latest(in projection: JSON) -> (text: String, at: Date?)? {
        let r = read(projection, now: Date())
        return r.texts.first.map { ($0, r.at) }
    }

    /// The last `messages` finished messages of the user or the agent, newest first, without T3's
    /// context chips (`last_messages` in generate.py), the time of the last one, and the
    /// `host:port` addresses the messages of the last `hostWindow` named, newest first
    /// (`hosts`: link targets count, as an agent's link to a dev server). T3 sends the messages of
    /// the last 10 user turns only; the eval reads the same (`USER_TURNS`).
    nonisolated static func read(_ projection: JSON, now: Date) -> (texts: [String], at: Date?, hosts: [String]) {
        var rows: [(at: Double, raw: String, notification: Bool)] = []
        for m in projection["messages"].array ?? [] {
            guard let role = m["role"].string, role == "user" || role == "assistant", m["streaming"].bool != true,
                  let at = m["createdAt"].epochMs ?? m["updatedAt"].epochMs, let raw = m["text"].string, !raw.isEmpty else { continue }
            rows.append((at, raw, !m["notification"].isNull))
        }
        rows.sort { $0.at > $1.at }
        var texts: [String] = []
        var at: Date?
        for r in rows where !r.notification {
            let text = stripChips(r.raw)
            guard !text.isEmpty else { continue }
            if texts.isEmpty { at = Date(timeIntervalSince1970: r.at / 1000) }
            texts.append(String(text.prefix(maxChars)))
            if texts.count == messages { break }
        }
        var hosts: [String] = []
        let since = (now.timeIntervalSince1970 - hostWindow) * 1000
        for r in rows where r.at >= since && hosts.count < maxHosts {
            for h in addresses(in: r.raw) where !hosts.contains(h) && hosts.count < maxHosts { hosts.append(h) }
        }
        return (texts, at, hosts)
    }

    /// `host:port` addresses in a text, lowercased, in order (`HOST_PORT` in generate.py). A
    /// `name.ext:1234` with a source file's extension is a file and line, not a server.
    nonisolated static func addresses(in text: String) -> [String] {
        hostPort.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { m in
            guard let h = Range(m.range(at: 1), in: text), let p = Range(m.range(at: 2), in: text) else { return nil }
            let host = text[h].lowercased()
            if host.contains("."), let ext = host.split(separator: ".").last, fileExtensions.contains(String(ext)) { return nil }
            return "\(host):\(text[p])"
        }
    }

    /// `FILE_EXTENSIONS` in generate.py.
    nonisolated static let fileExtensions: Set<String> = [
        "js", "jsx", "ts", "tsx", "mjs", "cjs", "swift", "py", "go", "rs", "rb", "java", "kt", "c", "h", "cc",
        "cpp", "m", "mm", "md", "json", "yaml", "yml", "toml", "css", "scss", "html", "sql", "txt", "lock",
        "plist", "xml", "vue", "svelte", "astro", "log", "sh", "nix", "lua", "php", "cs", "dart", "zig",
    ]

    private nonisolated static let hostPort = try! NSRegularExpression(
        pattern: #"(?<![\w.-])((?:[a-z0-9-]+\.)*[a-z][a-z0-9-]*|\d{1,3}(?:\.\d{1,3}){3}):(\d{4,5})(?!\d)"#,
        options: .caseInsensitive)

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
