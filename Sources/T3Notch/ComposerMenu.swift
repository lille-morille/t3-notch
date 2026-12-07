import AppKit
import SwiftUI

/// One row of the composer's list: what it shows and what a pick writes into the draft.
struct ComposerItem: Identifiable, Equatable {
    enum Kind: Equatable { case file, folder, project, thread, machine, model, skill, command }
    let id: String
    let kind: Kind
    let label: String
    var detail: String?
    /// The text that replaces the typed word, in T3's format, with the space after it.
    let insert: String

    var symbol: String {
        switch kind {
        case .file: return "doc"
        case .folder: return "folder"
        case .project: return "folder.badge.gearshape"
        case .thread: return "bubble.left"
        case .machine: return "server.rack"
        case .model: return "cpu"
        case .skill: return "sparkle"
        case .command: return "terminal"
        }
    }
}

/// The list that opens beside the caret when you type `@`, `$` or `/` in the message field.
/// The field reports the word before the caret; the controller fills the rows for the chat
/// the message goes to; the keys move in the list while it is open.
@Observable
@MainActor
final class ComposerMenu {
    /// The word the list is for. Nil while no trigger is before the caret.
    private(set) var trigger: ComposerSyntax.Trigger?
    private(set) var items: [ComposerItem] = []
    /// The highlight, the rows' frames and the pointer, as in the chat list.
    let picker = PickerState()
    /// The start of the word, in the island's window (top-left origin).
    private(set) var anchor: CGRect?
    /// Esc closed the list for the word that starts here. It stays closed until that word ends.
    @ObservationIgnored private var dismissed: (location: Int, kind: ComposerSyntax.Trigger.Kind)?
    /// What a skill, model or folder is called, for the chips of the destination chat.
    var vocabulary = ComposerSyntax.Vocabulary()

    /// The controller fills the rows for a word (see `ComposerCandidates`).
    @ObservationIgnored var onQuery: ((ComposerSyntax.Trigger) -> Void)?
    /// The field replaces a range of the draft with a pick.
    @ObservationIgnored var replace: ((NSRange, String) -> Void)?

    var isOpen: Bool { trigger != nil && !items.isEmpty }

    /// The field's caret moved or its text changed.
    func update(trigger new: ComposerSyntax.Trigger?, anchor rect: CGRect?) {
        if let d = dismissed, new?.range.location != d.location || new?.kind != d.kind { dismissed = nil }
        let shown = dismissed == nil ? new : nil
        guard shown != trigger else {
            if let rect, rect != anchor, shown != nil { anchor = rect }
            return
        }
        let sameWord = shown != nil && shown?.range.location == trigger?.range.location && shown?.kind == trigger?.kind
        trigger = shown
        if let rect { anchor = rect }
        guard let shown else { items = []; return }
        if !sameWord { items = [] }
        onQuery?(shown)
    }

    /// New rows for the word. Rows for an older word are dropped.
    func show(_ rows: [ComposerItem], for word: ComposerSyntax.Trigger) {
        guard word == trigger else { return }
        if rows.map(\.id) != items.map(\.id) { picker.byPointer = false; picker.index = 0 }
        items = rows
        picker.count = rows.count
        picker.index = min(picker.index, max(rows.count - 1, 0))
    }

    /// Esc: the list closes, the text stays.
    func dismiss() {
        guard let trigger else { return }
        dismissed = (trigger.range.location, trigger.kind)
        self.trigger = nil
        items = []
    }

    /// ⏎, Tab or a click: the word becomes the pick.
    func accept(_ index: Int? = nil) {
        let i = index ?? picker.index
        guard let trigger, items.indices.contains(i) else { return }
        let item = items[i]
        self.trigger = nil
        items = []
        replace?(trigger.range, item.insert)
    }

    func close() {
        trigger = nil
        items = []
        dismissed = nil
    }
}

// MARK: - The rows for a chat

/// Finds the rows for the chat the message goes to, as T3's composer does
/// (`composerThreadItems.ts`, `composerModelMentions.ts`, `providerSkillSearch.ts`,
/// `composerSlashCommandSearch.ts`). Threads, projects and machines come from the store;
/// skills, commands and models from the chat's server (`server.getConfig`); files from
/// `projects.searchEntries`, or from git on this Mac when T3 does not allow the search.
@MainActor
final class ComposerCandidates {
    let store: Store
    init(store: Store) { self.store = store }

    /// Each environment's providers and own label, as `server.getConfig` gave them.
    private var configs: [String: (providers: [JSON], label: String?, settings: JSON, at: Date)] = [:]
    private var loadingConfig: Set<String> = []
    /// Workspace snapshots asked for already, by environment, instance and folder.
    private var refreshed: Set<String> = []
    /// Environments whose token may not search files (T3 wants `filesystem:read`).
    private var noFileSearch: Set<String> = []
    private var localFiles: [String: (paths: [String], folders: Set<String>, at: Date)] = [:]

    /// A fake provider list, for the check (`--composer-menu`).
    func demoConfig(environmentId: String, providers: [JSON], label: String, settings: JSON = [:]) {
        configs[environmentId] = (providers, label, settings, .distantFuture)
        onVocabulary?()
    }
    /// Called when a provider list arrives, so the field can name its skill chips.
    var onVocabulary: (() -> Void)?

    // MARK: The chat

    /// Where the message goes: a chat, or a new chat in a project (`new:<env>/<projectId>`).
    private struct Chat {
        let key: String
        let environmentId: String
        let cwd: String?
        let instance: String?
    }

    private func chat(_ key: String?) -> Chat? {
        guard let key else { return nil }
        if let project = store.newChatProject(key) { return newChat(key, project: project) }
        guard let thread = store.threads[key], let env = thread["environmentId"].string else { return nil }
        let cwd = thread["worktreePath"].string ?? store.project(for: thread)?["workspaceRoot"].string
        return Chat(key: key, environmentId: env, cwd: cwd,
                    instance: thread["providerInstanceId"].string ?? thread["modelSelection"]["instanceId"].string)
    }

    /// A new chat works in its project's folder, with the provider of the project's default
    /// model: what `launchChat` gives T3. Until the machine's settings are here, or when the
    /// project has no default model, the first ready provider.
    private func newChat(_ key: String, project: JSON) -> Chat? {
        guard let env = project["environmentId"].string else { return nil }
        let config = configs[env]
        let model = config.map { Store.projectSetting("defaultModelSelection", project: project, settings: $0.settings) }
        let instance = model?["instanceId"].string
            ?? config?.providers.first(where: Self.ready)?["instanceId"].string
        return Chat(key: key, environmentId: env, cwd: project["workspaceRoot"].string, instance: instance)
    }

    /// The names the field shows for this chat's chips.
    func vocabulary(for key: String?) -> ComposerSyntax.Vocabulary {
        guard let chat = chat(key), let providers = configs[chat.environmentId]?.providers else { return .init() }
        var v = ComposerSyntax.Vocabulary()
        if let provider = providers.first(where: { $0["instanceId"].string == chat.instance }) {
            for skill in skills(of: provider, cwd: chat.cwd) {
                v.skills[skill["name"].string ?? ""] = Self.skillLabel(skill)
            }
        }
        for provider in providers where Self.ready(provider) {
            let inst = provider["instanceId"].string ?? ""
            for model in models(of: provider, cwd: chat.cwd) {
                guard let slug = model["slug"].string else { continue }
                v.models[inst + "/" + slug] = model["name"].string ?? slug
            }
        }
        v.folders = localFiles[chat.cwd ?? ""]?.folders ?? []
        return v
    }

    /// Loads the chat's providers ahead of the first `$`, so its chips show at once.
    func prepare(for key: String?) {
        guard let chat = chat(key) else { return }
        loadConfig(chat.environmentId, then: { [weak self] in
            guard let self, let chat = self.chat(chat.key) else { return }
            self.refreshSnapshot(chat)
        })
    }

    // MARK: Search

    /// Fills the list for a word: what is known at once, then the files when they come.
    func search(_ word: ComposerSyntax.Trigger, menu: ComposerMenu, key: String?) {
        guard let chat = chat(key) else { menu.show([], for: word); return }
        switch word.kind {
        case .skill:
            menu.show(skillRows(chat, query: word.query), for: word)
            if configs[chat.environmentId] == nil {
                loadConfig(chat.environmentId) { [weak self] in
                    guard let self, let chat = self.chat(chat.key) else { return }
                    menu.show(self.skillRows(chat, query: word.query), for: word)
                }
            }
        case .slash:
            menu.show(commandRows(chat, word: word), for: word)
            if configs[chat.environmentId] == nil {
                loadConfig(chat.environmentId) { [weak self] in
                    guard let self, let chat = self.chat(chat.key) else { return }
                    menu.show(self.commandRows(chat, word: word), for: word)
                }
            }
        case .path:
            let known = threadRows(chat, query: word.query) + machineRows(chat, query: word.query)
                + modelRows(chat, query: word.query) + projectRows(chat, query: word.query)
            menu.show(known, for: word)
            Task { [weak self] in
                guard let self else { return }
                let files = await self.fileRows(chat, query: word.query)
                menu.show(known + files, for: word)
            }
        }
    }

    /// Chats by title, on this machine and the linked ones, not this chat. A word is needed.
    private func threadRows(_ chat: Chat, query: String) -> [ComposerItem] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return [] }
        let ranked: [(Int, String, JSON)] = store.threads.compactMap { key, t in
            guard key != chat.key, t["archivedAt"].isNull, t["deletedAt"].isNull,
                  t["lineage"]["parentThreadId"].isNull,
                  let title = t["title"].string, let score = Self.score(title.lowercased(), q) else { return nil }
            return (score, title, t)
        }.sorted { ($0.0, $0.1) < ($1.0, $1.1) }
        return ranked.prefix(5).compactMap { _, title, t in
            guard let env = t["environmentId"].string, let id = t["id"].string else { return nil }
            let label = ComposerSyntax.contextLabel(title, kind: "thread")
            let link = ComposerSyntax.contextLink(kind: "thread", contextId: ComposerSyntax.contextId(kind: "thread", id: id), label: label)
            let machine = env == chat.environmentId ? nil : environmentName(env)
            return ComposerItem(id: "thread:\(env)/\(id)", kind: .thread, label: title,
                                detail: machine.map { "Thread on \($0)" } ?? "Thread", insert: link + " ")
        }
    }

    /// The other machines, by name. A word is needed.
    private func machineRows(_ chat: Chat, query: String) -> [ComposerItem] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return [] }
        var envs: [(String, String)] = store.linked.values.map { ($0.id, $0.label) }
        if let local = store.environmentId { envs.append((local, environmentName(local) ?? "This Mac")) }
        return envs.filter { $0.0 != chat.environmentId && $0.1.lowercased().contains(q) }
            .sorted { $0.1 < $1.1 }
            .map { id, label in
                let link = ComposerSyntax.contextLink(kind: "environment",
                                                      contextId: ComposerSyntax.contextId(kind: "environment", id: id), label: label)
                return ComposerItem(id: "environment:\(id)", kind: .machine, label: label, detail: "Machine", insert: link + " ")
            }
    }

    /// Models of the ready providers, from two characters, at most eight.
    private func modelRows(_ chat: Chat, query: String) -> [ComposerItem] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard q.count >= 2, let providers = configs[chat.environmentId]?.providers else { return [] }
        var ranked: [(Int, ComposerItem)] = []
        for provider in providers where Self.ready(provider) {
            let inst = provider["instanceId"].string ?? ""
            let shown = provider["displayName"].string ?? inst
            for model in models(of: provider, cwd: chat.cwd) {
                guard let slug = model["slug"].string, model["isLegacy"].bool != true, model["isUnavailable"].bool != true else { continue }
                let name = model["name"].string ?? slug
                let score = [Self.score(name.lowercased(), q), Self.score(slug.lowercased(), q).map { $0 + 1 },
                             Self.score(shown.lowercased(), q).map { $0 + 40 }].compactMap { $0 }.min()
                guard let score else { continue }
                ranked.append((score, ComposerItem(id: "model:\(inst)/\(slug)", kind: .model, label: name, detail: shown,
                                                   insert: ComposerSyntax.modelMention(instance: inst, slug: slug) + " ")))
            }
        }
        return ranked.sorted { ($0.0, $0.1.label) < ($1.0, $1.1.label) }.prefix(8).map(\.1)
    }

    /// Projects on the chat's machine, by name or folder. A word is needed. A pick is a link
    /// to the project's folder.
    private func projectRows(_ chat: Chat, query: String) -> [ComposerItem] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return [] }
        let prefix = chat.environmentId + "/"
        return store.projects.filter { $0.key.hasPrefix(prefix) }.values.compactMap { p -> ComposerItem? in
            guard p["archivedAt"].isNull, p["deletedAt"].isNull, let root = p["workspaceRoot"].string,
                  !root.hasSuffix("/.t3/scratch") else { return nil }
            let title = p["title"].string ?? (root as NSString).lastPathComponent
            guard title.lowercased().contains(q) || (root as NSString).lastPathComponent.lowercased().contains(q) else { return nil }
            return ComposerItem(id: "project:\(root)", kind: .project, label: title, detail: "Project",
                                insert: ComposerSyntax.fileLink(root) + " ")
        }
        .sorted { $0.label.lowercased() < $1.label.lowercased() }
        .prefix(5).map { $0 }
    }

    /// Files and folders in the chat's folder.
    private func fileRows(_ chat: Chat, query: String) async -> [ComposerItem] {
        guard let cwd = chat.cwd else { return [] }
        let q = query.trimmingCharacters(in: .whitespaces)
        if !noFileSearch.contains(chat.environmentId), let rpc = store.rpc(for: chat.environmentId) {
            do {
                let result = try await rpc.call("projects.searchEntries", ["cwd": .string(cwd), "query": .string(q), "limit": .number(80)])
                return (result["entries"].array ?? []).compactMap { e in
                    guard let path = e["path"].string else { return nil }
                    return Self.fileItem(path, folder: e["kind"].string == "directory")
                }
            } catch {
                // Most likely the token's scope; the error says so. Ask no more this run.
                noFileSearch.insert(chat.environmentId)
            }
        }
        // Without T3's search: this Mac's own folders only.
        guard chat.environmentId == store.environmentId else { return [] }
        let index = await localIndex(cwd)
        return Self.rankFiles(index.paths, folders: index.folders, query: q.lowercased())
    }

    private static func fileItem(_ path: String, folder: Bool) -> ComposerItem {
        let name = (path as NSString).lastPathComponent
        let parent = (path as NSString).deletingLastPathComponent
        return ComposerItem(id: "file:\(path)", kind: folder ? .folder : .file, label: name,
                            detail: parent.isEmpty ? nil : parent, insert: ComposerSyntax.fileLink(path) + " ")
    }

    /// Files then folders, by how well the name, then the path, fits the word.
    private static func rankFiles(_ paths: [String], folders: Set<String>, query: String) -> [ComposerItem] {
        guard !query.isEmpty else {
            return (folders.sorted().prefix(8) + paths.prefix(12)).map { fileItem($0, folder: folders.contains($0)) }
        }
        var ranked: [(Int, String)] = []
        for path in paths + folders.sorted() {
            let lower = path.lowercased()
            let name = (lower as NSString).lastPathComponent
            guard let s = score(name, query) ?? score(lower, query).map({ $0 + 30 }) else { continue }
            ranked.append((s, path))
        }
        return ranked.sorted { ($0.0, $0.1.count, $0.1) < ($1.0, $1.1.count, $1.1) }.prefix(80)
            .map { fileItem($0.1, folder: folders.contains($0.1)) }
    }

    /// The files git knows in a folder, kept for half a minute.
    private func localIndex(_ cwd: String) async -> (paths: [String], folders: Set<String>) {
        if let hit = localFiles[cwd], Date().timeIntervalSince(hit.at) < 30 { return (hit.paths, hit.folders) }
        let paths = await Task.detached(priority: .userInitiated) { Self.gitFiles(cwd) }.value
        var folders = Set<String>()
        for path in paths {
            var parent = (path as NSString).deletingLastPathComponent
            while !parent.isEmpty, folders.insert(parent).inserted { parent = (parent as NSString).deletingLastPathComponent }
        }
        localFiles[cwd] = (paths, folders, Date())
        return (paths, folders)
    }

    nonisolated private static func gitFiles(_ cwd: String) -> [String] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["-C", cwd, "ls-files", "--cached", "--others", "--exclude-standard"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return [] }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return [] }
        return String(decoding: data, as: UTF8.self).split(separator: "\n").prefix(50_000).map(String.init)
    }

    /// The chat's skills, enabled and yours to call, by T3's ranking.
    private func skillRows(_ chat: Chat, query: String) -> [ComposerItem] {
        guard let provider = provider(chat) else { return [] }
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let ranked: [(Int, JSON)] = skills(of: provider, cwd: chat.cwd).compactMap { skill in
            guard !q.isEmpty else { return (0, skill) }
            return Self.skillScore(skill, q).map { ($0, skill) }
        }
        return ranked.sorted { ($0.0, $0.1["name"].string ?? "") < ($1.0, $1.1["name"].string ?? "") }.prefix(50).map { _, skill in
            let name = skill["name"].string ?? ""
            return ComposerItem(id: "skill:\(name)", kind: .skill, label: Self.skillLabel(skill),
                                detail: skill["shortDescription"].string ?? skill["description"].string, insert: "$\(name) ")
        }
    }

    /// T3's `scoreProviderSkill`: the name, the shown name, then the descriptions.
    private static func skillScore(_ skill: JSON, _ q: String) -> Int? {
        let fields: [(String, Int)] = [((skill["name"].string ?? "").lowercased(), 0), (skillLabel(skill).lowercased(), 1),
                                       ((skill["shortDescription"].string ?? "").lowercased(), 20),
                                       ((skill["description"].string ?? "").lowercased(), 30)]
        return fields.compactMap { value, base in score(value, q, fuzzy: base < 20).map { $0 + base } }.min()
    }

    /// T3's `/` list: at the start of the message the agent's own commands, and anywhere the
    /// chat's skills as `/skill:name` rows while T3's "Show skills in the slash menu" is on. A
    /// command with a shown skill's name is left out; a skill row writes `$name`, as `$` does.
    private func commandRows(_ chat: Chat, word: ComposerSyntax.Trigger) -> [ComposerItem] {
        guard let provider = provider(chat) else { return [] }
        let shownSkills = showSkillsInSlashMenu() ? skills(of: provider, cwd: chat.cwd) : []
        let skillNames = Set(shownSkills.compactMap { $0["name"].string?.lowercased() })
        let snapshot = snapshot(of: provider, cwd: chat.cwd)
        let commands = !word.atPromptStart ? [] : (snapshot?["slashCommands"].array ?? provider["slashCommands"].array ?? [])
            .filter { !skillNames.contains(($0["name"].string ?? "").lowercased()) }
        let q = word.query.trimmingCharacters(in: .whitespaces).lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        // T3's `searchSlashCommandItems`: by score, then commands before skills, then by name.
        var ranked: [(score: Int, tie: String, item: ComposerItem)] = []
        for c in commands {
            guard let name = c["name"].string else { continue }
            let about = (c["description"].string ?? "").lowercased()
            let best = q.isEmpty ? 0 : [Self.score(name.lowercased(), q), Self.score(about, q, fuzzy: false).map { $0 + 20 }].compactMap { $0 }.min()
            guard let best else { continue }
            ranked.append((best, "1\u{0}" + name, ComposerItem(id: "command:\(name)", kind: .command, label: "/" + name,
                                                               detail: c["description"].string, insert: "/\(name) ")))
        }
        for skill in shownSkills {
            guard let name = skill["name"].string else { continue }
            let best: Int?
            if q.isEmpty || q == "skill" { best = 0 } else {
                let sq = q.hasPrefix("skill:") ? String(q.dropFirst("skill:".count)) : q
                best = (sq.isEmpty ? 0 : Self.skillScore(skill, sq)) ?? ("skill".hasPrefix(q) ? Int.max : nil)
            }
            guard let best else { continue }
            ranked.append((best, "2\u{0}" + name, ComposerItem(id: "skill:\(name)", kind: .skill, label: "/skill:" + name,
                                                               detail: skill["shortDescription"].string ?? skill["description"].string,
                                                               insert: "$\(name) ")))
        }
        if !q.isEmpty { ranked.sort { ($0.score, $0.tie) < ($1.score, $1.tie) } }
        return ranked.prefix(50).map(\.item)
    }

    /// T3's "Show skills in the slash menu", a setting of T3's own window on this Mac.
    var showSkillsInSlashMenu: () -> Bool = { T3ClientSettings.showSkillsInSlashMenu }

    // MARK: Providers

    private func provider(_ chat: Chat) -> JSON? {
        configs[chat.environmentId]?.providers.first { $0["instanceId"].string == chat.instance }
    }

    private static func ready(_ provider: JSON) -> Bool {
        provider["enabled"].bool != false && (provider["status"].string ?? "ready") == "ready"
    }

    private func snapshot(of provider: JSON, cwd: String?) -> JSON? {
        guard let cwd else { return nil }
        return provider["workspaceSnapshots"].array?.first { $0["cwd"].string == cwd }
    }

    /// `resolveProviderSkillsForCwd`, then only the enabled ones you may call, once by name.
    private func skills(of provider: JSON, cwd: String?) -> [JSON] {
        let all = snapshot(of: provider, cwd: cwd)?["skills"].array ?? provider["skills"].array ?? []
        var seen = Set<String>()
        return all.filter { s in
            guard s["enabled"].bool != false, s["userInvocable"].bool != false, let name = s["name"].string else { return false }
            return seen.insert(name).inserted
        }
    }

    private func models(of provider: JSON, cwd: String?) -> [JSON] {
        snapshot(of: provider, cwd: cwd)?["models"].array ?? provider["models"].array ?? []
    }

    static func skillLabel(_ skill: JSON) -> String {
        let shown = skill["displayName"].string?.trimmingCharacters(in: .whitespaces) ?? ""
        return shown.isEmpty ? skill["name"].string ?? "" : shown
    }

    private func environmentName(_ id: String) -> String? {
        if id == store.environmentId { return configs[id]?.label ?? Host.current().localizedName }
        return store.linked[id]?.label
    }

    private func loadConfig(_ env: String, then done: (() -> Void)? = nil) {
        if let hit = configs[env], Date().timeIntervalSince(hit.at) < 300 { done?(); return }
        guard !loadingConfig.contains(env), let rpc = store.rpc(for: env) else { return }
        loadingConfig.insert(env)
        Task { [weak self] in
            let config = try? await rpc.call("server.getConfig", [:])
            guard let self else { return }
            self.loadingConfig.remove(env)
            guard let config else { return }
            self.configs[env] = (config["providers"].array ?? [], config["environment"]["label"].string, config["settings"], Date())
            self.onVocabulary?()
            done?()
        }
    }

    /// A chat in a folder T3 has not scanned yet: asks for its skills and commands, once.
    private func refreshSnapshot(_ chat: Chat) {
        guard let cwd = chat.cwd, let instance = chat.instance, let provider = provider(chat),
              snapshot(of: provider, cwd: cwd) == nil else { return }
        let key = [chat.environmentId, instance, cwd].joined(separator: "\u{1F}")
        guard refreshed.insert(key).inserted, let rpc = store.rpc(for: chat.environmentId) else { return }
        Task { [weak self] in
            guard let result = try? await rpc.call("server.refreshProviders", ["instanceId": .string(instance), "cwd": .string(cwd)]),
                  let providers = result["providers"].array, let self, let old = self.configs[chat.environmentId] else { return }
            self.configs[chat.environmentId] = (providers, old.label, old.settings, old.at)
            self.onVocabulary?()
        }
    }

    // MARK: Ranking

    /// T3's `scoreQueryMatch` with its usual bases: exact, prefix, after a separator,
    /// anywhere, then the letters in order. Lower is better. `value` and `query` are lowercased.
    static func score(_ value: String, _ query: String, fuzzy: Bool = true) -> Int? {
        guard !value.isEmpty, !query.isEmpty else { return nil }
        let penalty = min(64, max(0, value.count - query.count))
        if value == query { return 0 }
        if value.hasPrefix(query) { return 2 + penalty }
        for marker in [" ", "-", "_", "/", "."] {
            if let r = value.range(of: marker + query) {
                return 4 + value.distance(from: value.startIndex, to: r.lowerBound) * 2 + penalty
            }
        }
        if let r = value.range(of: query) { return 6 + value.distance(from: value.startIndex, to: r.lowerBound) * 2 + penalty }
        guard fuzzy else { return nil }
        var it = value.makeIterator(), gaps = 0, first: Int?, at = -1
        for q in query {
            var found = false
            while let c = it.next() {
                at += 1
                if c == q { found = true; break }
                if first != nil { gaps += 1 }
            }
            guard found else { return nil }
            if first == nil { first = at }
        }
        return 100 + (first ?? 0) * 2 + gaps * 3 + penalty
    }
}

// MARK: - The list

/// The composer's list: the chat list's highlight, rows and motion, in a small glass card.
struct ComposerMenuView: View {
    let menu: ComposerMenu

    static let width: CGFloat = 360

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                ZStack(alignment: .topLeading) {
                    PickerHighlight(ui: menu.picker, proxy: proxy)
                    ComposerRows(menu: menu)
                }
                .coordinateSpace(.named("pickerRows"))
                .padding(4)
            }
            .scrollIndicators(.never)
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: 232)
            .fixedSize(horizontal: false, vertical: true)
            .modifier(EdgeFade(length: 16))
            .onContinuousHover(coordinateSpace: .local) { phase in
                switch phase {
                case .active(let p):
                    menu.picker.pointer = CGPoint(x: p.x, y: p.y - 4)
                    menu.picker.pickUnderPointer()
                case .ended:
                    menu.picker.pointer = nil
                }
            }
            .onScrollGeometryChange(for: CGFloat.self, of: { $0.contentOffset.y + $0.contentInsets.top }) { _, y in
                menu.picker.scrollY = y
                if menu.picker.byPointer { menu.picker.pickUnderPointer() }
            }
        }
        .frame(width: Self.width)
        .background(.black.opacity(0.55), in: .rect(cornerRadius: 14))
        .glassEffect(.regular, in: .rect(cornerRadius: 14))
    }
}

/// The rows. Like the chat list's, they never read the highlight.
private struct ComposerRows: View {
    let menu: ComposerMenu

    /// Fixed colours, not the glass's adaptive ones. The glass picks its text colour from what
    /// is behind it: a render without the glass drew the labels dark on the dark card, and a
    /// bright picture under the list could do the same on screen.
    static let primary = Color.white
    static let secondary = Color.white.opacity(0.55)

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(menu.items.enumerated()), id: \.element.id) { i, item in
                HStack(spacing: 8) {
                    Image(systemName: item.symbol)
                        .font(.system(size: 11)).foregroundStyle(Self.secondary)
                        .frame(width: 16)
                    Text(item.label).font(.system(size: 13, weight: .medium)).lineLimit(1)
                        .foregroundStyle(Self.primary)
                        .layoutPriority(1)
                    if let detail = item.detail, !detail.isEmpty {
                        Text(detail).font(.system(size: 12)).foregroundStyle(Self.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 8).frame(height: 28)
                .contentShape(Rectangle())
                .onTapGesture { menu.accept(i) }
                .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named("pickerRows")) }) { frame in
                    if menu.picker.rowFrames[i] != frame { menu.picker.rowFrames[i] = frame }
                }
                .id(i)
                .transition(.blurReplace)
            }
        }
        .animation(Motion.content, value: menu.items.map(\.id))
    }
}
