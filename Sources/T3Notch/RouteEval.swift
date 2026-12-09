import Foundation

/// `--route-out <file.json>` for `--route-check`: one record per case run, so a script can score a
/// run by tag and compare it with an earlier one (`scripts/route-eval`). It holds chat keys,
/// probabilities and times, never a chat's title or the comment.
struct RouteRecord: Encodable {
    struct Stage: Encodable {
        var stage: String
        var ms: Double?
        var pick: String?
        /// The top chats, most likely first, as [key, probability].
        var top: [[String]]
        var error: String?
    }

    var name: String
    var tags: [String]
    var expect: String
    var lastOpened: String
    var chats: Int
    var hasComment = false
    var stages: [Stage] = []
    /// Where the selection went: another chat, or nil when it stayed on the last opened one.
    var destination: String?
    var landed: String?
    var verdict = "failed"
    var totalMs: Double = 0

    mutating func add(_ a: RouteAnswer, _ stage: String) {
        let top = a.ranked.prefix(5).map { [$0.key, String(format: "%.4f", $0.p)] }
        stages.append(Stage(stage: stage, ms: a.seconds * 1000, pick: a.pick, top: top))
    }

    mutating func add(_ f: RouteFailure, _ stage: String) {
        stages.append(Stage(stage: stage, top: [], error: f.description))
    }

    mutating func finish(hasComment: Bool, destination: String?, landed: String?, expect: String, ms: Double) {
        self.hasComment = hasComment
        self.destination = destination
        self.landed = landed
        verdict = landed == nil ? "failed" : landed == expect ? "right" : destination == nil ? "left-alone" : "wrong"
        totalMs = ms
    }

    static func write(_ records: [RouteRecord], to url: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(records) else { print("route-out: cannot encode"); return }
        do {
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            print("route-out: wrote \(records.count) records to \(url.path)")
        } catch {
            print("route-out: cannot write \(url.path): \(error.localizedDescription)")
        }
    }
}

/// What `--route-check` changes for an eval variant: `--route-without element,path,folder,port,message,settledMessage,messages`
/// leaves those out (`message`: each chat's last message, which the app always sends; `settledMessage`: a
/// settled chat's last message; `messages`: the two before it, which the app sends too), `--route-instructions <file>` replaces the question's instructions, and
/// `--route-only <tag>` runs only the cases with that tag, and `--route-skip <tag>` leaves them out.
struct RouteVariant {
    var without: Set<String> = []
    var instructions: String?
    var only: String?
    var skip: String?
    /// `--route-signals port,file,t3window,lastPick,...` (`RouteCaseSignals.all`): the case signals
    /// to send as evidence.
    var signals: Set<String> = []
    /// `--route-with hosts,served,ocr`: case facts the app does not send (the addresses a chat's
    /// messages named, the ports its commands named, the text on the screen). Each was tried and did not earn its cost: see
    /// scripts/route-eval/README.md.
    var with: Set<String> = []

    init() {}

    init(args: [String], value: (String) -> String?) {
        without = Set((value("--route-without") ?? "").split(separator: ",").map(String.init))
        instructions = value("--route-instructions").flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        only = value("--route-only")
        skip = value("--route-skip")
        signals = Set((value("--route-signals") ?? "").split(separator: ",").map(String.init))
        with = Set((value("--route-with") ?? "").split(separator: ",").map(String.init))
    }

    func runs(_ tags: [String]?) -> Bool {
        let tags = tags ?? []
        return (only.map(tags.contains) ?? true) && !(skip.map(tags.contains) ?? false)
    }
}

/// The signals of one selection, as chat keys: what the app finds at capture time
/// (`RouteSignals.find`), what an eval case records (`scripts/route-eval/generate.py`) and what a
/// learned case keeps (`RouteLearning`). The model gets them as each chat's evidence.
struct RouteCaseSignals: Codable, Sendable {
    struct Named: Codable, Sendable { var value: String; var message: [String]; var command: [String]? }
    struct Pick: Codable, Sendable { var kind: String; var chats: [String] }
    var port: Named?
    var file: Named?
    var t3window: [String]?
    var lastPick: Pick?
    /// The chat the user moved the last selection from this page or window to, by hand.
    var corrected: Pick?
    /// The chats whose latest message, less than an hour old, links to the selected page.
    var linked: [String]?
    /// The chats whose messages of the last 2 days named the page's `host:port` address
    /// (`RouteSignals.hosted`). No evidence line: the chat line lists its addresses.
    var host: [String]?

    /// Every signal the eval knows (`--route-signals`).
    static let all: Set<String> = ["port", "file", "t3window", "lastPick", "corrected", "linked"]
    /// The signals the app sends. Each one is here because the eval kept it (see
    /// scripts/route-eval/README.md); one that did not raise the score went out again.
    static let inApp: Set<String> = ["port", "file", "t3window", "lastPick", "corrected", "linked"]

    /// Fills the signals the app keeps in memory (`RouteSignals`): the last selection from this
    /// place and a correction from it.
    mutating func addMemory(of s: RouteSelection, keys: Set<String>) {
        if let place = RouteSignals.place(of: s) {
            let kind = place.hasPrefix("page:") ? "page" : "window"
            if let key = RouteSignals.lastPicks()[place], keys.contains(key) { lastPick = .init(kind: kind, chats: [key]) }
            if let key = RouteSignals.corrections()[place], keys.contains(key) { corrected = .init(kind: kind, chats: [key]) }
        }
    }

    /// The chat the signals name before the model is asked, for the card at once, and whether it
    /// is sure enough to skip the call. Sure: the T3 Code window's chat, or a fresh link or last
    /// selection that no other signal contradicts (right in 24 of 24 eval cases, above the
    /// model's sure answers at 0.94), or the one chat that named the page's address (`host`). A correction or a lone port is a guess the model checks.
    /// Before the searches are back (`port` and `file` nil), it is the guess for the card only.
    func localGuess() -> (key: String, sure: Bool)? {
        if let t = t3window, t.count == 1 { return (t[0], true) }
        // One chat named the page's address: its agent started or showed that server. Right in
        // every eval case where it fired, as a hard rule before the model (6 of 6 with 2 days of
        // messages, 2 of 2 with the turns T3 sends).
        if let h = host, h.count == 1 { return (h[0], true) }
        let fresh = Set(linked ?? [])
        var last = lastPick?.chats.first
        if let l = last, !fresh.isEmpty, !fresh.contains(l) { last = nil }
        let correction = corrected?.chats.first
        if correction != nil { last = nil }
        let named = fresh.union(last.map { [$0] } ?? []).union(port?.message ?? []).union(file?.message ?? [])
            .union(correction.map { [$0] } ?? [])
        let guess = correction ?? (fresh.count == 1 ? fresh.first : nil) ?? last ?? (port?.message.count == 1 ? port?.message.first : nil)
        guard let key = guess else { return nil }
        // Signals that disagree go to the model, even when one outweighs the other as evidence.
        let sure = correction == nil && (fresh.contains(key) || last == key) && named == [key]
            && (lastPick?.chats.first).map { $0 == key } ?? true
        return (key, sure)
    }

    /// The evidence lines for one chat. A correction outweighs the plain last selection from the
    /// same place: with one, the last selection's line is left out. So does a fresh link to the
    /// page in another chat's latest message: the last selection may be hours old.
    func evidence(for key: String, using names: Set<String>) -> [String]? {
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
        if correction == nil, names.contains("lastPick"), let p = lastPick, p.chats.contains(key) {
            out.append(RouteEvidence.lastPick(page: p.kind == "page"))
        }
        return out.isEmpty ? nil : out
    }
}
