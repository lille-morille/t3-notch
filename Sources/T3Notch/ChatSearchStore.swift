import AppKit

/// What the router knows for a search (`RouterPrior`): its scores over the candidate chats for
/// the pick or the window in front, and the chats the user chose by hand from that place before.
/// `id` changes with each new prior, for the list's cache.
struct SearchPrior: Sendable {
    var router = RouterPrior()
    var id = 0

    var scores: [String: Double] { router.scores }
    var chosen: Set<String> { router.chosen }
    var isEmpty: Bool { scores.isEmpty && chosen.isEmpty }

    nonisolated(unsafe) private static var counter = 0
    /// A new prior with its own id. On the main actor.
    @MainActor static func make(_ router: RouterPrior) -> SearchPrior {
        counter += 1
        return SearchPrior(router: RouterPrior(scores: chatScores(router.scores), chosen: router.chosen), id: counter)
    }

    /// The router's scores for the chat list: its rows are chats, so the new chats' scores
    /// (`ChatKey.isNewChat`) are left out.
    static func chatScores(_ scores: [String: Double]) -> [String: Double] {
        scores.filter { !ChatKey.isNewChat($0.key) }
    }
}

extension Store {
    // MARK: - The index

    /// The chats as the search sees them, in T3's sidebar order, then the archived ones. Built
    /// once per change of the chat list.
    var searchIndex: ChatSearch.Index {
        if let c = searchIndexCache, c.version == shellVersion { return c.index }
        let index = ChatSearch.Index(searchDocs(), reuse: searchIndexCache?.index)
        searchIndexCache = (shellVersion, index)
        return index
    }

    /// One `ChatSearch.Doc` per chat the list can show.
    func searchDocs() -> [ChatSearch.Doc] {
        let listed = sidebarThreads
        let archived = threads.values.filter {
            Self.isListedLineage($0) && $0["deletedAt"].isNull && !$0["archivedAt"].isNull
        }.sorted { (Self.activityMs($0) ?? 0) > (Self.activityMs($1) ?? 0) }
        let now = Date().timeIntervalSince1970 * 1000
        return (listed + archived).enumerated().map { i, t in
            let section: ChatSearch.Section = !t["archivedAt"].isNull ? .archived
                : !t["pinnedAt"].isNull ? .pinned : Self.isActiveRow(t, now: now) ? .active : .settled
            return ChatSearch.Doc(
                key: t["key"].string ?? "", title: t["title"].string ?? "", project: projectTitle(for: t) ?? "",
                machine: t["environmentLabel"].string ?? "", activity: Self.activityMs(t) ?? 0,
                visited: t["lastVisitedAt"].epochMs, state: Self.searchState(t), section: section, order: i,
                routeUntil: routeIndex.rows[t["key"].string ?? ""]?.routeUntil)
        }
    }

    /// The chat's state for the search: does it wait on the user, work, or wait for the next message.
    static func searchState(_ t: JSON) -> ChatSearch.State {
        switch chatState(t) {
        case .approval?, .input?, .request?, .failed?, .limited?: .needsYou
        case .working?, .preparing?: .working
        case .waiting?: .idle
        case nil: .none
        }
    }

    // MARK: - The list

    /// The ⌘K list for a search text: the chats that match, best first (`ChatSearch.rank`), then
    /// a new chat in each project the text names. Each chat row has the letters that matched
    /// (`hlTitle`, `hlProject`: character ranges as pairs). Cached per chat list, text and prior.
    func pickerRows(query: String, prior: SearchPrior? = nil) -> [JSON] {
        let priorId = prior?.id ?? 0
        let now = Date().timeIntervalSince1970 * 1000
        if let c = pickerCache, c.version == shellVersion, c.query == query, c.prior == priorId, now < c.until { return c.rows }
        let index = searchIndex
        let started = ContinuousClock.now
        let hits = ChatSearch.rank(query, in: index, context: searchContext(prior), weights: Self.searchWeights)
        let micros = Int((ContinuousClock.now - started).seconds * 1_000_000)
        if micros > 5000 { KeyLog.log.notice("search took \(micros, privacy: .public) µs for \(index.docs.count, privacy: .public) chats") }
        let rows = hits.compactMap { h -> JSON? in
            guard case .object(var row)? = threads[index.docs[h.doc].key] else { return nil }
            if !h.title.isEmpty { row["hlTitle"] = .array(h.title.map { .array([.number(Double($0.lowerBound)), .number(Double($0.upperBound))]) }) }
            if !h.project.isEmpty { row["hlProject"] = .array(h.project.map { .array([.number(Double($0.lowerBound)), .number(Double($0.upperBound))]) }) }
            return .object(row)
        } + newChatRows(query: query) // after the chats: a new chat in each project found
        let until = hits.compactMap { index.docs[$0.doc].routeUntil }.filter { $0 > now }.min() ?? .infinity
        pickerCache = (shellVersion, query, priorId, until, rows)
        return rows
    }

    /// The weights the island ranks with: the tuned defaults (`ChatSearch.Weights`).
    static let searchWeights = ChatSearch.Weights()

    /// What the search knows besides the chats: now, the chat in view, the ⌘K picks and a prior.
    func searchContext(_ prior: SearchPrior?) -> ChatSearch.Context {
        ChatSearch.Context(now: Date().timeIntervalSince1970 * 1000, current: targetThreadId, picks: searchPicks,
                           prior: prior?.scores ?? [:], chosen: prior?.chosen ?? [])
    }

    /// The row the list opens on: the focused chat's, so ⏎ keeps it.
    func openRow(_ ui: PickerState) -> Int {
        guard let id = targetThreadId else { return 0 }
        return min(pickerRows(ui).firstIndex { $0["key"].string == id } ?? 0, 59)
    }

    // MARK: - Picks

    private static let picksKey = "searchPicks"
    private static let maxPicks = 300

    /// How often and when last each chat was picked from the chat list, on this Mac. Chat keys
    /// and counts only.
    var searchPicks: [String: ChatSearch.Pick] {
        if let c = searchPicksCache { return c }
        let list = UserDefaults.standard.array(forKey: Self.picksKey) as? [[Any]] ?? []
        var out: [String: ChatSearch.Pick] = [:]
        for e in list where e.count == 3 {
            guard let key = e[0] as? String, let count = e[1] as? Int, let last = e[2] as? Double else { continue }
            out[key] = ChatSearch.Pick(count: count, last: last)
        }
        searchPicksCache = out
        return out
    }

    /// A chat was picked from the chat list (the island's or the card's).
    func notePick(_ key: String) {
        guard !Self.readOnly, threads[key] != nil else { return }
        var picks = searchPicks
        let now = Date().timeIntervalSince1970 * 1000
        picks[key] = ChatSearch.Pick(count: (picks[key]?.count ?? 0) + 1, last: now)
        let kept = picks.sorted { $0.value.last > $1.value.last }.prefix(Self.maxPicks)
        searchPicksCache = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
        UserDefaults.standard.set(kept.map { [$0.key, $0.value.count, $0.value.last] as [Any] }, forKey: Self.picksKey)
        pickerCache = nil
    }
}

extension Store {
    /// The island's ⌘K: the router's local guess for the window in front, and the chats chosen
    /// by hand from it before, as the list's prior. The title is read off the main thread, and
    /// nothing waits for it: the prior comes when it comes (`PickerState.offerPrior`).
    func offerFrontPrior(to picker: PickerState, frontApp: NSRunningApplication?) {
        let generation = picker.priorGeneration
        NewChatRouting.readFrontWindow(frontApp) { [weak self, weak picker] app, title in
            guard let self, picker?.priorGeneration == generation else { return }
            let s = RouteSelection(appName: app, windowTitle: title)
            let chats = self.routeCandidates(lastOpened: self.targetThreadId ?? "")
            let shown = self.routeShownChat(app: app, window: title)
            // The local guess and the routing memory run off the main thread, as routing's do.
            Task.detached(priority: .userInitiated) { [weak self, weak picker] in
                let guess = NewChatRouter.guess(s, chats: chats, shownChat: shown)
                let p = RouterPrior(scores: RouterPrior.scores(guess), chosen: RouterPrior.chosen(for: s))
                await MainActor.run { [weak self, weak picker] in
                    guard let self, let picker, picker.priorGeneration == generation else { return }
                    picker.offerPrior(.make(p), store: self)
                }
            }
        }
    }
}
