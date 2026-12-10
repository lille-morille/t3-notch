import Foundation

/// The signals of one selection, as chat keys: what the app finds at capture time
/// (`RouteSignals.find`), what an eval case records (`scripts/route-eval/generate.py`) and what a
/// learned case keeps (`RouteLearning`). The model gets them as each chat's evidence.
public struct RouteCaseSignals: Codable, Sendable {
    public struct Named: Codable, Sendable {
        public var value: String; public var message: [String]; public var command: [String]?
        public init(value: String, message: [String], command: [String]? = nil) { self.value = value; self.message = message; self.command = command }
    }
    public struct Pick: Codable, Sendable {
        public var kind: String; public var chats: [String]
        public init(kind: String, chats: [String]) { self.kind = kind; self.chats = chats }
    }
    public var port: Named?
    public var file: Named?
    public var t3window: [String]?
    public var lastPick: Pick?
    public init() {}

    /// The chat the user moved the last selection from this page or window to, by hand.
    public var corrected: Pick?
    /// The chats whose latest message, less than an hour old, links to the selected page.
    public var linked: [String]?
    /// The chats whose messages of the last 2 days named the page's `host:port` address
    /// (`RouteSignals.hosted`). No evidence line: the chat line lists its addresses.
    public var host: [String]?
    /// The chats whose footprint ties them to the app or page in front (`RouteFootprints.match`):
    /// the agent ran its server, built or launched it, or put its strings on screen.
    public var footprint: [String: FootprintHit]?
    /// The chats whose recent messages hold the selected text's distinctive tokens
    /// (`RouteOrigin.match`): the chat that wrote the text, as against the one that built the app
    /// it shows in.
    public var origin: [String: RouteOrigin.Hit]?

    /// Every signal the eval knows (`--route-signals`).
    public static let all: Set<String> = ["port", "file", "t3window", "lastPick", "corrected", "linked", "footprint", "origin"]
    /// The signals the app sends. Each one is here because the eval kept it (see
    /// scripts/route-eval/README.md); one that did not raise the score went out again.
    public static let inApp: Set<String> = ["port", "file", "t3window", "lastPick", "corrected", "linked", "footprint", "origin"]

    /// The chat that wrote the selected text, when one stands out (strong or hard).
    public var author: (key: String, hit: RouteOrigin.Hit)? {
        guard let best = origin?.max(by: { $0.value.score < $1.value.score || ($0.value.score == $1.value.score && $0.key > $1.key) }),
              best.value.level >= .strong else { return nil }
        return (best.key, best.value)
    }

    /// Fills the signals the app keeps in memory (`RouteSignals`): the last selection from this
    /// place and a correction from it.
    mutating func addMemory(of s: RouteSelection, keys: Set<String>) {
        if let place = RouteSignals.place(of: s) {
            let kind = place.hasPrefix("page:") ? "page" : "window"
            if let key = RouteSignals.lastPicks()[place], keys.contains(key) { lastPick = .init(kind: kind, chats: [key]) }
            if let key = RouteSignals.corrections()[place], keys.contains(key) { corrected = .init(kind: kind, chats: [key]) }
        }
    }

    /// The chat the signals name before the model is asked, for the card at once, whether it is
    /// sure enough to skip the call, and why (`RouterState.reason`). Sure: the T3 Code window's
    /// chat; the one chat whose agent ran the page's server or built the app in front (its
    /// footprint), unless the user's last or corrected selection from this place names another;
    /// a fresh link or last selection that no other signal contradicts (right in 24 of 24 eval
    /// cases, above the model's sure answers at 0.94); or the one chat that named the page's
    /// address (`host`). A chat that only names the page (a link, a message) never outweighs the
    /// one that runs it: with owners, its link counts only when it is one of them. Several owners
    /// give the latest one, or the one the user chose here, as a guess the model checks. A
    /// correction that no other signal contradicts is sure; a lone port is a guess the model
    /// checks. Before the searches are back
    /// (`port` and `file` nil), it is the guess for the card only.
    public func localGuess() -> (key: String, sure: Bool, reason: String)? {
        if let t = t3window, t.count == 1 { return (t[0], true, "window") }
        let correction = corrected?.chats.first
        // The chat that wrote the selected text outweighs the one that built the app it shows in,
        // and the last selection from this place. A chat id in the text is sure; a strong match is
        // sure unless the user moved a selection from this place to another chat by hand.
        if let a = author {
            return (a.key, a.hit.level == .hard || correction == nil || correction == a.key, "origin")
        }
        let owners = (footprint ?? [:]).filter { $0.value.level == .strong }
        if let g = RouteFootprints.guess(owners) {
            let other = correction ?? lastPick?.chats.first
            if g.sure, other == nil || other == g.key { return (g.key, true, g.reason) }
            if !g.sure {
                if let c = correction { return (c, false, "corrected") }
                if let l = lastPick?.chats.first, owners[l] != nil { return (l, false, "last") }
                return (g.key, false, "recent")
            }
        }
        // One chat named the page's address: its agent started or showed that server. Right in
        // every eval case where it fired, as a hard rule before the model (6 of 6 with 2 days of
        // messages, 2 of 2 with the turns T3 sends).
        if let h = host, h.count == 1, owners.isEmpty || owners[h[0]] != nil { return (h[0], true, "address") }
        var fresh = Set(linked ?? [])
        if !owners.isEmpty { fresh.formIntersection(owners.keys) }
        var last = lastPick?.chats.first
        if let l = last, !fresh.isEmpty, !fresh.contains(l) { last = nil }
        if correction != nil { last = nil }
        let named = fresh.union(last.map { [$0] } ?? []).union(port?.message ?? []).union(file?.message ?? [])
            .union(correction.map { [$0] } ?? [])
        let guess = correction ?? (fresh.count == 1 ? fresh.first : nil) ?? last ?? (port?.message.count == 1 ? port?.message.first : nil)
        guard let key = guess else { return nil }
        // Signals that disagree go to the model, even when one outweighs the other as evidence. A
        // chat the user chose by hand for this place, with no signal for another chat, is the
        // user's own route: it moves at once (the eval has no corrections to measure it on).
        let agrees = named == [key] && (lastPick?.chats.first).map { $0 == key } ?? true && (owners.isEmpty || owners[key] != nil)
        let sure = agrees && (key == correction || (correction == nil && (fresh.contains(key) || last == key)))
        let reason = key == correction ? "corrected" : fresh.contains(key) ? "linked" : key == last ? "last" : "port"
        return (key, sure, reason)
    }

    /// Why a model's answer chose `key`, for the card's state: its strongest evidence, else
    /// `model`.
    public func reason(for key: String) -> String {
        if t3window?.contains(key) == true { return "window" }
        if author?.key == key { return "origin" }
        if let h = footprint?[key], h.level >= .medium { return h.reason }
        if corrected?.chats.contains(key) == true { return "corrected" }
        if linked?.contains(key) == true { return "linked" }
        if lastPick?.chats.contains(key) == true { return "last" }
        if host?.contains(key) == true || port?.message.contains(key) == true { return "address" }
        if let h = footprint?[key] { return h.reason }
        return "model"
    }

    /// The evidence lines for one chat. A correction outweighs the plain last selection from the
    /// same place: with one, the last selection's line is left out. So does a fresh link to the
    /// page in another chat's latest message: the last selection may be hours old.
    public func evidence(for key: String, using names: Set<String>) -> [String]? {
        var out: [String] = []
        let correction = names.contains("corrected") ? corrected.flatMap { $0.chats.isEmpty ? nil : $0 } : nil
        let fresh = names.contains("linked") ? Set(linked ?? []) : []
        var lastPick = self.lastPick
        if let p = lastPick, !fresh.isEmpty, !p.chats.contains(where: fresh.contains) { lastPick = nil }
        if let c = correction, c.chats.contains(key) { out.append(RouteEvidence.corrected(page: c.kind == "page")) }
        if names.contains("port"), let p = port, p.message.contains(key) { out.append(RouteEvidence.port(p.value)) }
        if names.contains("file"), let f = file, f.message.contains(key) { out.append(RouteEvidence.file(f.value)) }
        if names.contains("t3window"), t3window?.contains(key) == true { out.append(RouteEvidence.t3Window) }
        if names.contains("linked"), linked?.contains(key) == true { out.append(RouteEvidence.linked) }
        if names.contains("origin"), let h = origin?[key], h.level >= .medium { out.append(RouteEvidence.origin(h)) }
        // Only a strong match goes to the model: in the eval a medium one (strings on screen)
        // moved one case to a wrong chat and helped none (scripts/route-eval/README.md).
        if names.contains("footprint"), let hits = footprint, let h = hits[key], h.level == .strong {
            let peers = hits.values.filter { $0.level == h.level && $0.reason == h.reason }
            out.append(RouteEvidence.footprint(h, of: peers.count, latest: peers.allSatisfy { $0.last <= h.last }))
        }
        if correction == nil, names.contains("lastPick"), let p = lastPick, p.chats.contains(key) {
            out.append(RouteEvidence.lastPick(page: p.kind == "page"))
        }
        return out.isEmpty ? nil : out
    }
}
