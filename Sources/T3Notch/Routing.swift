import CoreGraphics
import Foundation
@_exported import NotchRouter
import Security
import os

// Routing: the router module (`NotchRouter`) picks the chat a selection belongs to. This file
// holds this Mac's side: the settings, the key in the Keychain, and what the router gets from the
// store (the candidates, the servers, the chat a T3 Code window shows). Off by default; with it
// off, without a key, or on any failure or timeout, the selection goes where it went before.

// MARK: - Settings

enum Routing {
    static let defaultEndpoint = DecisionClient.defaultEndpoint
    static let defaultModel = DecisionClient.defaultModel

    static var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: "routeSelections") }
        set { UserDefaults.standard.set(newValue, forKey: "routeSelections") }
    }

    static var endpoint: String {
        get { nonEmpty(UserDefaults.standard.string(forKey: "routeEndpoint")) ?? defaultEndpoint }
        set { UserDefaults.standard.set(nonEmpty(newValue), forKey: "routeEndpoint") }
    }

    static var model: String {
        get { nonEmpty(UserDefaults.standard.string(forKey: "routeModel")) ?? defaultModel }
        set { UserDefaults.standard.set(nonEmpty(newValue), forKey: "routeModel") }
    }

    /// The user's own rules for the model, added after the built-in instruction (see
    /// `DecisionClient.instructions(rules:)`). Empty by default. The built-in part stays fixed:
    /// the code reads the model's choice by the chat list it sends.
    static var rules: String {
        get { UserDefaults.standard.string(forKey: "routeRules") ?? "" }
        set { UserDefaults.standard.set(nonEmpty(newValue) == nil ? nil : newValue, forKey: "routeRules") }
    }
    /// The longest rules text that goes to the model.
    static let maxRules = 2000

    /// What the last call said about the key, for the settings card.
    enum KeyState: String { case unknown, works, refused, failing }

    static var keyState: KeyState {
        get { UserDefaults.standard.string(forKey: "routeKeyState").flatMap(KeyState.init) ?? .unknown }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: "routeKeyState")
            NotificationCenter.default.post(name: keyStateChanged, object: nil)
        }
    }
    static let keyStateChanged = Notification.Name("T3NotchRouteKeyState")

    private static func nonEmpty(_ s: String?) -> String? {
        let t = s?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return t.isEmpty ? nil : t
    }

    static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "dev.t3notch.app", category: "route")
}

/// The module's log lines to the app's `route` log. They hold ids and counts only, so they are public.
struct RouteLog: RouterLog {
    func note(_ line: String) { Routing.log.notice("\(line, privacy: .public)") }
}

// MARK: - The key, in the Keychain

/// The decision model's API key, as a generic password in the login Keychain. Never in
/// UserDefaults, a file or a log. The app is signed with a stable identity, so the item's
/// access list keeps matching across rebuilds.
enum RouteKey {
    static let service = (Bundle.main.bundleIdentifier ?? "dev.t3notch.app") + ".route-key"
    static let account = "decision-model"

    nonisolated(unsafe) private static var cached: String??
    private static let lock = NSLock()
    /// `--route-idle-check`: a key that never leaves the Mac, in place of the Keychain's.
    nonisolated(unsafe) static var testKey: String?

    static func read() -> String? {
        if let testKey { return testKey }
        lock.lock(); defer { lock.unlock() }
        if let cached { return cached }
        var out: CFTypeRef?
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: account, kSecReturnData as String: true,
                                    kSecMatchLimit as String: kSecMatchLimitOne]
        let found = SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess
            ? (out as? Data).flatMap { String(data: $0, encoding: .utf8) } : nil
        cached = .some(found)
        return found
    }

    /// Reads the Keychain again next time: another process (`--store-route-key`) may have
    /// changed the key.
    static func forget() {
        lock.lock(); defer { lock.unlock() }
        cached = nil
    }

    /// Saves the key, or deletes it when empty. True when the Keychain took it.
    @discardableResult
    static func save(_ key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                   kSecAttrAccount as String: account]
        SecItemDelete(base as CFDictionary)
        cached = nil
        guard !value.isEmpty else { return true }
        var add = base
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrLabel as String] = "T3 Notch decision model key"
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let ok = SecItemAdd(add as CFDictionary, nil) == errSecSuccess
        cached = .some(ok ? value : nil)
        return ok
    }
}

// MARK: - One select mode's routing

/// A T3 server for the router: the island's RPC client, which runs on the main actor.
struct RouteServer: RouterServer {
    let rpc: RPCClient
    func call(_ tag: String, _ payload: JSON) async throws -> JSON { try await rpc.call(tag, payload) }
}

extension DecisionClient {
    /// The client with this Mac's settings.
    init(key: String, rules: String = Routing.rules) {
        self.init(endpoint: Routing.endpoint, model: Routing.model, key: key, rules: rules)
    }
}

extension Store {
    /// A routing session for the next selection: nil when routing is off, there is no key, no
    /// chat to stay on, or only one candidate. A model chosen for an earlier selection that
    /// never made its new chat goes.
    func routerSession() -> RouterSession? {
        guard Routing.enabled, let key = RouteKey.read(), let last = targetThreadId else { return nil }
        let rules = Routing.rules
        let chats = routeCandidates(lastOpened: last)
        let all = chats + routeNewChats(rules: rules)
        guard let session = RouterSession(RouterSetup(lastOpened: last, candidates: all, projects: routeProjects(),
                                                      model: DecisionClient(key: key, rules: rules),
                                                      servers: routeServers(for: chats), messages: routeMessages, rules: rules,
                                                      footprints: routeFootprints))
        else { return nil }
        if !newChatModels.isEmpty { newChatModels = [:] }
        session.onModelResult = { failure in
            switch failure {
            case nil: Routing.keyState = .works
            case .refused?: Routing.keyState = .refused
            case .noKey?: break
            default: Routing.keyState = .failing
            }
        }
        return session
    }

    /// The chats changed: build the candidates' footprints again in the background, at most
    /// every `footprintPause` (an agent changes its chat several times a second). The index builds
    /// only chats with new activity, each at most every `RouteFootprintIndex.minInterval`. Never at
    /// a pick or a key: a pick reads the footprints as they are.
    func routeFootprintsSoon() {
        guard footprintRefresh == nil, !Store.readOnly, Routing.enabled else { return }
        footprintRefresh = Task { [weak self] in
            try? await Task.sleep(for: Self.footprintPause)
            guard let self else { return }
            self.footprintRefresh = nil
            guard Routing.enabled, let last = self.targetThreadId else { return }
            let chats = self.routeCandidates(lastOpened: last)
            var names: [String: [String]] = [:]
            for c in chats where !c.isNew {
                guard let t = self.threads[c.key] else { continue }
                let p = self.project(for: t)
                names[c.key] = RouteFootprint.names(
                    project: p?["title"].string, folders: [p?["workspaceRoot"].string, t["worktreePath"].string],
                    branch: t["branch"].string, repositories: (t["pullRequests"].array ?? []).compactMap { $0["repository"].string })
            }
            self.routeFootprints.refresh(chats, names: names, servers: self.routeServers(for: chats))
        }
    }
    static let footprintPause: Duration = .seconds(20)

    /// Why a select start makes no routing session, for the log; nil when it would make one.
    func routeUnavailable() -> String? {
        if !Routing.enabled { return "routing off" }
        if RouteKey.read() == nil { return "no key" }
        if targetThreadId == nil { return "no chat" }
        return nil
    }

    /// The selection landed: the routing memory took it in `landed`; here the new chat's model
    /// and the learned cases.
    func routeLanded(_ landing: RouterLanding?, at destination: String) {
        guard let landing else { return }
        if ChatKey.isNewChat(destination) { newChatModels[destination] = landing.model }
        guard !RouteLearning.dry else { return }
        RouteLearning.learn(landing.trace, destination: destination, kind: landing.kind)
    }

    /// The chat a T3 Code window shows, when the selection is in one: a hard match. From the
    /// title index (`RouteIndex.chat(named:)`).
    func routeShownChat(app: String?, window: String?) -> String? {
        guard let app, app.hasPrefix("T3 Code"), let window else { return nil }
        return chat(named: window)
    }

    /// The projects a note can name ("in <project>", "new chat"): the ⌘N list's.
    func routeProjects() -> [RouterProject] {
        newChatProjects.compactMap { p in
            guard let key = p["key"].string, let title = p["title"].string else { return nil }
            let folder = p["workspaceRoot"].string.map { ($0 as NSString).lastPathComponent }
            return RouterProject(key: key, title: title, folder: folder)
        }
    }

    /// The servers of the chats' environments, for the router's messages and searches.
    func routeServers(for chats: [RouteChat]) -> [String: any RouterServer] {
        var out: [String: any RouterServer] = [:]
        for c in chats where !c.isNew {
            guard let env = ChatKey.environment(of: c.key), out[env] == nil, let rpc = rpc(for: env) else { continue }
            out[env] = RouteServer(rpc: rpc)
        }
        return out
    }

    /// The chats the model chooses from (`Router.candidates`): the last opened one, then the most
    /// recently opened or active ones. From the routing index, and kept until a chat changes
    /// (`routeChatsCache`): a select start goes through no list of all chats.
    func routeCandidates(lastOpened: String, now: Date = Date()) -> [RouteChat] {
        let ms = now.timeIntervalSince1970 * 1000
        let version = shellVersion
        if let c = routeChatsCache, c.version == version, c.lastOpened == lastOpened, ms < c.until { return c.chats }
        let index = routeIndex
        let latest: [String]
        if let c = routeLatestCache, c.revision == index.revision { latest = c.keys }
        else {
            // One more than needed: the last opened chat is put first, not counted twice.
            latest = index.latest(Router.maxChats + 1)
            routeLatestCache = (index.revision, latest)
        }
        // An explicitly opened chat is always a valid destination. Check expiry
        // before the model, local ownership matches and saved corrections run.
        let eligible = latest.filter { (index.rows[$0]?.routeUntil ?? .infinity) > ms }
        let keys = Router.candidates(lastOpened: lastOpened, listed: index.rows[lastOpened]?.listed == true, latest: eligible)
        let rows = threads
        let chats = keys.compactMap { key -> RouteChat? in
            guard let t = rows[key] else { return nil }
            let row = ThreadRow(thread: t, project: project(for: t), now: now)
            return RouteChat(
                key: key, title: t["title"].string ?? "Untitled", project: projectTitle(for: t), projectKey: Store.projectKey(for: t),
                branch: t["branch"].string,
                worktreePath: t["worktreePath"].string, workspaceRoot: project(for: t)?["workspaceRoot"].string,
                openedAt: t["opens"]["openedAt"].double.map { Date(timeIntervalSince1970: $0 / 1000) },
                activityAt: Store.activityMs(t).map { Date(timeIntervalSince1970: $0 / 1000) },
                status: index.rows[key]?.routeUntil != nil ? "settled" : row.status?.0,
                lastMessage: t["latestVisibleMessage"]["text"].string,
                lastMessageAt: t["latestVisibleMessage"]["updatedAt"].epochMs.map { Date(timeIntervalSince1970: $0 / 1000) })
        }
        let until = eligible.compactMap { index.rows[$0]?.routeUntil }.min() ?? .infinity
        routeChatsCache = (version, lastOpened, until, chats)
        return chats
    }
}

/// A CGImage is immutable; it can cross to the task that uses it.
struct SendableImage: @unchecked Sendable {
    let image: CGImage
    init(_ image: CGImage) { self.image = image }
}
