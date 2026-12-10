import AppKit

extension Store {
    /// The project of the chat in view (or of its new chat), when a new chat can start there.
    func newChatCurrent(among keys: Set<String>) -> String? {
        guard let d = destination else { return nil }
        let key = ChatKey.newChatProject(d) ?? threads[d].map(Self.projectKey(for:))
        return key.flatMap { keys.contains($0) ? $0 : nil }
    }

    /// The projects in the ranking's order: by probability (to two places, so near ties count as
    /// ties), then the chat in view's project, then the latest chat (`newChatProjects`' order).
    func newChatOrder(_ ranking: NewChatRanking) -> [JSON] {
        let projects = newChatProjects
        let place = Dictionary(projects.enumerated().map { ($1["key"].string ?? "", $0) }, uniquingKeysWith: { a, _ in a })
        func p(_ key: String) -> Double { ((ranking.probabilities[key] ?? 0) * 100).rounded() }
        return projects.sorted { a, b in
            let (ka, kb) = (a["key"].string ?? "", b["key"].string ?? "")
            if p(ka) != p(kb) { return p(ka) > p(kb) }
            if (ka == ranking.current) != (kb == ranking.current) { return ka == ranking.current }
            return place[ka, default: 0] < place[kb, default: 0]
        }
    }
}

/// Runs the routing for one opening of the new-chat picker: the local signals at once, then the
/// window in front (read off the main thread) and, when the island holds a draft or a selection,
/// one call to the decision model in the background. Each result goes to `PickerState.offer`,
/// which moves the rows only while the user has not touched the list.
///
/// No call without a draft or a selection: there is nothing to judge but the window title and the
/// chat list, which the local signals already read, so a call would cost money for the same order.
@MainActor
final class NewChatRouting {
    private var generation = 0
    private var evidence = NewChatEvidence()
    /// How long the local ranking took on the main thread, for the log and the check.
    private(set) var localMicros = 0

    /// Checks: the window in front, the rules and a late model answer (chat keys), with no
    /// Accessibility read, no settings and no call.
    var frontWindowForCheck: (app: String, title: String)?
    var rulesForCheck: String?
    var answerForCheck: (delay: Double, probabilities: [String: Double])?
    /// Each offered ranking, for the check's log.
    var onOffer: ((String, NewChatRanking) -> Void)?

    /// `selection`: select mode's pick (app, window, page, element) and its picture, in place of
    /// a clip in the composer. The card's note is then the draft.
    func start(store: Store, picker: PickerState, draft: String, clips: [Clip], frontApp: NSRunningApplication?,
               selection: RouteSelection? = nil, image: CGImage? = nil) {
        generation += 1
        let mine = generation
        let started = ContinuousClock.now
        let projects = store.newChatProjects
        let keys = projects.compactMap { $0["key"].string }
        let rules = rulesForCheck ?? Routing.rules
        evidence = NewChatEvidence()
        evidence.current = store.newChatCurrent(among: Set(keys))
        evidence.draft = NewChatEvidence.named(in: draft, projects: projects)
        evidence.rules = rules.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? []
            : Set(projects.compactMap { p in
                p["title"].string.flatMap { NewChatOptions.rulesName($0, rules: rules) ? p["key"].string : nil }
            })
        // The latest selection in the composer is where the message comes from; else the window
        // in front, whose title comes a moment later.
        let clip = clips.last { $0.context != nil }
        let given = selection ?? clip?.context.map(Self.selection(of:))
        let chats = store.routeCandidates(lastOpened: store.targetThreadId ?? "")
        if let given { evidence.routed = Self.guess(given, chats: chats, store: store) }
        offer(store: store, picker: picker, keys: keys, why: "local")
        localMicros = Int((ContinuousClock.now - started).seconds * 1_000_000)
        Routing.log.notice("new-chat ranking local in \(self.localMicros, privacy: .public) µs")

        if given == nil { readFrontWindow(frontApp) { [weak self] app, title in
            guard let self, self.generation == mine else { return }
            let s = RouteSelection(appName: app, windowTitle: title)
            self.evidence.window = NewChatEvidence.named(in: title, projects: projects)
            self.evidence.routed = Self.guess(s, chats: chats, store: store)
            self.offer(store: store, picker: picker, keys: keys, why: "window")
        } }

        guard !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || given != nil else { return }
        if let fake = answerForCheck {
            DispatchQueue.main.asyncAfter(deadline: .now() + fake.delay) { [weak self] in
                guard let self, self.generation == mine else { return }
                self.evidence.routed = Self.fold(fake.probabilities, store: store)
                self.offer(store: store, picker: picker, keys: keys, why: "model")
            }
            return
        }
        guard Routing.enabled, let last = store.targetThreadId, let key = RouteKey.read() else { return }
        var s = given ?? RouteSelection()
        s.comment = draft
        let png = clip?.png
        nonisolated(unsafe) let image = image
        let shownChat = store.routeShownChat(app: s.appName, window: s.windowTitle)
        let servers = store.routeServers(for: chats)
        let client = DecisionClient(key: key, rules: rules)
        let newChats = store.routeNewChats(rules: rules)
        Task.detached(priority: .userInitiated) { [weak self] in
            let picture = image ?? png.flatMap({ NSBitmapImageRep(data: $0)?.cgImage })
            let routed = await NewChatRouter.ask(s, image: picture, chats: chats, newChats: newChats, shownChat: shownChat,
                                                 servers: servers, model: client, lastOpened: last)
            await MainActor.run { [weak self] in
                guard let self, self.generation == mine else { return }
                guard let routed else {
                    Routing.log.notice("new-chat ranking: no model answer")
                    return
                }
                self.evidence.routed = Self.fold(routed, store: store)
                self.offer(store: store, picker: picker, keys: keys, why: "model")
            }
        }
    }

    private func offer(store: Store, picker: PickerState, keys: [String], why: String) {
        let ranking = evidence.ranking(projects: keys)
        picker.offer(ranking)
        onOffer?(why, ranking)
    }

    /// Routing's local guess (`RouteSignals.quick`, `localGuess`) for a selection, as projects.
    private static func guess(_ s: RouteSelection, chats: [RouteChat], store: Store) -> [String: Double] {
        fold(NewChatRouter.guess(s, chats: chats, shownChat: store.routeShownChat(app: s.appName, window: s.windowTitle)), store: store)
    }

    /// Chat probabilities added up by the chat's project; a new-chat option counts for its project.
    static func fold(_ probabilities: [String: Double], store: Store) -> [String: Double] {
        var out: [String: Double] = [:]
        for (key, p) in probabilities {
            let project = ChatKey.newChatProject(ChatKey.withoutModel(key)) ?? store.routeIndex.rows[key]?.project
            if let project { out[project, default: 0] += p }
        }
        return out
    }

    private static func selection(of c: PickContext) -> RouteSelection {
        let url = c.url.flatMap(URL.init(string:))
        let host = url?.host.map { h in url?.port.map { "\(h):\($0)" } ?? h }
        return RouteSelection(appName: c.appName, windowTitle: c.windowTitle, host: host, path: RouteSignals.path(of: url))
    }

    /// The front app's name and its focused window's title, read off the main thread (an app
    /// that hangs must not hold the island).
    private func readFrontWindow(_ app: NSRunningApplication?, then: @escaping @MainActor @Sendable (String, String) -> Void) {
        if let fake = frontWindowForCheck {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { then(fake.app, fake.title) }
            return
        }
        Self.readFrontWindow(app, then: then)
    }

    /// The front app's name and its focused window's title, read off the main thread.
    static func readFrontWindow(_ app: NSRunningApplication?, then: @escaping @MainActor @Sendable (String, String) -> Void) {
        guard let app, let name = app.localizedName, Permission.accessibility.isGranted else { return }
        let pid = app.processIdentifier
        DispatchQueue.global(qos: .userInitiated).async {
            let element = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(element, 0.3)
            // T3 Notch in front (its settings window): its own elements, on the main thread.
            let title = OwnAccessibility.run(pid: pid) { () -> String in
                var window: CFTypeRef?, value: CFTypeRef?
                guard AXUIElementCopyAttributeValue(element, kAXFocusedWindowAttribute as CFString, &window) == .success,
                      let window, CFGetTypeID(window) == AXUIElementGetTypeID(),
                      AXUIElementCopyAttributeValue(window as! AXUIElement, kAXTitleAttribute as CFString, &value) == .success
                else { return "" }
                return value as? String ?? ""
            }
            let read = title
            Task { @MainActor in then(name, read) }
        }
    }
}
