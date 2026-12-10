import Foundation

/// A new chat in a project, as a place for a message to go.
///
/// It has a key like a chat's: `new:` and the project's key (`new:<env>/<projectId>`). So the
/// focused chat, the drafts (kept by key, also across launches), a move and ⌘Z work for it
/// as for a chat. Nothing is made in T3 until the message is sent: then `launchChat` asks the
/// project's server for the chat with the message as its first one
/// (`orchestration.launchThread`, as T3's own composer does in
/// `packages/client-runtime/src/operations/commands.ts`), and that chat becomes the island's.
extension Store {
    /// The project a new-chat key names, while T3 has it.
    func newChatProject(_ key: String?) -> JSON? {
        ChatKey.newChatProject(key).flatMap { projects[$0] }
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
            "key": .string(ChatKey.newChat(project: project["key"].string ?? "")),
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
        guard !q.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }
        return newChatProjects.filter {
            ChatSearch.names(q, $0["title"].string ?? "") || ChatSearch.names(q, $0["environmentLabel"].string ?? "")
        }.map(Self.newChatRow)
    }

    // MARK: - The new-chat picker (⌘N)

    /// The projects to start a new chat in, for a search, likeliest first (`newChatOrder`, from
    /// `NewChatRouting`). A project matches on its name, its folder or its machine. Each is a
    /// new-chat row (`newChatRow`) that `ThreadRow` draws as a project: "Current" for the chat
    /// in view's project, and a quiet mark on the top row when routing is sure of it.
    func newChatPickerRows(query: String, ranking: NewChatRanking) -> [JSON] {
        let q = query.lowercased()
        if let c = newChatPickerCache, c.version == shellVersion, c.query == q, c.ranking == ranking { return c.rows }
        let rows = newChatOrder(ranking).filter { p in
            q.isEmpty || [p["title"].string, p["workspaceRoot"].string, p["environmentLabel"].string]
                .contains { ($0 ?? "").lowercased().contains(q) }
        }.enumerated().map { i, p -> JSON in
            guard case .object(var row) = Self.newChatRow(p) else { return Self.newChatRow(p) }
            row["projectRow"] = true
            row["title"] = .string(Self.shortPath(p["workspaceRoot"].string ?? ""))
            if p["key"].string == ranking.current { row["current"] = true }
            if i == 0, p["key"].string == ranking.sure { row["sure"] = true }
            return .object(row)
        }
        newChatPickerCache = (shellVersion, q, ranking, rows)
        return rows
    }

    /// A folder with the home folder as `~`, on this Mac or a linked one.
    nonisolated static func shortPath(_ path: String) -> String {
        path.replacingOccurrences(of: "^/(Users|home)/[^/]+", with: "~", options: .regularExpression)
    }

    // MARK: - Routing

    /// The new chats routing may choose, after the chats: none without the user's own rules,
    /// so routing without rules asks what it always asked.
    func routeNewChats(rules: String) -> [RouteChat] {
        guard !rules.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let projects = newChatProjects
        if rulesNameCache.rules != rules { rulesNameCache = (rules, [:]) }
        var names = rulesNameCache.names
        defer { rulesNameCache.names = names }
        return NewChatOptions.make(projects.compactMap { p in
            guard let key = p["key"].string, let title = p["title"].string else { return nil }
            return (ChatKey.newChat(project: key), title)
        }, rules: rules, names: { title in
            if let known = names[title] { return known }
            let named = NewChatOptions.rulesName(title, rules: rules)
            names[title] = named
            return named
        }, models: { key in
            guard let env = self.newChatProject(key)?["environmentId"].string else { return [] }
            let providers = self.providers(of: env)
            if let kept = self.ruleModelCache[env], kept.rules == rules { return kept.models }
            return NewChatOptions.ruleModels(providers, rules: rules)
        })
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
        ruleModelCache[env] = (rules, NewChatOptions.ruleModels(providers, rules: rules))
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
            let models = await Task.detached(priority: .utility) { NewChatOptions.ruleModels(providers, rules: rules) }.value
            self?.providerCache[env] = (providers, Date())
            self?.ruleModelCache[env] = (rules, models)
        }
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
                model = NewChatOptions.offered(chosen, in: providers)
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
            let made = ChatKey.make(env, result["threadId"].string ?? threadId)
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
