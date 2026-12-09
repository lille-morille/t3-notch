import AppKit
import SwiftUI

/// `T3Notch --composer-live at [query] [--chat <thread id>] [--machine <name>]`: the `@` list. (`--composer-live projects [--shot <folder>]`: what ⌘N lists, see `newChatProjects`.)
/// against the real servers, with the saved tokens, and quits. It runs the app's own store and
/// search code read-only (`Store.readOnly`): no token is minted, no pairing asked for, nothing
/// is written in T3 or on disk, and the running app is left alone.
///
/// It prints the scope names each server grants, the chat it searches for (its machine and
/// whether it has a folder), the `composer` log lines, and the rows by kind: a count and the
/// first title of each kind. No token, query or other title is printed.
///
/// The chat is the island's chat (from the app's settings, when run from inside the app),
/// else the chat last changed on `--machine`, else the chat last changed anywhere.
@MainActor
enum ComposerLive {
    static func runIfAsked() {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--composer-live") else { return }
        func value(_ flag: String) -> String? {
            args.firstIndex(of: flag).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
        }
        var rest = Array(args[(i + 1)...].prefix { !$0.hasPrefix("--") })
        if rest.first == "at" { rest.removeFirst() }
        let projects = rest.first == "projects"
        let query = rest.first ?? ""
        Store.readOnly = true
        ComposerCandidates.echo = true
        Task { @MainActor in
            if projects { await newChatProjects(shot: value("--shot")) } else { await run(query: query, chat: value("--chat"), machine: value("--machine")) }
            exit(0)
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(90))
            say("gave up after 90 s")
            exit(1)
        }
        RunLoop.main.run()
    }

    private static func say(_ line: String) {
        print("composer-live: \(line)")
        fflush(stdout)
    }

    /// Waits for a condition, up to `seconds`. True when it held.
    private static func wait(_ seconds: Double, _ ok: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if ok() { return true }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return ok()
    }

    /// `--composer-live projects`: what ⌘N would list on the real servers, by machine, from the
    /// first moment after the start until the links have loaded. Counts only, no names.
    /// With `--shot <folder>`, it also draws the ⌘N rows and the ⌘K rows with their project
    /// icons to that folder, and prints which icon each project shows (with its name).
    private static func newChatProjects(shot: String?) async {
        say("read-only; bundle \(Bundle.main.bundleIdentifier ?? "none (bare binary: no island settings)")")
        guard T3Runtime.current() != nil else { say("T3 is not running here"); return }
        let store = Store()
        let start = Date()
        store.start()
        var last = ""
        func sample() {
            var parts = ["this Mac \(store.connection)"]
            func n(_ env: String) -> (all: Int, listed: Int) {
                (store.projects.keys.filter { $0.hasPrefix(env + "/") }.count,
                 store.newChatProjects.filter { ($0["key"].string ?? "").hasPrefix(env + "/") }.count)
            }
            if let env = store.environmentId { let c = n(env); parts.append("\(c.listed) of \(c.all) projects") }
            for env in store.linked.values.sorted(by: { $0.label < $1.label }) {
                let c = n(env.id)
                parts.append("\(env.label) \(env.state): \(c.listed) of \(c.all)")
            }
            let listed = store.newChatProjects.count
            let line = "⌘N lists \(listed)" + (listed == 0 ? " and says \"\(store.newChatEmptyReason(query: ""))\"" : "")
                + "; " + parts.joined(separator: ", ")
            if line != last { say(String(format: "%5.1f s  ", Date().timeIntervalSince(start)) + line); last = line }
        }
        let end = Date().addingTimeInterval(30)
        while Date() < end {
            sample()
            if store.connection == .connected, !store.linked.isEmpty,
               store.linked.values.allSatisfy({ $0.state != .connecting }), Date().timeIntervalSince(start) > 8 { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        sample()
        // Why a project is left out, by reason.
        let all = store.projects.values
        say("left out: \(all.filter { ($0["workspaceRoot"].string ?? "").hasSuffix("/.t3/scratch") }.count) scratch, "
            + "\(all.filter { !$0["deletedAt"].isNull }.count) deleted, \(all.filter { $0["key"].string == nil }.count) with no key")
        // The ranking on the real projects, with no draft (so no model call) and no selection.
        let picker = PickerState()
        picker.showProjects(fromList: false)
        let routing = NewChatRouting()
        routing.onOffer = { why, r in
            let rows = store.newChatPickerRows(query: "", ranking: r)
            let top = rows.first
            say("ranking (\(why)): \(rows.count) rows; top row: \(top?["current"].bool == true ? "current" : "not current")"
                + (top?["sure"].bool == true ? ", sure" : "") + (top?["environmentLabel"].string != nil ? ", on a linked machine" : ", on this Mac")
                + "; \(Set(r.probabilities.values.map { ($0 * 100).rounded() }).count) distinct scores; local \(routing.localMicros) µs")
        }
        routing.start(store: store, picker: picker, draft: "", clips: [], frontApp: NSWorkspace.shared.frontmostApplication)
        try? await Task.sleep(for: .seconds(1.5))
        if let shot { await drawRows(store, to: URL(fileURLWithPath: shot)) }
    }

    /// The ⌘N and ⌘K rows as the island draws them, once every icon has loaded (a still does
    /// not run the rows' own loading).
    private static func drawRows(_ store: Store, to dir: URL) async {
        let picker = Array(store.newChatPickerRows(query: "", ranking: NewChatRanking()))
        let chats = Array(store.pickerRows(query: "").filter { $0["newChat"].bool != true }.prefix(12))
        func project(_ row: JSON) -> JSON? { store.projects[Store.projectKey(for: row)] }
        var seen = Set<String>()
        let projects = (picker + chats).compactMap(project).filter { seen.insert($0["key"].string ?? "").inserted }
        let started = Date()
        for p in projects { await ProjectIcons.shared.load(ProjectIcon.look(p)) }
        say(String(format: "icons loaded in %.1f s", Date().timeIntervalSince(started)))
        for p in projects {
            say("  \(p["title"].string ?? "-")\(p["environmentLabel"].string.map { " (\($0))" } ?? ""): \(ProjectIcons.shared.shown(p))")
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        func write(_ rows: [JSON], _ name: String) {
            let view = VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, r in ThreadRow(thread: r, project: project(r), now: Date()) }
            }
            .padding(10).frame(width: 400).background(.black, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .environment(\.colorScheme, .dark)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            guard let image = renderer.nsImage, let tiff = image.tiffRepresentation,
                  let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return }
            try? png.write(to: dir.appendingPathComponent(name))
            say("wrote \(name)")
        }
        write(picker, "live-new-chat-picker.png")
        write(chats, "live-chat-list.png")
    }

    private static func run(query: String, chat wantedChat: String?, machine: String?) async {
        say("read-only; bundle \(Bundle.main.bundleIdentifier ?? "none (bare binary: no island settings)")")
        guard let runtime = T3Runtime.current() else { say("T3 is not running here"); return }
        guard let saved = Auth.savedToken() else { say("no saved token: the app has not connected here"); return }
        say("this Mac: token recorded with \(Auth.grantedScopes.joined(separator: ", "))")
        let local = await Auth.serverScopes(httpBase: runtime.httpBase, token: saved)
        say("this Mac: T3 grants \(local?.joined(separator: ", ") ?? "unknown (no answer)")")

        let store = Store()
        store.start()
        guard await wait(20, { store.connection == .connected }) else {
            say("this Mac: not connected: \(store.connection)")
            return
        }
        // The links, then each linked machine's socket and both shells.
        _ = await wait(5, { !store.linked.isEmpty })
        _ = await wait(25, { store.linked.values.allSatisfy { $0.state != .connecting } })
        _ = await wait(5, { !store.threads.isEmpty })
        try? await Task.sleep(for: .seconds(2))
        func count(_ env: String) -> (threads: Int, projects: Int) {
            let prefix = env + "/"
            return (store.threads.keys.filter { $0.hasPrefix(prefix) }.count, store.projects.keys.filter { $0.hasPrefix(prefix) }.count)
        }
        if let env = store.environmentId {
            let c = count(env)
            say("this Mac: connected, \(c.threads) chats, \(c.projects) projects")
        }
        for env in store.linked.values.sorted(by: { $0.label < $1.label }) {
            let c = count(env.id)
            var line = "\(env.label): \(env.state), \(c.threads) chats, \(c.projects) projects"
            if let saved = LinkedCredentials.get(env.id) {
                line += "; pairing asked \((saved.asked ?? []).joined(separator: ", ")), granted \((saved.granted ?? []).joined(separator: ", "))"
            } else {
                line += "; no saved pairing"
            }
            say(line)
            if let base = env.httpBase, let token = env.token {
                let scopes = await Auth.serverScopes(httpBase: base, token: token)
                say("\(env.label): T3 grants \(scopes?.joined(separator: ", ") ?? "unknown (no answer)")")
            }
        }

        // The chat the list is for.
        func newest(_ keys: [String]) -> String? {
            keys.filter { store.isDestination($0) && store.threads[$0]?["lineage"]["parentThreadId"].isNull == true }
                .max { (store.threads[$0]?["updatedAt"].epochMs ?? 0) < (store.threads[$1]?["updatedAt"].epochMs ?? 0) }
        }
        var key: String?
        var how = ""
        if let wantedChat {
            key = store.threads.keys.first { $0 == wantedChat || $0.hasSuffix("/" + wantedChat) }
            how = "the chat asked for"
        } else if let machine {
            let ids = store.linked.values.filter { $0.label.lowercased().contains(machine.lowercased()) }.map(\.id)
                + (["this mac", "local"].contains(machine.lowercased()) ? [store.environmentId].compactMap { $0 } : [])
            key = newest(store.threads.keys.filter { k in ids.contains { k.hasPrefix($0 + "/") } })
            how = "the chat last changed on \(machine)"
        } else if let destination = store.destination {
            key = destination
            how = "the island's chat"
        } else {
            key = newest(Array(store.threads.keys))
            how = "the chat last changed"
        }
        guard let key else { say("no chat found (\(how))"); return }
        let candidates = ComposerCandidates(store: store)
        guard let chat = candidates.describeChat(key) else { say("the chat is not in the list"); return }
        let machineName = chat.environmentId == store.environmentId ? "this Mac"
            : store.linked[chat.environmentId]?.label ?? "an unknown machine"
        say("chat: \(how), on \(machineName), folder: \(chat.folder)")

        // Models need the chat's providers, as in the island once it has opened.
        var loaded = false
        candidates.loadProviders(for: key) { loaded = true }
        _ = await wait(10, { loaded })

        // The real path from here: the trigger, the list's state and the search.
        let text = "@" + query
        guard let trigger = ComposerSyntax.trigger(in: text, caret: (text as NSString).length) else {
            say("no trigger in the typed word")
            return
        }
        let menu = ComposerMenu()
        var done = false
        menu.onQuery = { candidates.search($0, menu: menu, key: key) }
        candidates.onSearched = { if $0 == trigger { done = true } }
        func pass(_ name: String) async {
            done = false
            menu.close()
            let start = Date()
            menu.update(trigger: trigger, anchor: nil)
            let atOnce = menu.items
            let settled = await wait(15, { done })
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            say("\(name): \(atOnce.count) rows at once; \(settled ? "files done in \(ms) ms" : "files still loading after \(ms) ms")")
            let kinds: [ComposerItem.Kind] = [.thread, .machine, .model, .project, .file, .folder, .notice]
            for kind in kinds {
                let rows = menu.items.filter { $0.kind == kind }
                guard let first = rows.first else { continue }
                say("  \(kind): \(rows.count), first \"\(first.label)\"")
            }
            say("  menu \(menu.isOpen ? "opens" : "stays closed") with \(menu.items.count) rows")
        }
        await pass("first search")
        // The next key: after a refusal and a new pairing, or a search that has warmed up.
        try? await Task.sleep(for: .seconds(3))
        await pass("second search")
    }
}
