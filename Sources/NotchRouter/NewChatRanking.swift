import CoreGraphics
import Foundation

/// Where a new chat from ⌘N likely belongs: a probability for each project (one per machine).
/// The new-chat picker sorts by it and highlights the top row.
public struct NewChatRanking: Equatable, Sendable {
    /// By project key. Empty: every project the same.
    public var probabilities: [String: Double] = [:]
    /// The project of the chat in view: the first tie-break, and the row's "Current".
    public var current: String?
    /// The project routing itself is sure of: the row's quiet mark.
    public var sure: String?

    public init(probabilities: [String: Double] = [:], current: String? = nil, sure: String? = nil) {
        self.probabilities = probabilities; self.current = current; self.sure = sure
    }
}

/// What the ranking reads. Routing's own scores are by chat; they come here folded to projects.
///
/// Routing's probability (`routed`) counts as it is, as the router uses it: a local guess
/// (`RouteCaseSignals.localGuess`, 1 when sure, else 0.45, as the session shows it) or the
/// model's answer. The mass routing leaves is spread by quiet hints, by weight: the window in
/// front names the project (4), the draft names it (4), the routing rules name it (1.5), and 0.5
/// spread over all projects. With no hint and no routing, every project is the same and the
/// order is the chat in view's project, then the latest chat.
public struct NewChatEvidence: Sendable {
    public var routed: [String: Double] = [:]
    public var window: Set<String> = []
    public var draft: Set<String> = []
    public var rules: Set<String> = []
    public var current: String?

    public init() {}

    static let windowWeight = 4.0
    static let draftWeight = 4.0
    static let rulesWeight = 1.5
    static let spread = 0.5

    public func ranking(projects: [String]) -> NewChatRanking {
        guard !projects.isEmpty else { return NewChatRanking(current: current) }
        let weights = projects.map { p in
            Self.spread / Double(projects.count)
                + (window.contains(p) ? Self.windowWeight : 0)
                + (draft.contains(p) ? Self.draftWeight : 0)
                + (rules.contains(p) ? Self.rulesWeight : 0)
        }
        let total = weights.reduce(0, +)
        let routedMass = min(1, projects.reduce(0) { $0 + (routed[$1] ?? 0) })
        var out: [String: Double] = [:]
        for (p, w) in zip(projects, weights) { out[p] = (routed[p] ?? 0) + (1 - routedMass) * w / total }
        return NewChatRanking(probabilities: out, current: current,
                              sure: projects.first { (routed[$0] ?? 0) >= RouterRules.sureAt })
    }

    /// Projects whose name or folder name is a whole word in `text`.
    public static func named(in text: String, projects: [JSON]) -> Set<String> {
        guard !text.isEmpty else { return [] }
        return Set(projects.compactMap { p -> String? in
            guard let key = p["key"].string else { return nil }
            let folder = (p["workspaceRoot"].string ?? "").split(separator: "/").last.map(String.init)
            let names = [p["title"].string, folder].compactMap { $0 }.filter { $0.count > 1 }
            return names.contains { NewChatOptions.rulesName($0, rules: text) } ? key : nil
        })
    }
}

/// Routing's part of the new-chat picker: chat probabilities for a selection, from the local
/// signals at once and from the model in the background. The picker folds them to projects.
public enum NewChatRouter {
    /// The local guess (`RouteSignals.quick`, `localGuess`) for a selection, as chat probabilities.
    public static func guess(_ s: RouteSelection, chats: [RouteChat], shownChat: String?) -> [String: Double] {
        let found = RouteSignals.quick(s, chats: chats, t3Chat: shownChat)
        return found.signals.localGuess().map(RouteAnswer.guess)?.probabilities ?? [:]
    }

    /// The model's answer for a selection and draft, with the searches' evidence, as chat
    /// probabilities; nil when it failed.
    public static func ask(_ s: RouteSelection, image: CGImage?, chats: [RouteChat], newChats: [RouteChat], shownChat: String?,
                           servers: [String: any RouterServer], model: any RouterModel, lastOpened: String) async -> [String: Double]? {
        let quick = RouteSignals.quick(s, chats: chats, t3Chat: shownChat)
        let found = await RouteSignals.find(s, chats: chats, servers: servers, quick: quick)
        var s = s
        if let image { s.jpeg = DecisionClient.jpeg(image) }
        let sent = chats.map { c in var c = c; c.evidence = found.evidence(for: c.key); return c } + newChats
        guard case .success(let answer) = await model.outcome(s, chats: sent, lastOpened: lastOpened, now: Date()) else { return nil }
        return answer.probabilities
    }
}
