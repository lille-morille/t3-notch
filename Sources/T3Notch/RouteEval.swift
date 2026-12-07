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

/// What `--route-check` changes for an eval variant: `--route-without element,path,folder,port,message`
/// leaves those out (`message`: each chat's last message, which the app always sends), `--route-instructions <file>` replaces the question's instructions, and
/// `--route-only <tag>` runs only the cases with that tag.
struct RouteVariant {
    var without: Set<String> = []
    var instructions: String?
    var only: String?
    /// `--route-signals port,file,t3window,lastPick`: the case signals to send as evidence.
    var signals: Set<String> = []

    init() {}

    init(args: [String], value: (String) -> String?) {
        without = Set((value("--route-without") ?? "").split(separator: ",").map(String.init))
        instructions = value("--route-instructions").flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        only = value("--route-only")
        signals = Set((value("--route-signals") ?? "").split(separator: ",").map(String.init))
    }
}

/// The signals an eval case records (`scripts/route-eval/generate.py`), as chat keys.
struct RouteCaseSignals: Decodable {
    struct Named: Decodable { var value: String; var message: [String] }
    struct Pick: Decodable { var kind: String; var chats: [String] }
    var port: Named?
    var file: Named?
    var t3window: [String]?
    var lastPick: Pick?

    func evidence(for key: String, using names: Set<String>) -> [String]? {
        var out: [String] = []
        if names.contains("port"), let p = port, p.message.contains(key) { out.append(RouteEvidence.port(p.value)) }
        if names.contains("file"), let f = file, f.message.contains(key) { out.append(RouteEvidence.file(f.value)) }
        if names.contains("t3window"), t3window?.contains(key) == true { out.append(RouteEvidence.t3Window) }
        if names.contains("lastPick"), let p = lastPick, p.chats.contains(key) { out.append(RouteEvidence.lastPick(page: p.kind == "page")) }
        return out.isEmpty ? nil : out
    }
}
