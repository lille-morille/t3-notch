import Foundation
import NotchRouter

/// Child chats that ask for you, rolled up to the parent row, as T3's sidebar does
/// (`pendingSubagentRequestsByThread` in `packages/client-runtime/src/state/threadShell.ts`):
///
/// - A subagent's approval, or a question only you can answer, marks its parent and each
///   subagent above it. The coordinator answers a subagent's other questions, so those do not.
/// - A side chat's approval or question marks its parent.
/// - A task that a chat delegated to another environment marks that chat, with what the task
///   or its own children ask.
///
/// The mark is T3's field `pendingSubagentRequest` on the parent row, so `Store.chatState`
/// reads it as T3 does: an approval, then a question. The child chats are not in the list, so
/// the parent counts once. The row also gets the child to open (`childField`), how many
/// children ask (`countField`) and, for a delegated task whose parent is in the list,
/// `underParentField`: T3 shows that task under its parent, not in the list.
///
/// Kept with each change to a row (`note`): only the chats that ask, and the delegated tasks,
/// are looked at again, not all chats.
struct ChildWaits {
    static let requestField = "pendingSubagentRequest"
    static let childField = "pendingSubagentKey"
    static let countField = "pendingSubagentCount"
    static let underParentField = "shownUnderParent"
    private static let fields = [requestField, childField, countField, underParentField]

    struct Mark: Equatable {
        /// "approval", "user_input", or "user_only_input" (T3's mark for a question only you can answer).
        var request: String
        /// The child chat that asks.
        var child: String
        var count: Int
    }

    /// What each child chat asks its parent for, by key.
    private var asks: [String: String] = [:]
    /// Tasks delegated from a chat on another environment: the task's key to that chat's key.
    private var delegated: [String: String] = [:]
    private(set) var marks: [String: Mark] = [:]
    private var underParent: Set<String> = []

    init(_ rows: [String: JSON]) {
        for (key, row) in rows {
            if let ask = Self.ask(row) { asks[key] = ask }
            if let parent = Self.delegator(key, row) { delegated[key] = parent }
        }
    }

    /// Takes in a change to one row. True when the marks must be rolled up again (`rollUp`).
    mutating func note(_ key: String, old: JSON?, new: JSON?, in rows: [String: JSON]) -> Bool {
        var changed = false
        let ask = new.flatMap(Self.ask)
        if asks[key] != ask { asks[key] = ask; changed = true }
        let parent = new.flatMap { Self.delegator(key, $0) }
        if delegated[key] != parent { delegated[key] = parent; changed = true }
        // A row on the way from a child up to a parent came, went or moved.
        if marks[key] != nil || delegated.values.contains(key) {
            if (old == nil) != (new == nil) || old?["lineage"] != new?["lineage"] || old?["archivedAt"] != new?["archivedAt"] {
                changed = true
            }
        }
        return changed
    }

    /// Makes the marks again from the chats that ask. Returns the rows whose mark changed.
    mutating func rollUp(_ rows: [String: JSON]) -> Set<String> {
        var marks: [String: Mark] = [:]
        var askers: [String: Set<String>] = [:]
        func set(_ parent: String, _ request: String, child: String) {
            askers[parent, default: []].insert(child)
            if marks[parent]?.request != "approval" { marks[parent] = Mark(request: request, child: child, count: 0) }
        }
        // Up the chain of subagents and side chats.
        func flag(_ first: String?, _ request: String, child: String, seen: Set<String>) {
            if request == "user_input" { return }
            var seen = seen, next = first
            while let parent = next, !seen.contains(parent) {
                seen.insert(parent)
                set(parent, request, child: child)
                let lineage = rows[parent]?["lineage"] ?? .null
                let up = lineage["relationshipToParent"].string == "subagent" || lineage["sideChat"].bool == true
                next = up ? Self.parentKey(parent, lineage) : nil
            }
        }
        for (key, request) in asks.sorted(by: { $0.key < $1.key }) {
            let lineage = rows[key]?["lineage"] ?? .null
            let parent = Self.parentKey(key, lineage)
            if lineage["sideChat"].bool == true {
                if let parent { set(parent, request, child: key) }
            } else if lineage["relationshipToParent"].string == "subagent" {
                flag(parent, request, child: key, seen: [key])
            }
        }
        // Each pass settles one more hop of a chain of delegated tasks. Marks only grow.
        let tasks = delegated.sorted { $0.key < $1.key }
        for _ in 0...tasks.count {
            let before = marks
            for (task, parent) in tasks {
                let own = asks[task], nested = marks[task]
                guard let request = own == "approval" ? own : nested?.request ?? own else { continue }
                let child = own != nil && (own == "approval" || nested == nil) ? task : nested?.child ?? task
                flag(parent, request, child: child, seen: [])
            }
            if marks == before { break }
        }
        for key in marks.keys { marks[key]?.count = askers[key]?.count ?? 1 }
        // T3's `isShownUnderParent`: a delegated task whose parent is in the list shows under it.
        let underParent = Set(tasks.compactMap { task, parent in
            rows[parent].map { $0["archivedAt"].isNull ? task : nil } ?? nil
        })
        var changed = Set(marks.keys).union(self.marks.keys).filter { marks[$0] != self.marks[$0] }
        changed.formUnion(underParent.symmetricDifference(self.underParent))
        self.marks = marks
        self.underParent = underParent
        return changed
    }

    /// The row with its marks, and none that no longer hold.
    func decorate(_ key: String, _ row: JSON) -> JSON {
        guard var o = row.object else { return row }
        let mark = marks[key], under = underParent.contains(key)
        guard mark != nil || under || Self.fields.contains(where: { o[$0] != nil }) else { return row }
        for f in Self.fields { o[f] = nil }
        if let mark {
            o[Self.requestField] = .string(mark.request == "user_only_input" ? "user_input" : mark.request)
            o[Self.childField] = .string(mark.child)
            o[Self.countField] = .number(Double(mark.count))
        }
        if under { o[Self.underParentField] = .bool(true) }
        return .object(o)
    }

    /// The row as the server sent it, for the saved copy.
    static func plain(_ row: JSON) -> JSON {
        guard var o = row.object, fields.contains(where: { o[$0] != nil }) else { return row }
        for f in fields { o[f] = nil }
        return .object(o)
    }

    // MARK: T3's rule for one child

    private static func parentKey(_ key: String, _ lineage: JSON) -> String? {
        guard let id = lineage["parentThreadId"].string, let env = ChatKey.environment(of: key) else { return nil }
        return ChatKey.make(env, id)
    }

    /// The chat on another environment that delegated this task to this one.
    private static func delegator(_ key: String, _ row: JSON) -> String? {
        let from = row["delegatedFrom"]
        guard let env = from["environmentId"].string, let id = from["threadId"].string,
              env != ChatKey.environment(of: key) else { return nil }
        return ChatKey.make(env, id)
    }

    /// What the chat asks its parent for: T3's `sideChatRequest`, or `subagentRequest` with
    /// `rolledUpRequest`.
    static func ask(_ t: JSON) -> String? {
        let lineage = t["lineage"]
        if lineage["sideChat"].bool == true { return request(t) ?? (waitsOnUser(t) ? "user_input" : nil) }
        let subagent = lineage["relationshipToParent"].string == "subagent"
        guard subagent || t["delegatedFrom"].object != nil else { return nil }
        // Provider-native subagents ask on their parent themselves.
        if subagent, t["creationSource"].string == "provider" { return nil }
        guard let ask = (runLive(t) ? request(t) : nil) ?? (waitsOnUser(t) ? "user_input" : nil) else { return nil }
        let userOnly = t["pendingRuntimeRequest"]["userOnly"].bool == true || waitsOnUser(t)
        return ask == "user_input" && userOnly ? "user_only_input" : ask
    }

    /// T3's `requestOf`.
    private static func request(_ t: JSON) -> String? {
        let request = t["pendingRuntimeRequest"]
        guard request.object != nil else { return nil }
        let kind = request["kind"].string
        if kind == "auth_refresh" { return nil }
        return kind == "user_input" ? "user_input" : "approval"
    }

    /// A wait only you can end (`backgroundWorkNeedsUserAction`).
    static func waitsOnUser(_ t: JSON) -> Bool {
        (t["pendingBackgroundTasks"].array ?? []).contains { $0["needsUserAction"].bool == true }
    }

    /// T3's `isChildRunLive`: a question outlives the child's run, but then nobody waits on it.
    private static func runLive(_ t: JSON) -> Bool {
        if let o = t.object, let run = o["activityRunStatus"] { return !run.isNull }
        return ["preparing", "starting", "running", "waiting"].contains(t["status"].string ?? "")
    }
}
