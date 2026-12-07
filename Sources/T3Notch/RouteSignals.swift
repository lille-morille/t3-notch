import Foundation

/// The words for facts that tie a chat to a screen selection, as a chat line's `evidence`.
enum RouteEvidence {
    static func port(_ port: String) -> String { "its messages named port \(port) of the selected page in the last 2 days" }
    static func file(_ file: String) -> String { "its messages named the selected element's file \(file) in the last 2 days" }
    static let t3Window = "it is the chat shown in the T3 Code window the selection is in"
    static func lastPick(page: Bool) -> String { "it got the last selection from this \(page ? "page" : "window")" }
    static func corrected(page: Bool) -> String {
        "the user moved a selection from this \(page ? "page" : "window") to this chat by hand before"
    }
    static let linked = "its latest message, less than an hour ago, links to the selected page"
}

/// Facts found at capture time that tie a chat to the selection, before the model is asked:
/// - a chat whose messages named the page's port (a dev server it started) or the selected
///   element's source file in the last 2 days, from T3's message search on each environment;
/// - the chat a T3 Code window shows, when the selection is in that window;
/// - the chat that got the last selection from the same page or window (kept on this Mac).
/// They go to the model as each chat's `evidence`. The T3 Code window is also a hard match: the
/// selection goes to that chat at once, with no call (right in 13 of 13 eval cases). A port or a
/// file is not: a selection of a dev server page can be for another chat, such as one that
/// works on T3 Notch itself.
@MainActor
enum RouteSignals {
    static let messageWindow: TimeInterval = 48 * 3600
    /// How long the searches may take before the early call goes without them.
    static let budget: Duration = .milliseconds(300)
    nonisolated static let elementChars = 200
    nonisolated static let pathChars = 80

    struct Found: Sendable {
        var signals = RouteCaseSignals()
        /// The one chat a hard match names.
        var hard: String?
        /// The evidence lines of one chat, for the signals the app sends.
        func evidence(for key: String) -> [String]? { signals.evidence(for: key, using: RouteCaseSignals.inApp) }
    }
    /// How old a chat's latest message may be to count as linking the page.
    nonisolated static let linkedWindow: TimeInterval = 3600

    /// The signals that need no search: the T3 Code window, fresh links and the routing memory.
    /// They take no time, so the card can show their guess at once (`RouteCaseSignals.localGuess`).
    static func quick(_ s: RouteSelection, chats: [RouteChat], store: Store?) -> Found {
        guard let store else { return Found() }
        let keys = Set(chats.map(\.key))
        var found = Found()
        if let app = s.appName, app.hasPrefix("T3 Code"), let window = s.windowTitle,
           let key = Store.chat(named: window, in: store.threads, projectTitle: { store.projectTitle(for: $0) }),
           keys.contains(key) {
            found.signals.t3window = [key]
            found.hard = key
        }
        found.signals.linked = linked(s, threads: store.sidebarThreads, keys: keys)
        found.signals.addMemory(of: s, keys: keys)
        return found
    }

    /// `quick`, then the searches (at most `budget`).
    static func find(_ s: RouteSelection, chats: [RouteChat], store: Store?, quick: Found? = nil) async -> Found {
        guard let store else { return Found() }
        let keys = Set(chats.map(\.key))
        var found = quick ?? Self.quick(s, chats: chats, store: store)

        let portTask = port(of: s.host).map { port in
            (port, Task { await search(port, pattern: portPattern(port), keys: keys, store: store) })
        }
        let fileTask = fileKey(of: s.element).map { file in
            (file, Task { await search(file, pattern: nil, keys: keys, store: store) })
        }
        let deadline = ContinuousClock.now + budget
        if let (port, task) = portTask {
            found.signals.port = .init(value: port, message: await valueOf(task, within: deadline - ContinuousClock.now) ?? [])
            task.cancel()
        }
        if let (file, task) = fileTask {
            found.signals.file = .init(value: file, message: await valueOf(task, within: deadline - ContinuousClock.now) ?? [])
            task.cancel()
        }
        let named = keys.filter { found.evidence(for: $0) != nil }.count
        Routing.log.notice("signals evidence=\(named, privacy: .public) hard=\(found.hard != nil, privacy: .public)")
        return found
    }

    nonisolated static func portPattern(_ port: String) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: "(?::|\\bport[ =]?)\(port)(?!\\d)", options: .caseInsensitive)
    }

    /// The chats whose latest message, at most `linkedWindow` old, names the selected page: an
    /// agent just showed the user a link to it (a local tool's card, a preview). The port for a
    /// `host:port` page, else the host and path. A host with no dot or port (T3's own `app`)
    /// does not count. T3's message search cannot do this: it drops link targets.
    nonisolated static func linked(_ s: RouteSelection, threads: [JSON], keys: Set<String>, now: Date = Date()) -> [String] {
        guard let host = s.host, host.contains(".") || host.contains(":") else { return [] }
        let needle = port(of: host).flatMap(portPattern) ?? (try? NSRegularExpression(
            pattern: NSRegularExpression.escapedPattern(for: host + (s.path ?? "")), options: .caseInsensitive))
        guard let needle else { return [] }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return threads.compactMap { t -> String? in
            guard let key = t["key"].string, keys.contains(key),
                  let text = t["latestVisibleMessage"]["text"].string,
                  let at = t["latestVisibleMessage"]["updatedAt"].string.flatMap(iso.date(from:)),
                  now.timeIntervalSince(at) <= linkedWindow,
                  needle.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil else { return nil }
            return key
        }.sorted()
    }

    /// The chats (keys) whose user or agent messages of the last 2 days contain `query`, by
    /// `orchestration.searchThreads` on each environment the chats are on.
    private static func search(_ query: String, pattern: NSRegularExpression?, keys: Set<String>, store: Store) async -> [String] {
        let environments = Set(keys.compactMap { key in key.firstIndex(of: "/").map { String(key[..<$0]) } })
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var out: Set<String> = []
        for env in environments {
            guard let rpc = store.rpc(for: env),
                  let result = try? await rpc.call("orchestration.searchThreads", ["query": .string(query), "limit": .number(50)]),
                  let matches = result["matches"].array else { continue }
            for m in matches {
                guard let id = m["threadId"].string, let snippet = m["snippet"].string,
                      let at = m["messageCreatedAt"].string.flatMap(iso.date(from:)),
                      Date().timeIntervalSince(at) <= messageWindow else { continue }
                let key = Store.key(env, id)
                guard keys.contains(key) else { continue }
                if let pattern {
                    guard pattern.firstMatch(in: snippet, range: NSRange(snippet.startIndex..., in: snippet)) != nil else { continue }
                } else if !snippet.contains(query) { continue }
                out.insert(key)
            }
        }
        return out.sorted()
    }

    // MARK: - The selection

    /// The port of a `host:port` page address: a dev server.
    nonisolated static func port(of host: String?) -> String? {
        guard let host, let i = host.lastIndex(of: ":") else { return nil }
        let port = host[host.index(after: i)...]
        return (2...5).contains(port.count) && port.allSatisfy(\.isNumber) ? String(port) : nil
    }

    /// The page's path without its query or fragment; nil for "/".
    nonisolated static func path(of url: URL?) -> String? {
        guard let url, ["http", "https"].contains(url.scheme ?? ""), url.path.count > 1 else { return nil }
        return String(url.path.prefix(pathChars))
    }

    /// The selected element in short: its label, the nearest three components and its source
    /// file without line numbers, at most `elementChars` long. No page text beyond the label.
    nonisolated static func excerpt(label: String?, components: [String], source: String?) -> String? {
        var parts: [String] = []
        if let label = label?.split(whereSeparator: \.isWhitespace).joined(separator: " "), !label.isEmpty {
            parts.append(String(label.prefix(60)))
        }
        // A production build has names such as "tr" and "Pj": they say nothing.
        let names = components.filter { $0.count > 2 }.prefix(3).map { String($0.prefix(40)) }
        if !names.isEmpty { parts.append("components " + names.joined(separator: " < ")) }
        if let source = source?.replacingOccurrences(of: #"(:\d+)+$"#, with: "", options: .regularExpression), !source.isEmpty {
            parts.append("file " + String(source.suffix(80)))
        }
        let text = parts.joined(separator: "; ")
        return text.isEmpty ? nil : String(text.prefix(elementChars))
    }

    /// A page element's label as the element record has it (`PickContext`): its nearest
    /// component or tag, with its own words when they are at most 40 characters.
    nonisolated static func pageLabel(_ d: [String: Any]?) -> String? {
        guard let d else { return nil }
        let squeeze = { (s: String?) in (s ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        let name = squeeze(d["name"] as? String)
        let words = name.isEmpty ? squeeze(d["text"] as? String) : name
        let components = (d["components"] as? [String] ?? []).filter { $0.count > 2 }
        let kind = components.first ?? (d["tag"] as? String).map { "<\($0)>" } ?? ""
        let label = words.isEmpty || words.count > 40 ? kind : "\(kind) \(words)"
        return label.isEmpty ? nil : label
    }

    /// The last two parts of the element's source file, as a search for chats that named it.
    nonisolated static func fileKey(of element: String?) -> String? {
        guard let element, let r = element.range(of: "; file ") ?? (element.hasPrefix("file ") ? element.range(of: "file ") : nil)
        else { return nil }
        let parts = element[r.upperBound...].split(separator: "/").map(String.init)
        return parts.count >= 2 ? parts.suffix(2).joined(separator: "/") : nil
    }

    // MARK: - Where the last selection from a place went

    private static let picksKey = "routeLastPicks"
    private static let maxPicks = 200

    /// What makes two selections the same place: the page (host with port, and path), else the
    /// app and window title.
    nonisolated static func place(of s: RouteSelection) -> String? {
        if let host = s.host, !host.isEmpty { return "page:" + host + (s.path ?? "") }
        if let app = s.appName, !app.isEmpty { return "window:" + app + "|" + (s.windowTitle ?? "") }
        return nil
    }

    static func lastPicks() -> [String: String] { pairs(picksKey) }
    /// Place → the chat the user moved a selection from there to by hand, against the router.
    static func corrections() -> [String: String] { pairs(correctionsKey) }

    /// The selection landed in `chat`. `corrected`: the user moved it there against the
    /// router's choice. A later selection from the same place that lands elsewhere without a
    /// correction makes the old correction stale. Kept on this Mac only.
    static func remember(_ s: RouteSelection, _ chat: String, corrected: Bool = false) {
        if let place = place(of: s) {
            setPair(picksKey, place, chat)
            if corrected { setPair(correctionsKey, place, chat) }
            else if let c = corrections()[place], c != chat { setPair(correctionsKey, place, nil) }
        }
    }

    private static let correctionsKey = "routeCorrections"

    private static func pairs(_ key: String) -> [String: String] {
        let list = UserDefaults.standard.array(forKey: key) as? [[String]] ?? []
        return Dictionary(list.compactMap { $0.count == 2 ? ($0[0], $0[1]) : nil }, uniquingKeysWith: { _, b in b })
    }

    private static func setPair(_ key: String, _ name: String, _ chat: String?) {
        var list = (UserDefaults.standard.array(forKey: key) as? [[String]] ?? []).filter { $0.first != name }
        if let chat { list.append([name, chat]) }
        UserDefaults.standard.set(Array(list.suffix(maxPicks)), forKey: key)
    }
}
