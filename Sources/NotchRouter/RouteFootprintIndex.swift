import Foundation

/// The caller's footprints (`RouteFootprint`), by chat key, kept on disk (mode 600) and built
/// again when a chat changed: on a change of the chat list, in the background, never at a pick
/// or a key. A pick reads `footprints` as they are.
///
/// A build reads the chat's messages and turn items (`orchestration.getThreadProjection` with
/// `messages` and `turnItems`): the commands (T3 sends no output), the tool calls and the changed
/// files. A long chat's items are several megabytes, so a chat is built again at most every
/// `minInterval`, and only `parallel` at a time.
@MainActor
public final class RouteFootprintIndex {
    public private(set) var footprints: [String: RouteFootprint] = [:]
    private let file: URL?
    private var built: [String: Date] = [:]
    private var loading: Set<String> = []
    private var saving: Task<Void, Never>?

    /// The shortest time between two builds of one chat.
    public nonisolated static let minInterval: TimeInterval = 10 * 60
    nonisolated static let parallel = 2
    /// The most chats kept.
    nonisolated static let maxChats = 300

    /// `file`: where the footprints are kept (mode 600); nil keeps them in memory only.
    public init(file: URL?) {
        self.file = file
        if let file { footprints = RouteFootprints.load(file) }
    }

    /// Eval: footprints given as they are.
    public init(footprints: [String: RouteFootprint]) {
        file = nil
        self.footprints = footprints
    }

    /// Builds the footprints of `chats` that changed since their last build. `names`: each chat's
    /// names (`RouteFootprint.names`), by chat key.
    @discardableResult
    public func refresh(_ chats: [RouteChat], names: [String: [String]], servers: [String: any RouterServer],
                        now: Date = Date()) -> Task<Void, Never> {
        var due: [(key: String, env: String, id: String, stamp: Double)] = []
        for c in chats where !c.isNew && !loading.contains(c.key) {
            let stamp = c.activityAt?.timeIntervalSince1970 ?? 0
            if let f = footprints[c.key], f.stamp >= stamp { continue }
            if let at = built[c.key], now.timeIntervalSince(at) < Self.minInterval { continue }
            guard let i = c.key.firstIndex(of: "/") else { continue }
            due.append((c.key, String(c.key[..<i]), String(c.key[c.key.index(after: i)...]), stamp))
        }
        guard !due.isEmpty else { return Task {} }
        for d in due { loading.insert(d.key) }
        let started = ContinuousClock.now
        let workers = (0..<min(Self.parallel, due.count)).map { w in
            Task { [weak self] in
                for i in stride(from: w, to: due.count, by: Self.parallel) {
                    let d = due[i]
                    guard let rpc = servers[d.env] else { self?.loading.remove(d.key); continue }
                    await self?.build(d.key, id: d.id, stamp: d.stamp, names: names[d.key] ?? [], rpc: rpc)
                }
            }
        }
        return Task { [weak self] in
            for w in workers { await w.value }
            let ms = Int(((ContinuousClock.now - started) / .milliseconds(1)).rounded())
            Router.log.note("footprints built \(due.count) in \(ms) ms, kept \(self?.footprints.count ?? 0)")
            self?.saveSoon()
        }
    }

    private func build(_ key: String, id: String, stamp: Double, names: [String], rpc: any RouterServer) async {
        defer { loading.remove(key); built[key] = Date() }
        let payload: JSON = ["threadId": .string(id), "fields": ["messages", "turnItems"],
                             "acceptPrunedOffWindowMessages": true, "omitCheckpointFiles": true]
        guard let projection = try? await rpc.call("orchestration.getThreadProjection", payload) else { return }
        let footprint = await Task.detached(priority: .utility) {
            let found = Self.sources(projection).flatMap { s in RouteFootprint.find(in: s).map { ($0, s.at) } }
            return RouteFootprint.make(found, names: names, stamp: stamp)
        }.value
        footprints[key] = footprint
        if footprints.count > Self.maxChats {
            for k in footprints.sorted(by: { $0.value.stamp < $1.value.stamp }).prefix(footprints.count - Self.maxChats).map(\.key) {
                footprints[k] = nil
            }
        }
    }

    private func saveSoon() {
        guard let file else { return }
        saving?.cancel()
        let all = footprints
        saving = Task.detached(priority: .utility) {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            RouteFootprints.save(all, to: file)
        }
    }

    /// The texts of a thread projection: its messages, commands, tool calls and
    /// changed files.
    public nonisolated static func sources(_ projection: JSON) -> [RouteFootprint.Source] {
        var out: [RouteFootprint.Source] = []
        for m in projection["messages"].array ?? [] {
            guard let role = m["role"].string, role == "user" || role == "assistant", let text = m["text"].string,
                  let at = m["createdAt"].epochMs ?? m["updatedAt"].epochMs else { continue }
            out.append(.init(role: .message, text: text, at: at / 1000))
        }
        for item in projection["turnItems"].array ?? [] {
            guard let at = item["startedAt"].epochMs ?? item["updatedAt"].epochMs else { continue }
            out += sources(item: item, at: at / 1000)
        }
        return out
    }

    /// The lines a unified diff adds, without their `+`.
    nonisolated static func addedLines(_ diff: String) -> String {
        diff.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { $0.hasPrefix("+") && !$0.hasPrefix("+++") }.map { $0.dropFirst() }.joined(separator: "\n")
    }

    /// One turn item's texts (as the eval reads them from T3's database).
    public nonisolated static func sources(item: JSON, at: Double) -> [RouteFootprint.Source] {
        func text(_ v: JSON) -> String? {
            if let s = v.string { return s }
            if v.isNull { return nil }
            return String(data: v.encoded(), encoding: .utf8)
        }
        switch item["type"].string {
        case "command_execution":
            return text(item["input"]).map { [.init(role: .command, text: $0, at: at)] } ?? []
        case "dynamic_tool":
            return text(item["input"]).map { [.init(role: .tool, text: $0, at: at)] } ?? []
        case "file_change":
            // The new text: `newStr` in T3's database, the added lines of `diffStr` over RPC.
            let added = item["newStr"].string ?? item["diffStr"].string.map(Self.addedLines)
            let s = [item["fileName"].string, added].compactMap { $0 }.joined(separator: "\n")
            return s.isEmpty ? [] : [.init(role: .change, text: s, at: at)]
        default:
            return []
        }
    }
}
