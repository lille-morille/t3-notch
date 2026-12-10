import AppKit

/// Checks for the composer's references. Neither connects to T3 or sends anything.
///
/// `T3Notch --composer-menu [at|skill|slash|mention|newchat|hash|commands|model] [--composer-pick] [--composer-shot <png>]` opens the
/// island on fake chats, types a trigger into the message field, and prints the rows the list
/// shows. The rows come from the real matching code: chats and projects from the fake store,
/// skills, commands and models from a fake provider list, files from git in this checkout.
/// `--composer-pick` takes the highlighted row a moment later and prints the draft and the
/// message the island would send. `--composer-keys` instead presses keys through the app's
/// event queue (↓, ⌃N, ↑, Esc, then `$re`, Tab, ⌫ twice and ⌘Z twice) and prints the list
/// and the draft after each.
/// `--composer-shot` saves a picture of the island once the list is at rest (no row has
/// changed for a moment, so no row is mid-animation), from the screen with `screencapture`,
/// glass and all. Without Screen Recording it saves the island as it draws itself, without
/// the glass. `slash` also prints the rows mid-message and with T3's skills option off.
/// `newchat` sends the message to a new chat in the fake project (`new:<env>/<projectId>`)
/// and prints the `$`, `/` and `@` rows there: the project's folder and default provider.
/// `hash` types `#` and prints the pull requests of a fake list, then a number and words.
/// `commands` types `/` (T3's own commands first), then runs `/clear`, a written `/side` and
/// an empty `/side`, and prints the commands the island would send. `model` opens `/model`,
/// steps into its list, backs out with Esc, and takes the second model.
/// `projects` presses ⌘K, then ⌘N (the new-chat picker, with a project on a linked machine),
/// Esc twice, ⌘N alone, ⌃N and ⌃P, ⌫, ⌘N, then types "sto" and ⏎, and prints the list after
/// each. Then the ranking with fake routing signals: the front app on a chat in another
/// project, an editor window that names one, a rule that names one, no signal (the fallback
/// order), and a model answer that comes after ⌃N (the order holds until the search changes).
/// With `--composer-shot <folder>` it saves 1-palette, 2-picker, 3-filtered, 4-new-chat,
/// 5-front-app and 6-late-result there.
///
/// `T3Notch --composer-payload` prints, and quits: the message command for a draft with one
/// reference of each kind, and the formats for some hard cases (to compare with T3's code).
@MainActor
final class ComposerCheck {
    enum Kind: String { case at, skill, slash, mention, newchat, hash, commands, model, projects }

    nonisolated(unsafe) static var kind: Kind?
    static let pick = CommandLine.arguments.contains("--composer-pick")
    static let keys = CommandLine.arguments.contains("--composer-keys")
    static var shot: String? {
        let args = CommandLine.arguments
        return args.firstIndex(of: "--composer-shot").flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
    }

    static func parseArguments() {
        let args = CommandLine.arguments
        if args.contains("--composer-payload") {
            Store.demo = true
            MainActor.assumeIsolated { printPayload() }
            exit(0)
        }
        guard let i = args.firstIndex(of: "--composer-menu") else { return }
        kind = args.indices.contains(i + 1) ? Kind(rawValue: args[i + 1]) ?? .at : .at
        Store.demo = true
    }

    private let panel: PanelController
    private let store: Store
    private let kind: Kind

    init(panel: PanelController, store: Store, kind: Kind) {
        self.panel = panel
        self.store = store
        self.kind = kind
    }

    // MARK: The fake world

    static let threadId = "check"
    /// This checkout, so the file rows are real files.
    static var checkout: String { FileManager.default.currentDirectoryPath }

    static func fill(_ store: Store) {
        store.demoConnect()
        let now = ISO8601DateFormatter().string(from: Date())
        func thread(_ id: String, _ title: String, project: String = "p-check") -> JSON {
            .object(["id": .string(id), "title": .string(title), "projectId": .string(project), "providerInstanceId": "claudeAgent",
                     "lineage": ["parentThreadId": .null], "createdAt": .string(now), "updatedAt": .string(now),
                     "status": "idle", "activityRunStatus": "idle", "deletedAt": .null, "archivedAt": .null,
                     "settledAt": .null, "pinnedAt": .null, "branch": .null, "pendingRuntimeRequest": .null,
                     "modelSelection": ["instanceId": "claudeAgent", "model": "claude-opus-5-5"], "runtimeMode": "full-access",
                     "latestUserMessageAt": .string(now)])
        }
        // The chat has a pull request linked, which `#` lists first.
        var main = thread(threadId, "Plan the release")
        if case .object(var o) = main {
            o["pullRequests"] = [["source": "branch", "host": "github.com", "repository": "acme/t3-notch", "number": .number(12),
                                  "url": "https://github.com/acme/t3-notch/pull/12", "linkedAt": "2026-11-20T10:00:00Z",
                                  "snapshot": ["title": "Ship the release notes", "headBranch": "release-notes", "baseBranch": "main",
                                               "state": "open", "isDraft": false, "updatedAt": "2026-11-20T10:00:00Z"]]]
            main = .object(o)
        }
        store.demoApply(["kind": "snapshot", "snapshot": [
            "snapshotSequence": .number(1),
            "threads": [main, thread("check-store", "Store refactor"),
                        thread("check-docs", "Write the release notes"),
                        thread("check/odd id", "Stories for the onboarding", project: "p-stories")],
            "projects": [["id": "p-check", "title": "t3-notch", "workspaceRoot": .string(checkout),
                          "repositoryIdentity": ["owner": "acme", "name": "t3-notch", "displayName": "acme/t3-notch"]],
                         ["id": "p-stories", "title": "storybook", "workspaceRoot": "/tmp/storybook"]],
        ]])
        store.focusedThreadId = ChatKey.make("demo", threadId)
    }

    static let providers: [JSON] = [
        ["instanceId": "claudeAgent", "driver": "claudeAgent", "displayName": "Claude", "enabled": true, "status": "ready",
         "models": [["slug": "claude-opus-5-5", "name": "Opus 5.5"], ["slug": "claude-sonnet-5-5", "name": "Sonnet 5.5"]],
         "slashCommands": [["name": "compact", "description": "Summarize the conversation"],
                           ["name": "review", "description": "Review the current changes"],
                           ["name": "init", "description": "Write an AGENTS.md for this project"],
                           ["name": "memory", "description": "Edit what the agent remembers"],
                           ["name": "code-review", "description": "Same name as a skill, so hidden"]],
         "skills": [["name": "code-review", "description": "Review a diff for bugs", "path": "/x", "enabled": true],
                    ["name": "ui-design", "displayName": "UI design", "description": "A method for interfaces", "path": "/y", "enabled": true],
                    ["name": "release-notes", "description": "Write the notes for a release", "path": "/r", "enabled": true],
                    ["name": "swift-check", "shortDescription": "Build and test a Swift package", "path": "/s", "enabled": true],
                    ["name": "refactor", "description": "Rename and move code safely", "path": "/f", "enabled": true],
                    ["name": "off", "description": "Turned off", "path": "/o", "enabled": false],
                    ["name": "hidden", "description": "Not yours to call", "path": "/z", "enabled": true, "userInvocable": false]],
         "workspaceSnapshots": []],
        ["instanceId": "codex", "driver": "codex", "displayName": "Codex", "enabled": true, "status": "ready",
         "models": [["slug": "gpt-6.2-sol", "name": "GPT-6.2-Sol"]], "slashCommands": [], "skills": [], "workspaceSnapshots": []],
    ]

    /// The fake `pullRequests.list` of the check's project.
    static let pullRequests: [JSON] = {
        func pr(_ n: Int, _ title: String, _ head: String, _ state: String, draft: Bool = false, _ updated: String,
                repository: String = "acme/t3-notch") -> JSON {
            ["projectId": "p-check", "host": "github.com", "repository": .string(repository), "number": .number(Double(n)),
             "title": .string(title), "url": .string("https://github.com/\(repository)/pull/\(n)"), "headBranch": .string(head),
             "baseBranch": "main", "state": .string(state), "isDraft": .bool(draft), "updatedAt": .string(updated),
             "author": ["login": "dev"]]
        }
        return [pr(48, "Add pull requests to the composer", "composer-hash", "open", "2026-12-06T12:00:00Z"),
                pr(47, "Store refactor for linked machines", "store-links", "merged", "2026-12-05T12:00:00Z"),
                pr(45, "Draft: notch status colours", "status-colours", "open", draft: true, "2026-12-04T12:00:00Z"),
                pr(41, "Drop the old picker", "old-picker", "closed", "2026-12-01T12:00:00Z"),
                pr(14, "Fix the store when T3 restarts", "store-restart", "merged", "2026-11-02T12:00:00Z"),
                pr(9, "Other repository's change", "other", "open", "2026-12-06T13:00:00Z", repository: "acme/other")]
    }()

    // MARK: --composer-menu

    func run() {
        Self.fill(store)
        // The project's default model is Claude's, so a new chat there has Claude's skills.
        panel.composerCandidates.demoConfig(environmentId: "demo", providers: Self.providers, label: "This Mac",
                                            settings: ["defaultModelSelection": ["instanceId": "claudeAgent", "model": "claude-opus-5-5"]],
                                            capabilities: ["sideChats": true, "freshContext": true])
        panel.composerCandidates.demoPullRequests = ["p-check": Self.pullRequests]
        Store.onDemoCommand = { Self.log("would dispatch: " + String(decoding: $0.encoded(), as: UTF8.self)) }
        if kind == .newchat { store.focusedThreadId = ChatKey.newChat(project: ChatKey.make("demo", "p-check")) }
        if kind == .projects {
            store.demoApply(["kind": "snapshot", "snapshot": [
                "snapshotSequence": .number(1), "threads": [],
                "projects": [["id": "p-home", "title": "home", "workspaceRoot": "/home/dev/home"]],
            ]], environmentId: "vps", label: "vps")
        }
        store.onDemoSend = { text, steer, clips in Self.log("sent (demo, nothing left the app): \(text) steer=\(steer) clips=\(clips)") }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            self?.panel.expand()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { self?.type() }
        }
    }

    private func type() {
        // A check started from a shell may not make the island key: put the caret in the field.
        func find(_ view: NSView) -> DraftTextView? {
            view as? DraftTextView ?? view.subviews.lazy.compactMap(find).first
        }
        guard let content = panel.panel.contentView, let field = find(content) else { Self.log("no message field"); return }
        if panel.panel.firstResponder !== field { panel.panel.makeFirstResponder(field) }
        guard panel.panel.firstResponder === field else { Self.log("the message field takes no focus"); return }
        if kind == .projects { projectSteps(); return }
        let text = switch kind {
        case .at: "Look at @sto"
        case .skill: "Use $"
        case .slash: "/"
        case .mention: #"Read @AGENTS.md and @"docs/My File.md" "#
        case .newchat: "Use $"
        case .hash: "See #"
        case .commands: "/"
        case .model: "/mo"
        case .projects: ""
        }
        field.insertText(text, replacementRange: field.selectedRange())
        Self.log("typed \(text)")
        if kind == .mention { mentionChips(field); return }
        atRest { [weak self] in self?.report() }
    }

    /// Calls `then` once the list is open and its rows have not changed for longer than their
    /// animation (`Motion.content`), so a picture shows no row mid-transition.
    private func atRest(_ then: @escaping () -> Void) {
        let menu = panel.ui.composer
        let start = Date()
        func poll(_ last: [String], _ since: Date) {
            let now = menu.isOpen ? menu.items.map(\.id) : []
            let changed = now != last
            let still = changed ? 0 : Date().timeIntervalSince(since)
            if (!now.isEmpty && still > 0.8) || Date().timeIntervalSince(start) > 8 {
                Self.log("at rest after \(String(format: "%.1f", Date().timeIntervalSince(start))) s")
                then()
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { poll(now, changed ? Date() : since) }
        }
        poll([], start)
    }

    private func printRows(_ menu: ComposerMenu) {
        Self.log("list open: \(menu.isOpen), \(menu.items.count) rows")
        for (i, item) in menu.items.enumerated() {
            Self.log("  \(i == menu.picker.index ? ">" : " ") \(item.kind) \(item.label) | \(item.detail ?? "") | \(item.insert)")
        }
    }

    private func report() {
        let menu = panel.ui.composer
        printRows(menu)
        if let shot = Self.shot { save(to: shot) }
        if kind == .slash, !Self.keys, !Self.pick { slashVariants(); return }
        if kind == .newchat { newChatVariants(); return }
        if kind == .hash, !Self.keys, !Self.pick { hashVariants(); return }
        if kind == .commands { commandVariants(); return }
        if kind == .model { modelSteps(); return }
        if Self.keys { pressKeys(); return }
        guard Self.pick else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self else { return }
            menu.accept()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                Self.log("draft: \(self.panel.ui.draft)")
                Self.log("list open after the pick: \(menu.isOpen)")
                let command = self.store.messageCommand(self.panel.ui.draft.trimmingCharacters(in: .whitespacesAndNewlines),
                                                        steer: false, threadId: Self.threadId, id: "check")
                Self.log("would send: " + String(decoding: JSON.object(command).encoded(), as: UTF8.self))
                if let shot = Self.shot { self.save(to: shot.replacingOccurrences(of: ".png", with: "-picked.png")) }
            }
        }
    }

    /// Each step: a key (code, characters, modifiers) or text to type, then what to print.
    private func pressKeys() {
        let menu = panel.ui.composer
        let steps: [(String, () -> Void)] = [
            ("↓", { self.post(125, "\u{F701}") }),
            ("⌃N", { self.post(45, "n", .control) }),
            ("↑", { self.post(126, "\u{F700}") }),
            ("Esc", { self.post(53, "\u{1B}") }),
            ("type \" $re\"", { (self.panel.panel.firstResponder as? NSTextView)?.insertText(" $re", replacementRange: NSRange(location: NSNotFound, length: 0)) }),
            ("Tab", { self.post(48, "\t") }),
            ("⌫", { self.post(51, "\u{7F}") }),
            ("⌫", { self.post(51, "\u{7F}") }),
            ("⌘Z", { self.post(6, "z", .command) }),
            ("⌘Z", { self.post(6, "z", .command) }),
        ]
        func run(_ i: Int) {
            guard i < steps.count else { return }
            steps[i].1()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                Self.log("after \(steps[i].0): list open \(menu.isOpen), row \(menu.picker.index) of \(menu.items.count)"
                         + (menu.items.indices.contains(menu.picker.index) ? " (\(menu.items[menu.picker.index].label))" : "")
                         + ", island \(self.panel.ui.mode), draft \(self.panel.ui.draft)")
                run(i + 1)
            }
        }
        run(0)
    }

    /// `projects`: the new-chat picker through its real keys.
    private func projectSteps() {
        let ui = panel.ui
        let folder = Self.shot
        // The keys go through the app's event queue (`NSApp.postEvent`), so through AppKit and the
        // island's key monitor, as a real press does. A locked screen gives no window the
        // keyboard: then the monitor refuses them (the `keys` log says so) and each key goes to
        // the island's key handler, then to the focused field, as the monitor and AppKit would.
        // While the key tap runs, it takes the island's shortcuts (`KeyLog.islandOwns`, such as ⌘N)
        // before AppKit, and the key monitor leaves them to it. A posted event never reaches the
        // tap, so such a key goes to the tap's callback (`feedForCheck`), as a real press does.
        func post(_ code: UInt16, _ characters: String, _ flags: NSEvent.ModifierFlags = []) {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                               timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: panel.panel.windowNumber, context: nil, characters: characters,
                                               charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) else { return }
            if panel.keyTap.isRunning, KeyLog.islandOwns(event), let cg = event.cgEvent {
                Self.log("  \(KeyLog.shortcut(event) ?? "key \(code)") through the key tap, kept: \(panel.keyTap.feedForCheck(cg))")
                return
            }
            guard !panel.panel.isKeyWindow else { NSApp.postEvent(event, atStart: false); return }
            if !panel.keyForCheck(event) { panel.panel.firstResponder?.keyDown(with: event) }
        }
        Self.log("island window key: \(panel.panel.isKeyWindow), key path: "
                 + (panel.panel.isKeyWindow ? "NSApp.postEvent (real queue and key monitor)" : "the island's key handler (no key window here)"))
        // The routing signals are fakes: no Accessibility read, none of the user's rules, no call.
        let routing = panel.newChatRouting
        routing.frontWindowForCheck = ("Finder", "")
        routing.rulesForCheck = ""
        routing.onOffer = { [weak self] why, r in
            guard let self else { return }
            let order = self.store.newChatOrder(r).map { p in
                let key = p["key"].string ?? ""
                return "\(p["title"].string ?? "-") \(String(format: "%.2f", r.probabilities[key] ?? 0))"
                    + (key == r.sure ? " sure" : "") + (key == r.current ? " current" : "")
            }
            Self.log("  ranking (\(why)): " + order.joined(separator: ", ") + (ui.picker.touched ? " (held, the list was touched)" : ""))
        }
        // Each case starts from the chat in view, with the list closed.
        func fresh(_ window: (String, String) = ("Finder", ""), rules: String = "", draft: String = "",
                   answer: (Double, [String: Double])? = nil, focus: String? = ChatKey.make("demo", Self.threadId)) {
            panel.setPicker(false)
            store.focusedThreadId = focus
            ui.draft = draft
            routing.frontWindowForCheck = window
            routing.rulesForCheck = rules
            routing.answerForCheck = answer.map { (delay: $0.0, probabilities: $0.1) }
        }
        func type(_ text: String) -> () -> Void {
            { for c in text { post([Character("s"): 1, "t": 17, "o": 31][c] ?? 0, String(c)) } }
        }
        let steps: [(String, () -> Void, String?)] = [
            // One ⌘N through the app's event queue, whatever the window: the key monitor must leave
            // it (to the key tap while it runs, or with no key window) and say so in the `keys`
            // log, so the list stays closed. The steps after it send the island's shortcuts as a
            // press reaches them (`post`).
            ("⌘N through the event queue", { self.post(45, "n", .command) }, nil),
            // One ⌘N into the session, as the keyboard sends it: the island's key tap must take
            // it (the `keys` log says "tap saw it") and keep it from every app.
            ("⌘N through the session", {
                Self.log("key tap \(self.panel.keyTap.isRunning ? "on" : "off")")
                let down = CGEvent(keyboardEventSource: nil, virtualKey: 45, keyDown: true)
                let up = CGEvent(keyboardEventSource: nil, virtualKey: 45, keyDown: false)
                down?.flags = .maskCommand
                up?.flags = .maskCommand
                down?.post(tap: .cghidEventTap)
                up?.post(tap: .cghidEventTap)
            }, nil),
            // A locked screen gives the tap no keys: the same events go to its callback directly.
            ("⌘N into the key tap's callback", {
                func key(_ code: CGKeyCode, _ flags: CGEventFlags) -> CGEvent? {
                    let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true)
                    e?.flags = flags
                    return e
                }
                guard let plain = key(0, []), let copy = key(8, .maskCommand), let n = key(45, .maskCommand) else { return }
                let start = ContinuousClock.now
                var kept = 0
                for _ in 0..<10_000 where self.panel.keyTap.feedForCheck(plain) { kept += 1 }
                let each = (ContinuousClock.now - start).seconds / 10_000 * 1e9
                Self.log("key tap: plain \"a\" kept \(kept) of 10000, \(Int(each)) ns each; "
                         + "⌘C kept \(self.panel.keyTap.feedForCheck(copy)); ⌘N kept \(self.panel.keyTap.feedForCheck(n))")
            }, "7-tap-n"),
            ("⌘K", { self.panel.setPicker(false); post(40, "k", .command) }, "1-palette"),
            ("⌘N", { post(45, "n", .command) }, "2-picker"),
            ("Esc", { post(53, "\u{1B}") }, nil),
            ("Esc", { post(53, "\u{1B}") }, nil),
            ("⌘N alone", { post(45, "n", .command) }, nil),
            ("⌃N", { post(45, "n", .control) }, nil),
            ("⌃P", { post(35, "p", .control) }, nil),
            ("⌫", { post(51, "\u{7F}") }, nil),
            ("⌘N", { post(45, "n", .command) }, nil),
            ("type sto", type("sto"), "3-filtered"),
            ("⏎", { post(36, "\r") }, "4-new-chat"),
            // Ranking: the app in front is T3 Code on a storybook chat, not the chat in view's
            // project: routing is sure, so storybook leads with the mark.
            ("front app T3 Code, ⌘N", { fresh(("T3 Code (Alpha)", "storybook / Stories for the onboarding")); post(45, "n", .command) }, "5-front-app"),
            // An editor whose window names storybook: a hint, not routing, so no mark.
            ("front app editor, ⌘N", { fresh(("Zed", "Button.tsx - storybook")); post(45, "n", .command) }, nil),
            ("rule names home, ⌘N", { fresh(rules: "Server and dotfiles work goes to home."); post(45, "n", .command) }, nil),
            ("equal, ⌘N", { fresh(); post(45, "n", .command) }, nil),
            ("equal, no chat in view, ⌘N", { fresh(focus: nil); post(45, "n", .command) }, nil),
            // A draft, so the model is asked; its answer (storybook) comes 1.5 s later, after ⌃N.
            ("draft, ⌘N", { fresh(draft: "Fix the flaky snapshot test", answer: (1.5, [ChatKey.make("demo", "check/odd id"): 0.95]))
                post(45, "n", .command) }, nil),
            ("⌃N before the late result", { post(45, "n", .control) }, "6-late-result"),
            ("type o", type("o"), nil),
        ]
        func run(_ i: Int) {
            guard i < steps.count else { fresh(); return }
            Self.log("step: \(steps[i].0)")
            steps[i].1()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                let rows = self.store.pickerRows(ui.picker)
                Self.log("after \(steps[i].0): list \(ui.pickerOpen ? (ui.picker.projects ? "projects" : "chats") : "closed")"
                         + (ui.pickerOpen ? ", search \"\(ui.picker.query)\", row \(ui.picker.index) of \(rows.count)" : "")
                         + (ui.pickerOpen && ui.picker.projects ? ", local ranking \(routing.localMicros) µs" : "")
                         + ", destination \(self.store.destination ?? "-") (\(self.store.destinationTitle ?? "-"))"
                         + ", message field focused \(self.panel.panel.firstResponder is DraftTextView)")
                if ui.pickerOpen {
                    for (n, r) in rows.prefix(8).enumerated() {
                        let project = self.store.projects[Store.projectKey(for: r)]?["title"].string ?? "-"
                        Self.log("  \(n == ui.picker.index ? ">" : " ") \(project) | \(r["title"].string ?? "")"
                                 + (r["environmentLabel"].string.map { " | on \($0)" } ?? "") + (r["current"].bool == true ? " | current" : "") + (r["sure"].bool == true ? " | sure" : ""))
                    }
                }
                if let folder, let name = steps[i].2 { self.save(to: folder + "/" + name + ".png") }
                run(i + 1)
            }
        }
        run(0)
    }

    private func post(_ code: UInt16, _ characters: String, _ flags: NSEvent.ModifierFlags = []) {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: panel.panel.windowNumber, context: nil, characters: characters,
                                           charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) else { return }
        NSApp.postEvent(event, atStart: false)
    }

    /// T3's older `@path` mentions in the field: they show as file chips, and no list opens.
    private func mentionChips(_ field: NSTextView) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self else { return }
            var chips = 0
            field.textStorage?.enumerateAttribute(.attachment, in: NSRange(location: 0, length: field.textStorage?.length ?? 0)) { value, _, _ in
                if value is ReferenceAttachment { chips += 1 }
            }
            Self.log("chips in the field: \(chips), list open: \(self.panel.ui.composer.isOpen), draft: \(self.panel.ui.draft)")
            if let shot = Self.shot { self.save(to: shot) }
        }
    }

    /// The `/` list mid-message (skills only), then with T3's skills option off (commands only).
    private func slashVariants() {
        let menu = panel.ui.composer
        guard let field = panel.panel.firstResponder as? NSTextView else { return }
        field.insertText("Use /", replacementRange: NSRange(location: 0, length: (field.string as NSString).length))
        Self.log("typed Use / (mid-message)")
        atRest { [weak self] in
            guard let self else { return }
            self.printRows(menu)
            self.panel.composerCandidates.showSkillsInSlashMenu = { false }
            field.insertText("/", replacementRange: NSRange(location: 0, length: (field.string as NSString).length))
            Self.log("typed / with T3's skills option off")
            self.atRest {
                self.printRows(menu)
                Self.log("typed Use / with the option off")
                field.insertText("Use /", replacementRange: NSRange(location: 0, length: (field.string as NSString).length))
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { Self.log("list open: \(menu.isOpen), \(menu.items.count) rows") }
            }
        }
    }

    /// In the new chat: `/` (commands and skills of the project's provider), then `@` (files of
    /// the project's folder, and the chats).
    private func newChatVariants() {
        let menu = panel.ui.composer
        guard let field = panel.panel.firstResponder as? NSTextView else { return }
        Self.log("destination: \(store.destination ?? "none"), title: \(store.destinationTitle ?? "none")")
        field.insertText("/", replacementRange: NSRange(location: 0, length: (field.string as NSString).length))
        Self.log("typed / in the new chat")
        atRest { [weak self] in
            guard let self else { return }
            self.printRows(menu)
            field.insertText("Look at @sto", replacementRange: NSRange(location: 0, length: (field.string as NSString).length))
            Self.log("typed Look at @sto in the new chat")
            self.atRest { self.printRows(menu) }
        }
    }

    /// `#` with a number (filtered by number, the exact one first), then with words (ranked).
    private func hashVariants() {
        let menu = panel.ui.composer
        guard let field = panel.panel.firstResponder as? NSTextView else { return }
        let steps = ["See #4", "See #store", "(#1"]
        func run(_ i: Int) {
            guard i < steps.count else { return }
            field.insertText(steps[i], replacementRange: NSRange(location: 0, length: (field.string as NSString).length))
            Self.log("typed \(steps[i])")
            atRest {
                self.printRows(menu)
                if i == 1, let shot = Self.shot { self.save(to: shot.replacingOccurrences(of: ".png", with: "-words.png")) }
                run(i + 1)
            }
        }
        run(0)
    }

    /// `/clear` from the list, then a message (a fresh session), a written `/side`, and an empty one.
    private func commandVariants() {
        let menu = panel.ui.composer
        guard let field = panel.panel.firstResponder as? NSTextView else { return }
        let key = store.destination ?? ""
        field.insertText("/cl", replacementRange: NSRange(location: 0, length: (field.string as NSString).length))
        Self.log("typed /cl")
        atRest { [weak self] in
            guard let self else { return }
            self.printRows(menu)
            menu.accept()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                Self.log("after /clear: draft \"\(self.panel.ui.draft)\", list open \(menu.isOpen), notice \(self.store.notice ?? "none"), armed \(self.store.freshArms.contains(key))")
                if let shot = Self.shot { self.save(to: shot.replacingOccurrences(of: ".png", with: "-notice.png")) }
                let command = self.store.messageCommand("Start over", steer: true, threadId: Self.threadId, id: "check",
                                                        fresh: self.store.freshArms.contains(key))
                Self.log("would send: " + String(decoding: JSON.object(command).encoded(), as: UTF8.self))
                self.panel.ui.draft = "/btw what does the store cache?"
                Self.log("send /btw what does the store cache?")
                self.panel.sendDraft(steer: false)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    Self.log("after /btw: draft \"\(self.panel.ui.draft)\", notice \(self.store.notice ?? "none")")
                    self.panel.ui.draft = "/side "
                    Self.log("send /side with no question")
                    self.panel.sendDraft(steer: false)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                        Self.log("after empty /side: draft \"\(self.panel.ui.draft)\", notice \(self.store.notice ?? "none")")
                    }
                }
            }
        }
    }

    /// `/model`: ⏎ opens the chat's models, Esc goes back one level, ⏎ again, ↓ and ⏎ take the second.
    private func modelSteps() {
        let menu = panel.ui.composer
        let steps: [(String, () -> Void)] = [
            ("⏎", { self.post(36, "\r") }),
            ("shot", { if let shot = Self.shot { self.save(to: shot.replacingOccurrences(of: ".png", with: "-models.png")) } }),
            ("Esc", { self.post(53, "\u{1B}") }),
            ("⏎", { self.post(36, "\r") }),
            ("⌃N", { self.post(45, "n", .control) }),
            ("⏎", { self.post(36, "\r") }),
            ("shot", { if let shot = Self.shot { self.save(to: shot.replacingOccurrences(of: ".png", with: "-picked.png")) } }),
        ]
        func run(_ i: Int) {
            guard i < steps.count else { return }
            steps[i].1()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                Self.log("after \(steps[i].0): list open \(menu.isOpen), submenu \(menu.inSubmenu), draft \"\(self.panel.ui.draft)\", notice \(self.store.notice ?? "none")")
                if steps[i].0 != "shot", menu.isOpen { self.printRows(menu) }
                run(i + 1)
            }
        }
        run(0)
    }

    /// The island's window from the screen, glass and all. Without Screen Recording, the
    /// island as it draws itself.
    private func save(to path: String) {
        let capture = Process()
        capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        capture.arguments = ["-x", "-o", "-l", String(panel.panel.windowNumber), path]
        if (try? capture.run()) != nil {
            capture.waitUntilExit()
            if capture.terminationStatus == 0, let image = NSImage(contentsOfFile: path), image.isValid {
                Self.log("saved \(path) (screen)")
                return
            }
        }
        guard let view = panel.panel.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { return }
        do {
            try png.write(to: URL(fileURLWithPath: path))
            Self.log("saved \(path) (drawn, no glass)")
        } catch {
            Self.log("could not save \(path): \(error.localizedDescription)")
        }
    }

    static func log(_ line: String) {
        print("composer-check: \(line)")
        fflush(stdout)
    }

    // MARK: --composer-payload

    private static func printPayload() {
        let store = Store()
        fill(store)
        let thread = "check-store", odd = "check/odd id"
        // A pull request picked with `#`: the pick keeps its record, as the island does.
        let pr = ComposerSyntax.PullRequest(number: 48, title: "Add pull requests to the composer",
                                            url: "https://github.com/acme/t3-notch/pull/48", headBranch: "composer-hash",
                                            baseBranch: "main", state: "open", isDraft: false, repository: "acme/t3-notch")
        let reference = ComposerSyntax.pullRequestReference(pr)
        store.pullRequestRecords[reference.record["contextId"].string ?? ""] = reference.record
        let draft = [
            "Compare", ComposerSyntax.fileLink("Sources/T3Notch/Store.swift"),
            "with", ComposerSyntax.contextLink(kind: "thread", contextId: ComposerSyntax.contextId(kind: "thread", id: thread), label: "Store refactor"),
            "and", ComposerSyntax.contextLink(kind: "thread", contextId: ComposerSyntax.contextId(kind: "thread", id: odd), label: "Stories [for] the\nonboarding"),
            "on", ComposerSyntax.contextLink(kind: "environment", contextId: ComposerSyntax.contextId(kind: "environment", id: "demo"), label: "This Mac"),
            "using $code-review and", ComposerSyntax.modelMention(instance: "claudeAgent", slug: "claude-opus-5-5"),
            "in", ComposerSyntax.fileLink(checkout), "for", reference.link, "",
        ].joined(separator: " ")
        log("draft: \(draft)")
        var vocabulary = ComposerSyntax.Vocabulary()
        vocabulary.skills = ["code-review": "code-review"]
        vocabulary.models = ["claudeAgent/claude-opus-5-5": "Opus 5.5"]
        for token in ComposerSyntax.tokens(in: draft, vocabulary: vocabulary) {
            log("chip: \(token.kind) \"\(token.label)\" at \(token.range.location)+\(token.range.length)")
        }
        let command = store.messageCommand(draft.trimmingCharacters(in: .whitespacesAndNewlines), steer: false,
                                           threadId: threadId, id: "check")
        log("command: " + String(decoding: JSON.object(command).encoded(), as: UTF8.self))
        // After `/clear`: the same message as a fresh session, which T3 never steers.
        let fresh = store.messageCommand("Start over", steer: true, threadId: threadId, id: "check", fresh: true)
        log("fresh command: " + String(decoding: JSON.object(fresh).encoded(), as: UTF8.self))
        for text in ["/side why?", "/btw  two\nlines", "/SIDE", "/sidebar x", "x /side y"] {
            log("side chat \(text.debugDescription) -> \(ComposerSyntax.sideChatCommand(text).map { $0.debugDescription } ?? "no")")
        }
        for text in ["/clear", " /CLEAR  ", "/clear now", "/clearx"] {
            log("clear \(text.debugDescription) -> \(ComposerSyntax.isClearCommand(text))")
        }
        let gitlab = ComposerSyntax.PullRequest(number: 3, title: "  A\n  title  ", url: "https://gitlab.com/a/b/-/merge_requests/3",
                                                headBranch: "x", baseBranch: "main", state: "merged", isDraft: false, repository: "a/b")
        log("gitlab record: " + String(decoding: ComposerSyntax.pullRequestReference(gitlab).record.encoded(), as: UTF8.self))
        // Hard cases, to compare with T3's own functions.
        for path in ["src", "README", "Makefile", "a b/c (1).ts", "notes/x#1?.md", "http:/odd", "docs/", "_x*y.md", "日本/語.md", "/Users/me/My Project"] {
            log("fileLink \(path) -> \(ComposerSyntax.fileLink(path))")
        }
        for id in ["abc-123", "check/odd id", String(repeating: "x", count: 130), "ünï"] {
            log("contextId thread \(id) -> \(ComposerSyntax.contextId(kind: "thread", id: id))")
        }
        log("label -> \(ComposerSyntax.contextLabel("  a [b]\\c\r\nd  ", kind: "thread"))")
        // T3's older `@path` mentions, from its own tests, and what it leaves as text.
        for text in ["Inspect @AGENTS.md please", #"Inspect @"My File.md" please"#, #"Inspect @"docs/My \"File\".md" please"#,
                     "Use @angular/core here", "Add @Component(x) here", "Mail me@example.com now", "Path @src/a.ts end", "Ends @AGENTS.md"] {
            let chips = ComposerSyntax.tokens(in: text, vocabulary: vocabulary).map { "\($0.kind) \"\($0.label)\"" }
            log("mention \(text) -> \(chips.isEmpty ? "text" : chips.joined(separator: ", "))")
        }
        for (text, caret) in [("hi @sto", 7), ("$5 off", 2), ("$code", 5), ("/src/a", 6), ("x /re", 5), ("a@b", 3),
                              ("see #", 5), ("see #12", 7), ("(#fix", 5), ("a#1", 3), ("@#1", 3), ("$#1", 3), ("#_x", 3), ("[#é-2", 5)] {
            log("trigger \"\(text)\"@\(caret) -> \(String(describing: ComposerSyntax.trigger(in: text, caret: caret)))")
        }
    }
}
