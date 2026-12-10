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
