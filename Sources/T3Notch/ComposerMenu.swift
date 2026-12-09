import AppKit
import OSLog
import SwiftUI

/// One row of the composer's list: what it shows and what a pick writes into the draft.
struct ComposerItem: Identifiable, Equatable {
    enum Kind: Equatable { case file, folder, project, thread, machine, model, skill, command, pullRequest, notice }
    /// What a pick does besides writing `insert`: T3's own commands act on the chat.
    enum Action: Equatable {
        /// `/model`: the list shows the chat's models.
        case models
        /// A row of that list: the chat's model becomes this one.
        case setModel(instance: String, slug: String, name: String)
        /// `/clear`: the next message starts a fresh session.
        case clear
        /// A `#` row: the text is the link; the island keeps the record for the send.
        case pullRequest(ComposerSyntax.PullRequest)
        /// The quiet `@` row when a machine refuses file search: pair with it again.
        case pairAgain(environmentId: String)
    }
    let id: String
    let kind: Kind
    let label: String
    var detail: String?
    /// The text that replaces the typed word, in T3's format, with the space after it.
    let insert: String
    var action: Action?
    /// The icon's colour, when it says something (a pull request's state). Fixed colours only.
    var tint: Color?
    /// A check mark at the end of the row: the chat's current model.
    var current = false
    /// A project row's project, for its icon (`ProjectIcon`).
    var project: JSON?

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
        case .notice: return "key"
        case .pullRequest:
            guard case .pullRequest(let pr) = action else { return "arrow.triangle.pull" }
            switch pr.state {
            case "merged": return "arrow.triangle.merge"
            case "closed": return "xmark.circle"
            default: return pr.isDraft ? "circle.dashed" : "arrow.triangle.pull"
            }
        }
    }
}

/// The list that opens beside the caret when you type `@`, `$`, `/` or `#` in the message field.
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
    /// The controller runs a row's action. True: it handled the pick, so the menu writes nothing.
    @ObservationIgnored var onAction: ((ComposerItem, ComposerSyntax.Trigger) -> Bool)?

    /// The rows one level up and the row that opened this level, while a row's own list
    /// (`/model`) shows. Esc goes back to them.
    @ObservationIgnored private var parent: (items: [ComposerItem], index: Int)?
    var inSubmenu: Bool { parent != nil }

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
        parent = nil
        if let rect { anchor = rect }
        guard let shown else { items = []; return }
        if !sameWord { items = [] }
        onQuery?(shown)
    }

    /// New rows for the word. Rows for an older word, or for the level under a row's own
    /// list, are dropped.
    func show(_ rows: [ComposerItem], for word: ComposerSyntax.Trigger) {
        guard word == trigger, parent == nil else { return }
        setItems(rows)
    }

    private func setItems(_ rows: [ComposerItem], highlight: Int? = nil) {
        if rows.map(\.id) != items.map(\.id) { picker.byPointer = false; picker.index = 0 }
        items = rows
        picker.count = rows.count
        if let highlight { picker.index = highlight }
        picker.index = min(picker.index, max(rows.count - 1, 0))
    }

    /// A row's own list, one level down. The typed word stays; Esc comes back up.
    func push(_ rows: [ComposerItem]) {
        guard trigger != nil, !rows.isEmpty else { return }
        parent = (items, picker.index)
        setItems(rows, highlight: rows.firstIndex(where: \.current) ?? 0)
    }

    /// Esc: one level up, else the list closes and the text stays.
    func dismiss() {
        if let up = parent {
            parent = nil
            setItems(up.items, highlight: up.index)
            return
        }
        guard let trigger else { return }
        dismissed = (trigger.range.location, trigger.kind)
        self.trigger = nil
        items = []
    }

    /// ⏎, Tab or a click: the word becomes the pick, or the pick's action runs.
    func accept(_ index: Int? = nil) {
        let i = index ?? picker.index
        guard let trigger, items.indices.contains(i) else { return }
        let item = items[i]
        if item.action != nil, onAction?(item, trigger) == true { return }
        self.trigger = nil
        parent = nil
        items = []
        replace?(trigger.range, item.insert)
    }

    func close() {
        trigger = nil
        parent = nil
        items = []
        dismissed = nil
    }
}

// MARK: - The rows for a chat

/// Which of a call and its timeout ended first (`ComposerCandidates.timed`).
@MainActor private final class TimedOnce { var done = false }

/// Finds the rows for the chat the message goes to, as T3's composer does
/// (`composerThreadItems.ts`, `composerModelMentions.ts`, `providerSkillSearch.ts`,
/// `composerSlashCommandSearch.ts`). Threads, projects and machines come from the store;
/// skills, commands and models from the chat's server (`server.getConfig`); files from
/// `projects.searchEntries`, or from git on this Mac when T3 does not allow the search.
@MainActor
final class ComposerCandidates {
    let store: Store
    init(store: Store) { self.store = store }

    /// Each environment's providers, own label, settings and capabilities, as `server.getConfig` gave them.
    private var configs: [String: (providers: [JSON], label: String?, settings: JSON, capabilities: JSON, at: Date)] = [:]
    private var loadingConfig: Set<String> = []
    /// Workspace snapshots asked for already, by environment, instance and folder.
    private var refreshed: Set<String> = []
    /// Environments whose token may not search files (T3 wants `filesystem:read`), with T3's
    /// reason. Only a refusal of the scope counts: other failures are tried again.
    private var fileSearchRefused: [String: String] = [:]
    /// Environments paired again once this run because T3 refused their file search.
    private var pairedAgain: Set<String> = []
    /// Worktrees T3 no longer finds, by environment and folder: their chats search the
    /// project's folder for the rest of the run.
    private var goneWorktrees: Set<String> = []
    nonisolated static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "dev.t3notch.app", category: "composer")
    /// The live check prints each line too (`--composer-live`).
    nonisolated(unsafe) static var echo = false

    /// One line in the `composer` log: kinds, counts, times and reasons. Never a query, a
    /// title or a token.
    nonisolated static func note(error: Bool = false, _ line: String) {
        if error { log.error("\(line, privacy: .public)") } else { log.notice("\(line, privacy: .public)") }
        if echo { print("composer: \(line)"); fflush(stdout) }
    }
    private var localFiles: [String: (paths: [String], folders: Set<String>, at: Date)] = [:]

    /// A fake provider list, for the check (`--composer-menu`).
    func demoConfig(environmentId: String, providers: [JSON], label: String, settings: JSON = [:], capabilities: JSON = [:]) {
        configs[environmentId] = (providers, label, settings, capabilities, .distantFuture)
        onVocabulary?()
    }
    /// Fake pull requests by project id, for the check: `pullRequests.list` is not called.
    var demoPullRequests: [String: [JSON]]?
    /// How many selections the draft holds. T3 offers `/compact` only in an otherwise empty composer.
    var clipCount: () -> Int = { 0 }
    /// Called when a provider list arrives, so the field can name its skill chips.
    var onVocabulary: (() -> Void)?
    /// Called when an `@` search has its files too, for the live check.
    var onSearched: ((ComposerSyntax.Trigger) -> Void)?

    /// Loads the chat's providers (`server.getConfig`) and nothing else, for the live check.
    func loadProviders(for key: String?, then done: @escaping () -> Void) {
        guard let chat = chat(key) else { done(); return }
        loadConfig(chat.environmentId, then: done)
    }

    /// The chat's machine and its folder (a worktree or the project's, and whether it is on
    /// this Mac), for the live check. The folder's name stays out.
    func describeChat(_ key: String?) -> (environmentId: String, folder: String)? {
        guard let chat = chat(key) else { return nil }
        var folder = chat.thread?["worktreePath"].string != nil ? "worktree" : chat.cwd != nil ? "project folder" : "none"
        if let cwd = chat.cwd, chat.environmentId == store.environmentId {
            folder += FileManager.default.fileExists(atPath: cwd)
                ? " (on this Mac, git lists \(Self.gitFiles(cwd).count) files)" : " (missing on this Mac)"
        }
        return (chat.environmentId, folder)
    }

    // MARK: The chat

    /// Where the message goes: a chat, or a new chat in a project (`new:<env>/<projectId>`).
    private struct Chat {
        let key: String
        let environmentId: String
        let cwd: String?
        let instance: String?
        /// The chat's shell row. Nil for a new chat.
        var thread: JSON? = nil
        var project: JSON? = nil
    }

    private func chat(_ key: String?) -> Chat? {
        guard let key else { return nil }
        if let project = store.newChatProject(key) { return newChat(key, project: project) }
        guard let thread = store.threads[key], let env = thread["environmentId"].string else { return nil }
        let project = store.project(for: thread)
        let cwd = thread["worktreePath"].string ?? project?["workspaceRoot"].string
        return Chat(key: key, environmentId: env, cwd: cwd,
                    instance: thread["providerInstanceId"].string ?? thread["modelSelection"]["instanceId"].string,
                    thread: thread, project: project)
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
        return Chat(key: key, environmentId: env, cwd: project["workspaceRoot"].string, instance: instance, project: project)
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
        Self.note("trigger \(String(describing: word.kind)), query of \(word.query.count) characters")
        guard let chat = chat(key) else {
            Self.note("no rows: \(key == nil ? "no chat to send to" : "the chat is not in the list")")
            menu.show([], for: word)
            return
        }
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
        case .pullRequest:
            pullRequestSearch(chat, word: word, menu: menu)
        case .path:
            let known = knownRows(chat, query: word.query)
            menu.show(known, for: word)
            Task { [weak self] in
                guard let self else { return }
                let files = await self.fileRows(chat, query: word.query)
                menu.show(known + files, for: word)
                self.onSearched?(word)
            }
        }
    }

    /// The `@` rows the island has at once: chats, machines, models and projects. A bare `@`
    /// has no word to match, so it shows the projects and the other machines: T3 shows only
    /// files there, and the list must not look dead while the files load or when they fail.
    private func knownRows(_ chat: Chat, query: String) -> [ComposerItem] {
        let start = Date()
        let threads = threadRows(chat, query: query), machines = machineRows(chat, query: query)
        let models = modelRows(chat, query: query), projects = projectRows(chat, query: query)
        let ms = Int(Date().timeIntervalSince(start) * 1000)
        Self.note("search threads \(threads.count), machines \(machines.count), models \(models.count)\(self.configs[chat.environmentId] == nil ? " (no config yet)" : ""), projects \(projects.count) in \(ms) ms")
        return threads + machines + models + projects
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

    /// The other machines, by name. A bare `@` shows them all.
    private func machineRows(_ chat: Chat, query: String) -> [ComposerItem] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        var envs: [(String, String)] = store.linked.values.map { ($0.id, $0.label) }
        if let local = store.environmentId { envs.append((local, environmentName(local) ?? "This Mac")) }
        return envs.filter { $0.0 != chat.environmentId && (q.isEmpty || $0.1.lowercased().contains(q)) }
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

    /// Projects on the chat's machine, by name or folder. A bare `@` shows them all, the most
    /// recently changed first. A pick is a link to the project's folder.
    private func projectRows(_ chat: Chat, query: String) -> [ComposerItem] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let prefix = chat.environmentId + "/"
        let rows = store.projects.filter { $0.key.hasPrefix(prefix) }.values.compactMap { p -> (ComposerItem, Double)? in
            guard p["archivedAt"].isNull, p["deletedAt"].isNull, let root = p["workspaceRoot"].string,
                  !root.hasSuffix("/.t3/scratch") else { return nil }
            let title = p["title"].string ?? (root as NSString).lastPathComponent
            guard q.isEmpty || title.lowercased().contains(q) || (root as NSString).lastPathComponent.lowercased().contains(q) else { return nil }
            return (ComposerItem(id: "project:\(root)", kind: .project, label: title, detail: "Project",
                                 insert: ComposerSyntax.fileLink(root) + " ", project: p), p["updatedAt"].epochMs ?? 0)
        }
        let sorted = q.isEmpty ? rows.sorted { $0.1 > $1.1 } : rows.sorted { $0.0.label.lowercased() < $1.0.label.lowercased() }
        return sorted.prefix(5).map(\.0)
    }

    /// Files and folders in the chat's folder: T3's search, else git on this Mac. A chat whose
    /// worktree is gone (merged and cleaned up) searches its project's folder: T3 puts the
    /// worktree back there for the next turn, so the paths fit. When T3 refuses the search for
    /// want of `filesystem:read`, the machine is paired again once, silently; a second refusal
    /// shows one quiet row that offers it. Other failures are tried again on the next key.
    private func fileRows(_ chat: Chat, query: String) async -> [ComposerItem] {
        let env = chat.environmentId
        guard var cwd = chat.cwd else {
            Self.note("files: the chat has no folder (no worktree, project not in the list)")
            return []
        }
        let root = chat.project?["workspaceRoot"].string
        if let root, goneWorktrees.contains(env + "\u{1F}" + cwd) { cwd = root }
        let q = query.trimmingCharacters(in: .whitespaces)
        let start = Date()
        func ms() -> Int { Int(Date().timeIntervalSince(start) * 1000) }
        if let reason = fileSearchRefused[env] {
            Self.note("files: T3 refused the search before (\(reason))")
        } else if let rpc = store.rpc(for: env), rpc.isOpen {
            var reason = ""
            for _ in 0..<2 {
                do {
                    let folder = cwd
                    let result = try await Self.timed(10) {
                        try await rpc.call("projects.searchEntries", ["cwd": .string(folder), "query": .string(q), "limit": .number(80)])
                    }
                    let rows = (result["entries"].array ?? []).compactMap { e -> ComposerItem? in
                        guard let path = e["path"].string else { return nil }
                        return Self.fileItem(path, folder: e["kind"].string == "directory")
                    }
                    Self.note("search files (T3) \(rows.count) in \(ms()) ms")
                    return rows
                } catch {
                    reason = Self.failureReason(error, folder: cwd)
                    Self.note(error: true, "files: T3's search failed after \(ms()) ms: \(reason)")
                    guard reason.contains("workspace_root_not_found"), let root, root != cwd else { break }
                    Self.note("files: the chat's worktree is gone; searching its project's folder")
                    goneWorktrees.insert(env + "\u{1F}" + cwd)
                    cwd = root
                }
            }
            if Self.isScopeRefusal(reason) {
                if pairedAgain.insert(env).inserted {
                    Self.note("files: pairing again for filesystem:read")
                    Task { await store.pairAgain(env) }
                } else {
                    fileSearchRefused[env] = reason
                }
            }
        } else {
            Self.note("files: no open connection to the chat's machine")
        }
        let refusal = fileSearchRefused[env].map { _ in [Self.pairAgainRow(env)] } ?? []
        // Without T3's search: this Mac's own folders only.
        guard env == store.environmentId else { return refusal }
        let index = await localIndex(cwd)
        let rows = Self.rankFiles(index.paths, folders: index.folders, query: q.lowercased())
        Self.note("search files (git) \(rows.count) in \(ms()) ms")
        return rows + refusal
    }

    /// T3's reason for a failed search, short: its failure code and message, without the
    /// folder, which T3 names in both and the log does not need.
    private static func failureReason(_ error: Error, folder: String) -> String {
        var text = "\(error)"
        for form in [folder, folder.replacingOccurrences(of: "/", with: "\\/")] {
            text = text.replacingOccurrences(of: form, with: "<folder>")
        }
        if let data = text.data(using: .utf8), let json = try? JSON.parse(data),
           let failure = json.array?.first?["error"] ?? Optional(json["error"]), !failure.isNull {
            let parts = [failure["_tag"].string, failure["failure"].string, failure["message"].string].compactMap { $0 }
            if !parts.isEmpty { return String(parts.joined(separator: ": ").prefix(300)) }
        }
        return String(text.prefix(300))
    }

    /// The quiet row's pick: pair the machine again, then search its files again.
    func pairAgain(_ environmentId: String) {
        fileSearchRefused[environmentId] = nil
        Task { await store.pairAgain(environmentId) }
    }

    /// T3's answer when the token lacks a scope (`RpcAuthorization.ts`).
    static func isScopeRefusal(_ reason: String) -> Bool {
        reason.contains("missing required scope") || reason.contains("filesystem:read")
    }

    private static func pairAgainRow(_ environmentId: String) -> ComposerItem {
        ComposerItem(id: "pair-again:\(environmentId)", kind: .notice, label: "Files need a new pairing",
                     detail: "Pair again", insert: "", action: .pairAgain(environmentId: environmentId))
    }

    /// An answer within `seconds`, or a timeout error. The call itself runs on: T3's socket
    /// has no way to cancel a request.
    private static func timed<T>(_ seconds: Double, _ work: @escaping @MainActor () async throws -> T) async throws -> T {
        let once = TimedOnce()
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
            Task { @MainActor in
                do {
                    let value = try await work()
                    if !once.done { once.done = true; cont.resume(returning: value) }
                } catch {
                    if !once.done { once.done = true; cont.resume(throwing: error) }
                }
            }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(seconds))
                if !once.done { once.done = true; cont.resume(throwing: AppError.rpc("no answer in \(Int(seconds)) s")) }
            }
        }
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

    /// T3's `/` list (`useComposerMenuItems`): T3's own commands, then the agent's, then the
    /// chat's skills as `/skill:name` rows while T3's "Show skills in the slash menu" is on.
    /// The agent's commands, `/side`, `/btw` and `/clear` are offered only at the start of the
    /// message. A command with the name of a skill you may call is left out, as T3 does; a
    /// skill row writes `$name`, as `$` does.
    private func commandRows(_ chat: Chat, word: ComposerSyntax.Trigger) -> [ComposerItem] {
        guard let provider = provider(chat) else { return [] }
        let allSkills = skills(of: provider, cwd: chat.cwd)
        let shownSkills = showSkillsInSlashMenu() ? allSkills : []
        let skillNames = Set(allSkills.compactMap { $0["name"].string?.lowercased() })
        let builtIns = word.atPromptStart ? ownCommands(chat) : ownCommands(chat).filter { $0.id == "slash:model" }
        let fresh = builtIns.contains { $0.id == "slash:clear" }
        let snapshot = snapshot(of: provider, cwd: chat.cwd)
        let commands = !word.atPromptStart ? [] : (snapshot?["slashCommands"].array ?? provider["slashCommands"].array ?? [])
            .filter { c in
                let name = (c["name"].string ?? "").lowercased()
                // T3's `/clear` replaces the agent's; `/compact` needs a quiet, otherwise empty composer.
                return !skillNames.contains(name) && (name != "clear" || !fresh) && (name != "compact" || compactAvailable(chat, word: word))
            }
        let q = word.query.trimmingCharacters(in: .whitespaces).lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        // T3's `searchSlashCommandItems`: by score, then T3's commands, the agent's, skills, then by name.
        var ranked: [(score: Int, tie: String, item: ComposerItem)] = []
        for item in builtIns {
            let name = String(item.label.dropFirst())
            let about = (item.detail ?? "").lowercased()
            let best = q.isEmpty ? 0 : [Self.score(name, q), Self.score(about, q, fuzzy: false).map { $0 + 20 }].compactMap { $0 }.min()
            guard let best else { continue }
            ranked.append((best, "0\u{0}" + name, item))
        }
        for c in commands {
            guard let name = c["name"].string else { continue }
            let about = (c["description"].string ?? "").lowercased()
            let best = q.isEmpty ? 0 : [Self.score(name.lowercased(), q), Self.score(about, q, fuzzy: false).map { $0 + 20 }].compactMap { $0 }.min()
            guard let best else { continue }
            ranked.append((best, "1\u{0}" + name, ComposerItem(id: "command:\(name)", kind: .command, label: "/" + name,
                                                               detail: c["description"].string ?? c["input"]["hint"].string, insert: "/\(name) ")))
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

    /// T3's own commands for this chat, when T3 would offer them: `/model` (a chat's model),
    /// `/side` and `/btw` (a side chat, from a chat that is neither one nor a subagent, on a
    /// server with side chats), `/clear` (a fresh session, once the chat has messages and
    /// waits on nothing). A new chat has none: the island starts it with its project's model.
    private func ownCommands(_ chat: Chat) -> [ComposerItem] {
        guard let thread = chat.thread else { return [] }
        let capabilities = configs[chat.environmentId]?.capabilities ?? [:]
        var rows = [ComposerItem(id: "slash:model", kind: .command, label: "/model",
                                 detail: "Switch response model for this thread", insert: "", action: .models)]
        if capabilities["sideChats"].bool == true, thread["lineage"]["sideChat"].bool != true,
           thread["lineage"]["relationshipToParent"].string != "subagent" {
            rows.append(ComposerItem(id: "slash:side", kind: .command, label: "/side",
                                     detail: "Ask a side question in a new side chat", insert: "/side "))
            rows.append(ComposerItem(id: "slash:btw", kind: .command, label: "/btw", detail: "Same as /side", insert: "/btw "))
        }
        if capabilities["freshContext"].bool == true, Self.hasMessages(thread), thread["pendingRuntimeRequest"].isNull {
            rows.append(ComposerItem(id: "slash:clear", kind: .command, label: "/clear",
                                     detail: "Start a fresh session; earlier messages stay visible", insert: "", action: .clear))
        }
        return rows
    }

    /// T3's `compactSlashCommandAvailable`: a chat with a conversation that waits on nothing,
    /// and nothing in the composer but the word.
    private func compactAvailable(_ chat: Chat, word: ComposerSyntax.Trigger) -> Bool {
        guard let thread = chat.thread, Self.hasMessages(thread), thread["pendingRuntimeRequest"].isNull else { return false }
        return word.alone && clipCount() == 0
    }

    /// Whether T3 offers `/clear` for the chat with this key now.
    func canClear(_ key: String?) -> Bool { chat(key).map { ownCommands($0).contains { $0.id == "slash:clear" } } ?? false }
    /// Whether T3 offers `/side` for the chat with this key.
    func canSideChat(_ key: String?) -> Bool { chat(key).map { ownCommands($0).contains { $0.id == "slash:side" } } ?? false }

    static func hasMessages(_ thread: JSON) -> Bool {
        !thread["latestUserMessageAt"].isNull || (thread["visibleItemCount"].double ?? 0) > 0
    }

    /// `/model`'s list: the models of the chat's own provider, the chat's model marked. T3
    /// saves a pick of another provider only with the next message, so those are left out.
    func modelChoices(for key: String?) -> [ComposerItem] {
        guard let chat = chat(key), let thread = chat.thread, let provider = provider(chat) else { return [] }
        let inst = provider["instanceId"].string ?? ""
        let shown = provider["displayName"].string ?? inst
        let currentSlug = thread["modelSelection"]["instanceId"].string == inst ? thread["modelSelection"]["model"].string : nil
        return models(of: provider, cwd: chat.cwd).compactMap { model in
            guard let slug = model["slug"].string, model["isLegacy"].bool != true,
                  model["isUnavailable"].bool != true || slug == currentSlug else { return nil }
            let name = model["name"].string ?? slug
            var item = ComposerItem(id: "set-model:\(inst)/\(slug)", kind: .model, label: name, detail: shown, insert: "",
                                    action: .setModel(instance: inst, slug: slug, name: name))
            item.current = slug == currentSlug
            return item
        }
    }

    // MARK: Pull requests

    /// T3's limits for the `#` list: 99 asked for, 12 shown.
    private static let pullRequestListLimit = 99, pullRequestResultLimit = 12
    /// What `pullRequests.list` gave, by machine, project and words, for half a minute.
    private var pullRequestLists: [String: (result: JSON, at: Date)] = [:]
    private var pullRequestDetails: [String: JSON] = [:]

    /// The chat's project and its repository as T3 names it (`repositorySelector`): no list
    /// without both, as in T3.
    private func pullRequestScope(_ chat: Chat) -> (projectId: String, repository: String)? {
        guard let project = chat.project, let id = project["id"].string else { return nil }
        let identity = project["repositoryIdentity"]
        let repository = identity["displayName"].string
            ?? identity["owner"].string.flatMap { owner in identity["name"].string.map { "\(owner)/\($0)" } }
        guard let repository else { return nil }
        return (id, repository)
    }

    /// The `#` rows, as T3's: no words or a number lists the repository's pull requests and
    /// filters them by number (asking for the exact one when the list lacks it); words search
    /// on the host. Both wait 180 ms after the last key, as T3 does.
    private func pullRequestSearch(_ chat: Chat, word: ComposerSyntax.Trigger, menu: ComposerMenu) {
        guard let scope = pullRequestScope(chat) else { menu.show([], for: word); return }
        let query = word.query
        let isNumber = query.range(of: "^\\d*$", options: .regularExpression) != nil
        let listKey = [chat.environmentId, scope.projectId, isNumber ? "" : query].joined(separator: "\u{1F}")
        if let hit = pullRequestLists[listKey], Date().timeIntervalSince(hit.at) < 30 {
            menu.show(pullRequestRows(chat, scope: scope, list: hit.result, query: query), for: word)
            if !isNumber || query.isEmpty { return }
        }
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(180))
            guard let self, menu.trigger == word else { return }
            let list: JSON
            if let hit = self.pullRequestLists[listKey], Date().timeIntervalSince(hit.at) < 30 { list = hit.result }
            else {
                guard let fetched = await self.listPullRequests(chat, projectId: scope.projectId, query: isNumber ? nil : query) else {
                    menu.show([], for: word); return
                }
                self.pullRequestLists[listKey] = (fetched, Date())
                list = fetched
            }
            guard menu.trigger == word else { return }
            menu.show(self.pullRequestRows(chat, scope: scope, list: list, query: query), for: word)
            // A number the list lacks: T3 asks for that one pull request.
            guard isNumber, let number = Int(query), number > 0,
                  !(list["entries"].array ?? []).contains(where: { Self.sameRepository($0, scope) && $0["number"].double == Double(number) })
            else { return }
            let detailKey = [chat.environmentId, scope.projectId, scope.repository, String(number)].joined(separator: "\u{1F}")
            if self.pullRequestDetails[detailKey] == nil,
               let detail = await self.pullRequestDetail(chat, projectId: scope.projectId, repository: scope.repository, number: number) {
                self.pullRequestDetails[detailKey] = detail
            }
            guard menu.trigger == word, self.pullRequestDetails[detailKey] != nil else { return }
            menu.show(self.pullRequestRows(chat, scope: scope, list: list, query: query), for: word)
        }
    }

    private func listPullRequests(_ chat: Chat, projectId: String, query: String?) async -> JSON? {
        if let demo = demoPullRequests {
            let entries = (demo[projectId] ?? []).filter { e in
                guard let q = query?.lowercased(), !q.isEmpty else { return true }
                return Self.matchesPullRequest(e, q)
            }
            return ["entries": .array(entries), "providers": [["host": "github.com", "searchesOnHost": false]], "errors": []]
        }
        guard let rpc = store.rpc(for: chat.environmentId) else { return nil }
        var input: [String: JSON] = ["state": "all", "projectId": .string(projectId), "limit": .number(Double(Self.pullRequestListLimit))]
        if let query, !query.isEmpty { input["query"] = .string(String(query.prefix(200))) }
        return try? await rpc.call("pullRequests.list", .object(input))
    }

    private func pullRequestDetail(_ chat: Chat, projectId: String, repository: String, number: Int) async -> JSON? {
        if demoPullRequests != nil { return nil }
        guard let rpc = store.rpc(for: chat.environmentId) else { return nil }
        let detail = try? await rpc.call("pullRequests.detail", ["projectId": .string(projectId), "repository": .string(repository),
                                                                 "number": .number(Double(number))])
        return detail?["number"].double == Double(number) ? detail : nil
    }

    private static func sameRepository(_ entry: JSON, _ scope: (projectId: String, repository: String)) -> Bool {
        entry["projectId"].string == scope.projectId
            && (entry["repository"].string ?? "").trimmingCharacters(in: .whitespaces).lowercased()
            == scope.repository.trimmingCharacters(in: .whitespaces).lowercased()
    }

    /// T3's `filterComposerPullRequestMatches` (no words or a number) and
    /// `withLinkedComposerPullRequestsFirst` with `rankPullRequestMatches` (words). The pull
    /// requests linked to the chat come first.
    private func pullRequestRows(_ chat: Chat, scope: (projectId: String, repository: String), list: JSON, query: String) -> [ComposerItem] {
        let linked = (chat.thread?["pullRequests"].array ?? []).compactMap { link -> JSON? in
            let snap = link["snapshot"]
            guard link["source"].string != "stack-dismissed", !snap.isNull else { return nil }
            return ["projectId": .string(scope.projectId), "host": link["host"], "repository": link["repository"],
                    "number": link["number"], "url": link["url"], "title": snap["title"], "headBranch": snap["headBranch"],
                    "baseBranch": snap["baseBranch"], "state": snap["state"], "isDraft": snap["isDraft"],
                    "updatedAt": snap["updatedAt"].isNull ? link["linkedAt"] : snap["updatedAt"]]
        }
        let entries = list["entries"].array ?? []
        let matches: [JSON]
        if query.range(of: "^\\d*$", options: .regularExpression) != nil {
            let detailKey = [chat.environmentId, scope.projectId, scope.repository, query].joined(separator: "\u{1F}")
            var exact: [JSON] = []
            if let d = pullRequestDetails[detailKey], case .object(var o) = d {
                o["host"] = .string(URL(string: d["url"].string ?? "")?.host ?? "")
                o["projectId"] = .string(scope.projectId)
                exact = [.object(o)]
            }
            let n = Int(query)
            let fits = { (e: JSON) in query.isEmpty || e["number"].double.map { Int($0) == n || String(Int($0)).contains(query) } == true }
            let linkedFits = linked.filter(fits)
            let linkedKeys = Set(linkedFits.map(Self.pullRequestKey))
            var unique: [String: JSON] = [:], order: [String] = []
            for e in (exact + entries).filter({ Self.sameRepository($0, scope) && fits($0) }) + linkedFits {
                let k = Self.pullRequestKey(e)
                if unique[k] == nil { unique[k] = e; order.append(k) }
            }
            let isExact = { (e: JSON) in n != nil && e["number"].double.map { Int($0) } == n }
            matches = order.compactMap { unique[$0] }.enumerated().sorted { a, b in
                let (l, r) = (a.element, b.element)
                if isExact(l) != isExact(r) { return isExact(l) }
                let ll = linkedKeys.contains(Self.pullRequestKey(l)), rl = linkedKeys.contains(Self.pullRequestKey(r))
                if ll != rl { return ll }
                let lt = Self.time(l["updatedAt"]), rt = Self.time(r["updatedAt"])
                return lt != rt ? lt > rt : a.offset < b.offset
            }.map(\.element)
        } else {
            let providers = list["providers"].array ?? []
            let fold = Self.fold(query)
            let found = entries.filter { e in
                guard Self.sameRepository(e, scope) else { return false }
                let onHost = providers.first { $0["host"].string == e["host"].string }?["searchesOnHost"].bool == true
                return onHost || Self.matchesPullRequest(e, fold)
            }
            let ranked = found.enumerated().sorted { a, b in
                let ls = Self.pullRequestScore(a.element, fold), rs = Self.pullRequestScore(b.element, fold)
                if ls != rs { return ls > rs }
                let lt = Self.time(a.element["updatedAt"]), rt = Self.time(b.element["updatedAt"])
                return lt != rt ? lt > rt : a.offset < b.offset
            }.map(\.element)
            let byKey = Dictionary(ranked.map { (Self.pullRequestKey($0), $0) }, uniquingKeysWith: { a, _ in a })
            let words = fold.split(whereSeparator: \.isWhitespace).map(String.init)
            let first = linked.compactMap { l -> JSON? in
                if let m = byKey[Self.pullRequestKey(l)] { return m }
                let text = Self.fold("#\(Int(l["number"].double ?? 0)) \(l["title"].string ?? "") \(l["repository"].string ?? "") \(l["headBranch"].string ?? "")")
                return words.allSatisfy { text.contains($0) } ? l : nil
            }
            let firstKeys = Set(first.map(Self.pullRequestKey))
            matches = first + ranked.filter { !firstKeys.contains(Self.pullRequestKey($0)) }
        }
        return matches.prefix(Self.pullRequestResultLimit).compactMap { e in
            guard let number = e["number"].double.map({ Int($0) }), let url = e["url"].string else { return nil }
            let repository = e["repository"].string ?? scope.repository
            let pr = ComposerSyntax.PullRequest(number: number, title: e["title"].string ?? "", url: url,
                                                headBranch: e["headBranch"].string ?? "", baseBranch: e["baseBranch"].string ?? "",
                                                state: e["state"].string ?? "open", isDraft: e["isDraft"].bool ?? false,
                                                repository: repository)
            let sameRepository = repository.trimmingCharacters(in: .whitespaces).lowercased()
                == scope.repository.trimmingCharacters(in: .whitespaces).lowercased()
            let reference = ComposerSyntax.pullRequestReference(pr)
            return ComposerItem(id: "pull-request:\(scope.projectId):\(Self.pullRequestKey(e))", kind: .pullRequest,
                                label: "#\(number)", detail: sameRepository ? pr.title : "\(repository) \u{00B7} \(pr.title)",
                                insert: reference.link + " ", action: .pullRequest(pr), tint: Self.stateTint(pr))
        }
    }

    /// The state's colour, fixed: open green, draft grey, merged purple, closed red.
    private static func stateTint(_ pr: ComposerSyntax.PullRequest) -> Color {
        switch pr.state {
        case "merged": return Color(red: 0.64, green: 0.47, blue: 0.98)
        case "closed": return Color(red: 0.97, green: 0.40, blue: 0.40)
        default: return pr.isDraft ? Color.white.opacity(0.55) : Color(red: 0.35, green: 0.80, blue: 0.47)
        }
    }

    /// T3's `threadPullRequestKeyOf`: the host, the repository and the number.
    private static func pullRequestKey(_ e: JSON) -> String {
        let host = e["host"].string ?? URL(string: e["url"].string ?? "")?.host ?? ""
        return "\(host.lowercased())/\((e["repository"].string ?? "").lowercased())#\(Int(e["number"].double ?? 0))"
    }

    /// T3's `foldPullRequestCompletionSearch`.
    static func fold(_ text: String) -> String {
        text.lowercased().replacingOccurrences(of: "(?<=i)\u{0307}", with: "", options: .regularExpression)
            .precomposedStringWithCanonicalMapping.replacingOccurrences(of: "\u{03C2}", with: "\u{03C3}")
    }

    /// T3's `matchesPullRequestQuery`: every word in the number, title, repository, branch or author.
    private static func matchesPullRequest(_ e: JSON, _ query: String) -> Bool {
        let q = fold(query.trimmingCharacters(in: .whitespaces))
        guard !q.isEmpty else { return true }
        let hay = fold("#\(Int(e["number"].double ?? 0)) \(e["title"].string ?? "") \(e["repository"].string ?? "") \(e["headBranch"].string ?? "") \(e["author"]["login"].string ?? "")")
        return q.split(whereSeparator: \.isWhitespace).allSatisfy { hay.contains($0) }
    }

    /// T3's `scorePullRequestMatch`. Higher is better.
    private static func pullRequestScore(_ e: JSON, _ query: String) -> Int {
        let needle = fold(query.trimmingCharacters(in: .whitespaces))
        guard !needle.isEmpty else { return 0 }
        let number = needle.hasPrefix("#") ? String(needle.dropFirst()) : needle
        if String(Int(e["number"].double ?? -1)) == number { return 100 }
        let title = fold(e["title"].string ?? "")
        let terms = needle.split(whereSeparator: \.isWhitespace).map(String.init)
        if title == needle { return 90 }
        if title.contains(needle) { return 80 }
        if terms.count > 1, terms.allSatisfy({ title.contains($0) }) { return 70 }
        if fold(e["headBranch"].string ?? "").contains(needle) { return 60 }
        if fold(e["author"]["login"].string ?? "").contains(needle) { return 50 }
        if fold(e["repository"].string ?? "").contains(needle) { return 40 }
        if terms.contains(where: { title.contains($0) }) { return 30 }
        return 10
    }

    private static func time(_ value: JSON) -> Double {
        guard let s = value.string else { return 0 }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d.timeIntervalSince1970 }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)?.timeIntervalSince1970 ?? 0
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
            self.configs[env] = (config["providers"].array ?? [], config["environment"]["label"].string, config["settings"],
                                 config["environment"]["capabilities"], Date())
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
            self.configs[chat.environmentId] = (providers, old.label, old.settings, old.capabilities, old.at)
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
                    if let project = item.project {
                        ProjectIcon(project: project)
                    } else {
                        Image(systemName: item.symbol)
                            .font(.system(size: 11)).foregroundStyle(item.tint ?? Self.secondary)
                            .frame(width: 16)
                    }
                    Text(item.label).font(.system(size: 13, weight: .medium)).lineLimit(1)
                        .foregroundStyle(item.kind == .notice ? Self.secondary : Self.primary)
                        .layoutPriority(1)
                    if let detail = item.detail, !detail.isEmpty {
                        Text(detail).font(.system(size: 12)).foregroundStyle(Self.secondary)
                            // A path keeps both ends; a sentence or a title is cut at its end.
                            .lineLimit(1).truncationMode([.skill, .command, .pullRequest].contains(item.kind) ? .tail : .middle)
                    }
                    Spacer(minLength: 0)
                    if item.current {
                        Image(systemName: "checkmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(Self.secondary)
                    }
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
