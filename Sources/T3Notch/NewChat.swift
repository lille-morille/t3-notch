import Foundation

/// A model and effort for a new chat, from the user's routing rules (`Store.ruleModels`).
struct NewChatModel: Sendable, Codable, Equatable {
    var instanceId: String
    var slug: String
    var name: String
    /// The server's short name ("Opus 5.5"), for the card.
    var shortName: String?
    /// The model's reasoning option (its id, such as `effort`), the value and its label.
    var optionId: String?
    var effort: String?
    var effortLabel: String?

    /// As `orchestration.launchThread` takes it.
    var selection: JSON {
        var o: [String: JSON] = ["instanceId": .string(instanceId), "model": .string(slug)]
        if let optionId, let effort { o["options"] = [["id": .string(optionId), "value": .string(effort)]] }
        return .object(o)
    }
    /// For the model's option line: "Opus 5.5, high effort".
    var label: String { effortLabel.map { "\(name), \($0.lowercased()) effort" } ?? name }
    /// For the card: "Opus 5.5 · High".
    var short: String { effortLabel.map { "\(shortName ?? name) · \($0)" } ?? shortName ?? name }
}

/// A new chat in a project, as a place for a message to go.
///
/// It has a key like a chat's: `new:` and the project's key (`new:<env>/<projectId>`). So the
/// focused chat, the drafts (kept by key, also across launches), a move and ⌘Z work for it
/// as for a chat. Nothing is made in T3 until the message is sent: then `launchChat` asks the
/// project's server for the chat with the message as its first one
/// (`orchestration.launchThread`, as T3's own composer does in
/// `packages/client-runtime/src/operations/commands.ts`), and that chat becomes the island's.
extension Store {
    nonisolated static let newChatPrefix = "new:"

    nonisolated static func newChatKey(project: String) -> String { newChatPrefix + project }

    /// The project key in a new-chat key; nil for a chat's key.
    nonisolated static func newChatProjectKey(_ key: String?) -> String? {
        guard let key, key.hasPrefix(newChatPrefix) else { return nil }
        return String(key.dropFirst(newChatPrefix.count))
    }

    nonisolated static func isNewChat(_ key: String?) -> Bool { newChatProjectKey(key) != nil }

    /// The project a new-chat key names, while T3 has it.
    func newChatProject(_ key: String?) -> JSON? {
        Self.newChatProjectKey(key).flatMap { projects[$0] }
    }

    /// Where the island's message goes: the focused chat, or a new chat in a project.
    var destination: String? {
        targetThreadId ?? (newChatProject(focusedThreadId) != nil ? focusedThreadId : nil)
    }

    /// A chat or a new chat that is there to go to.
    func isDestination(_ key: String) -> Bool {
        if let t = threads[key] { return t["archivedAt"].isNull && t["deletedAt"].isNull }
        return newChatProject(key) != nil
    }

    /// The name shown for a place: the chat's title, or for a new chat its project's name.
    func title(of key: String) -> String? {
        threads[key]?["title"].string ?? newChatProject(key)?["title"].string
    }

    var destinationTitle: String? { destination.flatMap(title(of:)) }

    /// The projects a new chat can start in: not T3's scratch place for chats without one.
    /// The ones with the latest chat activity first, from the routing index (`RouteIndex`).
    /// Reads the chats (observed).
    var newChatProjects: [JSON] {
        access(keyPath: \.shellVersion)
        let latest: [String: Double]
        if let c = projectActivityCache, c.revision == routeIndex.revision { latest = c.latest }
        else {
            latest = routeIndex.projectActivity()
            projectActivityCache = (routeIndex.revision, latest)
        }
        return projects.values
            .filter { !($0["workspaceRoot"].string ?? "").hasSuffix("/.t3/scratch") && $0["deletedAt"].isNull }
            .sorted {
                let (a, b) = (latest[$0["key"].string ?? ""] ?? 0, latest[$1["key"].string ?? ""] ?? 0)
                return a != b ? a > b : ($0["title"].string ?? "") < ($1["title"].string ?? "")
            }
    }

    /// A row for the chat list that stands for a new chat in this project. It has the fields
    /// `ThreadRow` reads, so the list shows it as one of its own rows.
    static func newChatRow(_ project: JSON) -> JSON {
        var row: [String: JSON] = [
            "key": .string(newChatKey(project: project["key"].string ?? "")),
            "newChat": true,
            "id": project["key"],
            "projectId": project["id"],
            "environmentId": project["environmentId"],
            "title": "New chat",
            "lineage": [:],
        ]
        if !project["environmentLabel"].isNull { row["environmentLabel"] = project["environmentLabel"] }
        return .object(row)
    }

    /// The new-chat rows for a search: one for each project whose name (or machine) has the
    /// text. None without a search, so the list stays the list of chats.
    func newChatRows(query q: String) -> [JSON] {
        guard !q.isEmpty else { return [] }
        return newChatProjects.filter {
            ($0["title"].string ?? "").lowercased().contains(q)
                || ($0["environmentLabel"].string ?? "").lowercased().contains(q)
        }.map(Self.newChatRow)
    }

    // MARK: - The new-chat picker (⌘N)

    /// The project that ⏎ alone starts a new chat in, first in the list. As T3's picker, the
    /// project of the chat in view leads (`current`). With none, the project the routing rules
    /// name first, so the place the rules send new chats to; else the one with the latest chat.
    func newChatDefault(among projects: [JSON]) -> (key: String, current: Bool)? {
        let keys = projects.compactMap { $0["key"].string }
        if let d = destination {
            let key = Self.newChatProjectKey(d) ?? threads[d].map(Self.projectKey(for:))
            if let key, keys.contains(key) { return (key, true) }
        }
        let rules = Routing.rules
        let named = projects.compactMap { p -> (key: String, at: String.Index)? in
            guard let key = p["key"].string, let title = p["title"].string, !title.isEmpty,
                  let r = rules.range(of: "\\b\(NSRegularExpression.escapedPattern(for: title))\\b",
                                      options: [.regularExpression, .caseInsensitive]) else { return nil }
            return (key, r.lowerBound)
        }
        if let first = named.min(by: { $0.at < $1.at }) { return (first.key, false) }
        return keys.first.map { ($0, false) }
    }

    /// The projects to start a new chat in, for a search: the default first, then by the latest
    /// chat (`newChatProjects`). A project matches on its name, its folder or its machine. Each
    /// is a new-chat row (`newChatRow`) that `ThreadRow` draws as a project.
    func newChatPickerRows(query: String) -> [JSON] {
        let q = query.lowercased()
        let rules = Routing.rules
        if let c = newChatPickerCache, c.version == shellVersion, c.query == q, c.focus == focusedThreadId, c.rules == rules {
            return c.rows
        }
        var projects = newChatProjects
        let preset = newChatDefault(among: projects)
        if let preset, let i = projects.firstIndex(where: { $0["key"].string == preset.key }) {
            projects.insert(projects.remove(at: i), at: 0)
        }
        let rows = projects.filter { p in
            q.isEmpty || [p["title"].string, p["workspaceRoot"].string, p["environmentLabel"].string]
                .contains { ($0 ?? "").lowercased().contains(q) }
        }.map { p -> JSON in
            guard case .object(var row) = Self.newChatRow(p) else { return Self.newChatRow(p) }
            row["projectRow"] = true
            row["title"] = .string(Self.shortPath(p["workspaceRoot"].string ?? ""))
            if preset?.current == true, p["key"].string == preset?.key { row["current"] = true }
            return .object(row)
        }
        newChatPickerCache = (shellVersion, q, focusedThreadId, rules, rows)
        return rows
    }

    /// A folder with the home folder as `~`, on this Mac or a linked one.
    nonisolated static func shortPath(_ path: String) -> String {
        path.replacingOccurrences(of: "^/(Users|home)/[^/]+", with: "~", options: .regularExpression)
    }

    // MARK: - Routing

    /// At most this many projects go to the decision model as new chats.
    nonisolated static let maxRouteNewChats = 8
    /// At most this many models (with an effort) the rules name, and new-chat options in all.
    nonisolated static let maxRuleModels = 3
    nonisolated static let maxRouteNewOptions = 16
    /// Between a new chat's key and the number of its model, in a routing option's key.
    nonisolated static let modelMark: Character = "~"

    /// A routing option's key without its model: the place itself.
    nonisolated static func withoutModel(_ key: String) -> String {
        guard key.hasPrefix(newChatPrefix), let i = key.lastIndex(of: modelMark),
              !key[key.index(after: i)...].isEmpty, key[key.index(after: i)...].allSatisfy(\.isNumber) else { return key }
        return String(key[..<i])
    }

    /// The new chats routing may choose, after the chats: none without the user's own rules,
    /// so routing without rules asks what it always asked.
    func routeNewChats(rules: String) -> [RouteChat] {
        guard !rules.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let projects = newChatProjects
        if rulesNameCache.rules != rules { rulesNameCache = (rules, [:]) }
        var names = rulesNameCache.names
        defer { rulesNameCache.names = names }
        return Self.routeNewChats(projects.compactMap { p in
            guard let key = p["key"].string, let title = p["title"].string else { return nil }
            return (Self.newChatKey(project: key), title)
        }, rules: rules, names: { title in
            if let known = names[title] { return known }
            let named = Self.rulesName(title, rules: rules)
            names[title] = named
            return named
        }, models: { key in
            guard let env = self.newChatProject(key)?["environmentId"].string else { return [] }
            let providers = self.providers(of: env)
            if let kept = self.ruleModelCache[env], kept.rules == rules { return kept.models }
            return Self.ruleModels(providers, rules: rules)
        })
    }

    /// The rules name this project title as a whole word. A regular expression each, so the
    /// store keeps the answers per title until the rules change (`rulesNameCache`).
    nonisolated static func rulesName(_ title: String, rules: String) -> Bool {
        !title.isEmpty && rules.range(of: "\\b\(NSRegularExpression.escapedPattern(for: title))\\b",
                                      options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// The providers `server.getConfig` gave for an environment, kept 5 minutes. A stale or
    /// missing list is asked for again (a failed ask after 30 s); until it comes, new chats get
    /// no model options. Each environment's list is first asked for when it connects
    /// (`loadRouteModels`), so the first selection has it.
    func providers(of env: String) -> [JSON] {
        let hit = providerCache[env]
        if hit.map({ Date().timeIntervalSince($0.at) > 300 }) ?? true { loadRouteModels(env) }
        return hit?.providers ?? []
    }

    /// `--route-idle-check`: an environment's models, as if it had sent them.
    func setRouteModelsForCheck(_ env: String, providers: [JSON], rules: String) {
        providerCache[env] = (providers, Date())
        ruleModelCache[env] = (rules, Self.ruleModels(providers, rules: rules))
    }

    /// Asks the environment for its models, and matches them to the routing rules off the main
    /// thread (`ruleModelCache`).
    func loadRouteModels(_ env: String) {
        guard let rpc = rpc(for: env) else { return }
        providerCache[env] = (providerCache[env]?.providers ?? [], Date().addingTimeInterval(-270))
        let rules = Routing.rules
        Task { [weak self] in
            guard let config = try? await rpc.call("server.getConfig", [:]) else { return }
            let providers = config["providers"].array ?? []
            let models = await Task.detached(priority: .utility) { Store.ruleModels(providers, rules: rules) }.value
            self?.providerCache[env] = (providers, Date())
            self?.ruleModelCache[env] = (rules, models)
        }
    }

    /// The models the rules name, from the providers `server.getConfig` gave. A model counts
    /// when its name, short name, slug or an alias is in the rules as a whole word; an effort
    /// when the same sentence says "<effort> effort" (or "effort <effort>"). Only ready providers
    /// and models that are not legacy. At most `maxRuleModels`.
    nonisolated static func ruleModels(_ providers: [JSON], rules: String) -> [NewChatModel] {
        func esc(_ s: String) -> String { NSRegularExpression.escapedPattern(for: s) }
        func has(_ text: String, _ pattern: String) -> Bool {
            text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
        func word(_ w: String) -> String { "(?<![\\w.-])\(esc(w))(?![\\w.-])" }
        // Sentences: a dot between digits ("5.5") does not end one; a dot after one does ("Opus 5.5.").
        let sentences = rules.components(separatedBy: CharacterSet(charactersIn: ";\n"))
            .flatMap { $0.replacingOccurrences(of: "\\.(?!\\d)|(?<!\\d)\\.", with: "\u{1E}", options: .regularExpression)
                .components(separatedBy: "\u{1E}") }
        var out: [NewChatModel] = []
        var seen = Set<String>()
        for p in providers where p["enabled"].bool != false && (p["status"].string ?? "ready") == "ready" {
            guard let instance = p["instanceId"].string else { continue }
            for m in p["models"].array ?? [] {
                guard let slug = m["slug"].string, m["isLegacy"].bool != true, m["isUnavailable"].bool != true,
                      !seen.contains(slug) else { continue }
                let name = m["name"].string ?? slug
                let words = ([name, m["shortName"].string ?? "", slug] + (m["aliases"].array?.compactMap(\.string) ?? []))
                    .filter { !$0.isEmpty }
                let mine = sentences.filter { s in words.contains { has(s, word($0)) } }
                guard !mine.isEmpty else { continue }
                seen.insert(slug)
                let option = m["capabilities"]["optionDescriptors"].array?.first { d in
                    d["type"].string == "select"
                        && (d["role"].string == "reasoning" || ["effort", "reasoningEffort", "thought_level"].contains(d["id"].string ?? ""))
                }
                let efforts = (option?["options"].array ?? []).filter { c in
                    [c["id"].string, c["label"].string].compactMap { $0 }.contains { w in
                        mine.contains { has($0, "\\b\(esc(w))\\s+(reasoning\\s+)?effort\\b|\\beffort[: ]+\(esc(w))\\b") }
                    }
                }
                let base = NewChatModel(instanceId: instance, slug: slug, name: name, shortName: m["shortName"].string)
                if efforts.isEmpty { out.append(base) }
                for c in efforts {
                    var v = base
                    v.optionId = option?["id"].string
                    v.effort = c["id"].string
                    v.effortLabel = c["label"].string ?? c["id"].string
                    out.append(v)
                }
            }
        }
        return Array(out.prefix(maxRuleModels))
    }

    /// The model, when this environment's server still offers it with that effort; else nil, and
    /// the new chat gets the project's default.
    static func offered(_ m: NewChatModel, in providers: [JSON]) -> NewChatModel? {
        guard let p = providers.first(where: { $0["instanceId"].string == m.instanceId }),
              p["enabled"].bool != false, (p["status"].string ?? "ready") == "ready",
              let model = p["models"].array?.first(where: { $0["slug"].string == m.slug }),
              model["isUnavailable"].bool != true else { return nil }
        guard let optionId = m.optionId, let effort = m.effort else { return m }
        let option = model["capabilities"]["optionDescriptors"].array?.first { $0["id"].string == optionId }
        return option?["options"].array?.contains(where: { $0["id"].string == effort }) == true ? m : nil
    }

    /// The projects (new-chat key and name, most recent first) as new chats for routing: the ones
    /// the rules name as a whole word, at most `maxRouteNewChats`. Rules that ask for a new chat
    /// say in which project. Other projects stay out: a chat's own project as a new chat takes
    /// scores from that chat.
    ///
    /// When the rules name models (`ruleModels`), each project also gets one option per model,
    /// keyed `<new-chat key>~<n>`, after the one with the project's default model. The answer
    /// folds them back into one place and keeps the model (`RouteAnswer.foldingModels`).
    nonisolated static func routeNewChats(_ projects: [(key: String, title: String)], rules: String,
                                          names: ((String) -> Bool)? = nil,
                                          models: (String) -> [NewChatModel] = { _ in [] }) -> [RouteChat] {
        let named = projects.filter { p in names?(p.title) ?? rulesName(p.title, rules: rules) }.prefix(maxRouteNewChats)
        var out = named.map { RouteChat(key: $0.key, title: $0.title, isNew: true) }
        for (n, p) in named.enumerated() {
            for (i, m) in models(p.key).enumerated() where out.count < maxRouteNewOptions {
                out[n].defaultModel = true
                out.append(RouteChat(key: p.key + String(modelMark) + String(i), title: p.title, isNew: true, model: m))
            }
        }
        return out
    }

    // MARK: - Starting the chat

    /// Makes the new chat in `key`'s project, with this message as its first one. Pictures
    /// and what the app knows about each selection go as in any message (`messageParts`).
    /// Returns the new chat's key, or nil with the reason in `lastSendError`. The island goes
    /// to the new chat once T3 lists it, if it still shows the new-chat place.
    func launchChat(_ text: String, clips: [Clip], in key: String) async -> String? {
        guard let project = newChatProject(key), let env = project["environmentId"].string else {
            lastSendError = "That project is no longer in T3."
            return nil
        }
        guard let rpc = rpc(for: env), rpc.isOpen else {
            lastSendError = "\(project["environmentLabel"].string ?? "T3") is not connected. Trying again…"
            return nil
        }
        lastSendError = nil
        let threadId = UUID().uuidString.lowercased()
        let messageId = UUID().uuidString.lowercased()
        let chosen = newChatModels.removeValue(forKey: key)
        do {
            let settings = try await rpc.call("server.getSettings", [:])
            // The model routing chose from the user's rules, when the server still offers it.
            var model: NewChatModel?
            if let chosen {
                let providers = (try? await rpc.call("server.getConfig", [:]))?["providers"].array ?? providers(of: env)
                model = Self.offered(chosen, in: providers)
                Routing.log.notice("new chat model \(model?.slug ?? "project default", privacy: .public) \(model?.effort ?? "", privacy: .public)")
            }
            let branch = await Self.worktreeBase(project, settings: settings, rpc: rpc)
            var message: [String: JSON] = ["messageId": .string(messageId), "text": .string(text), "attachments": []]
            // A chat or machine named in the text has its record, as in `messageCommand`.
            let records = contextRecords(in: text)
            if !records.isEmpty { message["context"] = ["version": .number(1), "records": .array(records)] }
            if !clips.isEmpty {
                // T3's composer stores the pictures for the new chat before it exists, too.
                let parts = try await messageParts(text, clips: clips, threadId: threadId, messageId: messageId, rpc: rpc)
                message["text"] = .string(parts.text)
                message["attachments"] = parts.attachments
                if let context = Self.mergedContext(message["context"], parts.context) { message["context"] = context }
            }
            let payload = try Self.launchPayload(
                project: project, settings: settings, threadId: threadId, commandId: UUID().uuidString.lowercased(),
                message: .object(message), title: Self.titleSeed(text, clips: clips), branch: branch,
                model: model?.selection)
            let result = try await rpc.call("orchestration.launchThread", payload)
            let made = Self.key(env, result["threadId"].string ?? threadId)
            // T3 lists the chat a moment later. Wait for it, so the island never shows no chat.
            for _ in 0..<30 where threads[made] == nil { try? await Task.sleep(for: .milliseconds(100)) }
            if focusedThreadId == key { focusedThreadId = made }
            return made
        } catch LaunchError.noModel {
            lastSendError = "This project has no default model in T3. Set one there, or start the chat in T3."
        } catch {
            lastSendError = String("T3 did not start the chat: \(error)".prefix(300))
        }
        return nil
    }

    enum LaunchError: Error { case noModel }

    /// The branch a new worktree starts from, when the project starts its chats in a worktree;
    /// nil for the project's own folder. As T3's `defaultWorktreeStrategy`: the checked-out
    /// branch, and the project's folder when it is no repository or has no branch.
    static func worktreeBase(_ project: JSON, settings: JSON, rpc: RPCClient) async -> String? {
        guard projectSetting("defaultThreadEnvMode", project: project, settings: settings).string == "worktree",
              let root = project["workspaceRoot"].string else { return nil }
        let status = try? await rpc.call("vcs.refreshStatus", ["cwd": .string(root), "localOnly": true])
        guard status?["isRepo"].bool == true else { return nil }
        return status?["refName"].string
    }

    /// A setting as it holds for this project, as T3's `resolveProjectSettings`
    /// (`packages/shared/src/projectSettings.ts`): the project's own value, then the value the
    /// project row still carries from before T3 kept them in settings (until T3 has moved
    /// them, `projectSettingsFolded`), then the server's.
    static func projectSetting(_ name: String, project: JSON, settings: JSON) -> JSON {
        let own = settings["projectSettingsOverrides"][project["id"].string ?? ""][name]
        if !own.isNull { return own }
        if settings["projectSettingsFolded"].bool != true, !project[name].isNull { return project[name] }
        return settings[name]
    }

    /// What `orchestration.launchThread` gets. The model, the runtime mode and where the chat
    /// works are the project's defaults, as T3 sets them for a chat started outside its
    /// composer (the MCP `thread_launch` in `apps/server/src/mcp/toolkits/project/handlers.ts`).
    /// `model` replaces the default model (a model the user's routing rules chose).
    static func launchPayload(project: JSON, settings: JSON, threadId: String, commandId: String,
                              message: JSON, title: String, branch: String?, model chosen: JSON? = nil) throws -> JSON {
        let model = chosen ?? projectSetting("defaultModelSelection", project: project, settings: settings)
        guard !model.isNull else { throw LaunchError.noModel }
        var workspace: [String: JSON] = ["type": "root"]
        if let branch {
            workspace = ["type": "worktree", "baseRef": .string(branch)]
            if let fromOrigin = projectSetting("newWorktreesStartFromOrigin", project: project, settings: settings).bool {
                workspace["startFromOrigin"] = .bool(fromOrigin)
            }
        }
        let runtime = projectSetting("defaultRuntimeMode", project: project, settings: settings)
        return [
            "commandId": .string(commandId),
            "creationSource": "web",
            "threadId": .string(threadId),
            "projectId": project["id"],
            "title": .string(title),
            "generateTitle": true,
            "modelSelection": model,
            "runtimeMode": runtime.isNull ? "full-access" : runtime,
            "interactionMode": "default",
            "workspaceStrategy": .object(workspace),
            "initialMessage": message,
        ]
    }

    /// The name the chat has until T3 makes a better one from the message, as T3's
    /// `deriveThreadTitleSeed`: the words, at most 50 characters, else "Attached image".
    static func titleSeed(_ text: String, clips: [Clip]) -> String {
        let words = ([text] + clips.map(\.comment)).joined(separator: " ")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if words.isEmpty { return clips.count > 1 ? "Attached images" : "Attached image" }
        let chars = Array(words)
        guard chars.count > 50 else { return words }
        return String(chars.prefix(50)).trimmingCharacters(in: .whitespaces) + "..."
    }
}
