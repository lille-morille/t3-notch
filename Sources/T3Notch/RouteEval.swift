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
