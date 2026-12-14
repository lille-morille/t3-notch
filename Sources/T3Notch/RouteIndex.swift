import Foundation

/// What routing reads of each chat, kept per chat with each change to the store's rows
/// (`Store.setRow`, `Store.setRows`), as the store keeps its counts. So a select start or a
/// pick reads no dates in text and goes through no list of all chats:
/// - each chat's time for the candidate list (`recent`), its project and whether the list shows it;
/// - the chats by title, for the chat a T3 Code window names (`chat(named:)`).
///
/// A Mac with a linked server has about 3,000 chats. Sorting them by dates in text on each
/// select took 20 ms or more of the main thread (`--route-idle-check`).
@MainActor
struct RouteIndex {
    struct Row: Equatable {
        /// Active chats sort by latest open or activity. Settled chats sort by follow-up expiry.
        var recent: Double
        var activity: Double
        /// Epoch ms. Only settled chats expire from automatic suggestions.
        var routeUntil: Double?
        var project: String
        /// The chat list shows it: not a subagent's chat, not archived or deleted.
        var listed: Bool
        /// The title without spaces at its ends; nil for an archived or deleted chat.
        var title: String?
    }

    private(set) var rows: [String: Row] = [:]
    private var byTitle: [String: Set<String>] = [:]
    /// Bumped when a chat's place in the candidate list or a project's latest activity can
    /// change: a chat came, went, or changed its time, project or listing.
    private(set) var revision = 0

    mutating func set(_ key: String, _ thread: JSON?) {
        let old = rows[key]
        let new = thread.map(Self.row)
        if old?.title != new?.title {
            if let t = old?.title { byTitle[t]?.remove(key); if byTitle[t]?.isEmpty == true { byTitle[t] = nil } }
            if let t = new?.title { byTitle[t, default: []].insert(key) }
        }
        rows[key] = new
        if old?.recent != new?.recent || old?.activity != new?.activity || old?.project != new?.project
            || old?.routeUntil != new?.routeUntil || old?.listed != new?.listed { revision &+= 1 }
    }

    mutating func reset(_ all: [String: JSON]) {
        rows = all.mapValues(Self.row)
        byTitle = [:]
        for (key, r) in rows { if let t = r.title { byTitle[t, default: []].insert(key) } }
        revision &+= 1
    }

    static func row(_ t: JSON) -> Row {
        let activity = Store.activityMs(t) ?? 0
        let gone = !t["archivedAt"].isNull || !t["deletedAt"].isNull
        let title = t["title"].string?.trimmingCharacters(in: .whitespaces)
        // A recent follow-up needs both recent work and a recent settlement. Merely
        // viewing an old chat, or settling a backlog today, must not revive it.
        let settled = t["settledOverride"].string == "settled"
        let until = settled ? min(activity, t["settledAt"].epochMs ?? activity) + 30 * 60_000 : nil
        return Row(recent: until ?? max(t["opens"]["openedAt"].double ?? 0, activity), activity: activity,
                   routeUntil: until,
                   project: Store.projectKey(for: t), listed: Store.listed(t),
                   title: gone || title?.isEmpty != false ? nil : title)
    }

    /// Active chats first. Expired rows always trail eligible rows, so we can
    /// cache the top keys and apply the clock to those alone at selection time.
    func latest(_ count: Int) -> [String] {
        typealias Item = (key: String, active: Bool, at: Double)
        var top: [Item] = []
        top.reserveCapacity(count + 1)
        func before(_ a: Item, _ b: Item) -> Bool {
            if a.active != b.active { return a.active }
            return a.at != b.at ? a.at > b.at : a.key < b.key
        }
        for (key, r) in rows where r.listed {
            let item = (key: key, active: r.routeUntil == nil, at: r.recent)
            if top.count == count, let last = top.last, !before(item, last) { continue }
            let i = top.firstIndex { before(item, $0) } ?? top.endIndex
            top.insert(item, at: i)
            if top.count > count { top.removeLast() }
        }
        return top.map(\.key)
    }

    /// Each project's latest chat activity, in ms, by project key.
    func projectActivity() -> [String: Double] {
        var out: [String: Double] = [:]
        for r in rows.values where r.activity > (out[r.project] ?? -1) { out[r.project] = r.activity }
        return out
    }

    /// The chat a T3 Code window title names: "<project> / <chat>" (the best), or a title that
    /// is or ends in " / <chat>". Nil when no chat or more than one fits as well. The same
    /// answer as going through every chat (`Store.chat(named:in:projectTitle:)`), from the
    /// title index: only the whole title and each part after a " / " can be a chat's title.
    func chat(named title: String, projectTitle: (String) -> String?) -> String? {
        var names: Set<String> = [title]
        var rest = title.startIndex..<title.endIndex
        while let r = title.range(of: " / ", range: rest) {
            names.insert(String(title[r.upperBound...]))
            rest = r.upperBound..<title.endIndex
        }
        var best: (key: String, score: Int)?
        var tied = false
        for name in names where !name.isEmpty {
            for key in byTitle[name] ?? [] {
                let project = projectTitle(key)?.trimmingCharacters(in: .whitespaces) ?? ""
                let score = !project.isEmpty && title == "\(project) / \(name)" ? 2 : 1
                if let b = best, score <= b.score { tied = tied || score == b.score; continue }
                best = (key, score)
                tied = false
            }
        }
        return tied ? nil : best?.key
    }
}
