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
/// The loads start at the select start (`RouterSession.init`), on the candidate chats only; a pick
/// waits for the ones still loading at most `RouteMessages.wait`. The parsing runs off the main
/// thread: the main thread sends the requests and keeps the results.
@MainActor
public final class RouteMessages {
    public struct Entry: Sendable {
        /// The chat's last activity when the message was read: a later activity reads it again.
        var stamp: Double
        var text: String?
        var at: Date?
        /// The messages before the last, newest first.
        var earlier: [String] = []
        /// The `host:port` addresses its messages named in the last 2 days, newest first.
        var hosts: [String] = []
        /// The distinctive tokens and word runs of its messages in the last 2 days
        /// (`RouteOrigin.Text`), for the `origin` signal. Never sent.
        var origin = RouteOrigin.Text()
    }

    /// By chat key.
    public private(set) var entries: [String: Entry] = [:]
    private var loading: [String: Task<Void, Never>] = [:]

    /// The most chats read at once on one server.
    nonisolated static let parallel = 6
    /// The longest a pick waits for loads that are still going.
    public nonisolated static let wait: Duration = .milliseconds(400)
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
    public init() {}

    public func fill(_ chats: [RouteChat]) -> [RouteChat] {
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
    public func hosts(_ chats: [RouteChat]) -> [String: [String]] {
        chats.reduce(into: [:]) { out, c in
            if !c.isNew, let h = entries[c.key]?.hosts, !h.isEmpty { out[c.key] = h }
        }
    }

    /// The tokens and word runs of each chat's recent messages, by chat key, for the `origin`
    /// signal.
    public func origin(_ chats: [RouteChat]) -> [String: RouteOrigin.Text] {
        chats.reduce(into: [:]) { out, c in
            if !c.isNew, let t = entries[c.key]?.origin, !t.isEmpty { out[c.key] = t }
        }
    }

    /// How many of `chats` have a message read (for the log).
    public func count(_ chats: [RouteChat]) -> Int {
        chats.filter { !$0.isNew && !(entries[$0.key]?.text ?? "").isEmpty }.count
    }

    /// Reads the latest message of each chat that has none yet or changed since. The task ends
    /// when every load (new or already going) is done.
    @discardableResult
    public func refresh(_ chats: [RouteChat], servers: [String: any RouterServer]) -> Task<Void, Never> {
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
            guard let rpc = servers[env] else { continue }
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

    private func load(_ key: String, id: String, stamp: Double, rpc: any RouterServer) async {
        defer { if loading[key] != nil { loading[key] = nil } }
        let payload: JSON = ["threadId": .string(id), "fields": ["messages"],
                             "acceptPrunedOffWindowMessages": true, "omitCheckpointFiles": true]
        guard let projection = try? await rpc.call("orchestration.getThreadProjection", payload) else { return }
        let read = await Task.detached(priority: .userInitiated) { Self.read(projection, now: Date()) }.value
        entries[key] = Entry(stamp: stamp, text: read.texts.first, at: read.at, earlier: Array(read.texts.dropFirst()),
                             hosts: read.hosts, origin: read.origin)
        if entries.count > Self.maxEntries {
            for k in entries.sorted(by: { $0.value.stamp < $1.value.stamp }).prefix(entries.count - Self.maxEntries).map(\.key) {
                entries[k] = nil
            }
        }
    }

    /// The latest finished message of the user or the agent, without T3's context chips, as the
    /// eval reads it from T3's database (`last_message` in generate.py).
    public nonisolated static func latest(in projection: JSON) -> (text: String, at: Date?)? {
        let r = read(projection, now: Date())
        return r.texts.first.map { ($0, r.at) }
    }

    /// The last `messages` finished messages of the user or the agent, newest first, without T3's
    /// context chips (`last_messages` in generate.py), the time of the last one, and the
    /// `host:port` addresses the messages of the last `hostWindow` named, newest first
    /// (`hosts`: link targets count, as an agent's link to a dev server), and the distinctive
    /// tokens and word runs of the same messages, newest first up to `RouteOrigin.maxChatTokens`
    /// and `maxChatRuns` (`origin`, for content origin; T3's notifications are left out). T3 sends the messages of the last 10 user
    /// turns only; the eval reads the same (`USER_TURNS`).
    public nonisolated static func read(_ projection: JSON, now: Date)
        -> (texts: [String], at: Date?, hosts: [String], origin: RouteOrigin.Text) {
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
        var origin = RouteOrigin.Text()
        for r in rows where r.at >= since && !r.notification {
            let text = stripChips(r.raw)
            if origin.tokens.count < RouteOrigin.maxChatTokens { origin.tokens.formUnion(RouteOrigin.tokens(in: text)) }
            if origin.runs.count < RouteOrigin.maxChatRuns { origin.runs.formUnion(RouteOrigin.runs(in: text)) }
            if origin.tokens.count >= RouteOrigin.maxChatTokens && origin.runs.count >= RouteOrigin.maxChatRuns { break }
        }
        return (texts, at, hosts, origin)
    }

    /// `host:port` addresses in a text, lowercased, in order (`HOST_PORT` in generate.py). A
    /// `name.ext:1234` with a source file's extension is a file and line, not a server.
    public nonisolated static func addresses(in text: String) -> [String] {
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

    public nonisolated static func stripChips(_ text: String) -> String {
        var s = text
        for re in chips {
            s = re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: " ")
        }
        return s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
