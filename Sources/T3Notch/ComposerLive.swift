import AppKit

/// `T3Notch --composer-live at [query] [--chat <thread id>] [--machine <name>]`: the `@` list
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
        let query = rest.first ?? ""
        Store.readOnly = true
        ComposerCandidates.echo = true
        Task { @MainActor in
            await run(query: query, chat: value("--chat"), machine: value("--machine"))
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
