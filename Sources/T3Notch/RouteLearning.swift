import AppKit
import Foundation

/// One routed selection as the app saw it: enough to replay it in the eval
/// (`--route-check`, the case format of scripts/route-check/cases.json).
struct RouteTrace: Sendable {
    var selection: RouteSelection
    /// The chats the model chose from, new chats too.
    var chats: [RouteChat]
    var signals: RouteCaseSignals
    var lastOpened: String
    /// The answer the landing used, or the last one shown; nil when no call was made.
    var answer: RouteAnswer?
    /// A hard match chose the chat, with no call.
    var hard = false
    /// Strong local evidence chose the chat, with no call (`RouteCaseSignals.localGuess`).
    var local = false
    var rules: String?
    var at = Date()
}

/// What routing learns, kept on this Mac only, in the private eval folder
/// (`~/.local/share/t3-notch/route-eval/`, folders 700, files 600):
/// - `learned/cases.json`: each selection that landed, as an eval case. A chat picked by hand
///   against the model's choice is `corrected`, one picked with no call `chosen`, the model's
///   choice kept `accepted`. At most `maxLearned`, the oldest go.
/// - `sends/`: the last `maxSends` selections sent at once, with the message, its picture and
///   the model's scores, so a wrong route can be reported later (`t3notch route wrong`).
/// - `failures/<time>.json`: a send reported as the wrong chat, with its replay data.
/// Nothing here goes to the provider unless an eval is run on it.
enum RouteLearning {
    static let maxLearned = 300
    static let maxSends = 50

    enum Kind: String { case corrected, chosen, accepted }

    /// The line the agent gets with a note the model routed (`Store.agentNote`).
    static let agentNote = "T3 Notch's automatic routing chose this chat for the selection. If the user says it is the "
        + "wrong chat, run `t3notch route wrong` on the Mac that runs T3 Notch (see `t3notch route --help`). "
        + "From another machine, run it there over SSH with your chat id: "
        + "`ssh <the Mac that runs T3 Notch> \"~/.local/bin/t3notch route wrong --chat $T3CODE_THREAD_ID\"`."

    /// `--select-dry` and checks: nothing is kept.
    nonisolated(unsafe) static var dry = false

    nonisolated static var folder: URL {
        if let dir = ProcessInfo.processInfo.environment["T3NOTCH_ROUTE_EVAL_DIR"], !dir.isEmpty {
            return URL(fileURLWithPath: dir)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/t3-notch/route-eval")
    }

    private static let queue = DispatchQueue(label: "t3notch.route-learning")

    // MARK: Cases

    /// The answer the chat `key` gives as an eval case's `expect`: a new chat is `new:<project>`.
    static func expect(_ key: String, in chats: [RouteChat]) -> String {
        if let c = chats.first(where: { $0.key == key }), c.isNew { return "new:" + (c.project ?? c.title) }
        return key
    }

    /// The trace as one eval case. `image` is the picture's path, relative to the case file.
    static func caseObject(_ t: RouteTrace, name: String, expect: String, tags: [String], image: String?) -> [String: Any] {
        var c: [String: Any] = ["name": name, "lastOpened": t.lastOpened, "expect": expect, "tags": tags]
        c["image"] = image
        c["comment"] = t.selection.comment.isEmpty ? nil : t.selection.comment
        c["app"] = t.selection.appName
        c["window"] = t.selection.windowTitle
        c["host"] = t.selection.host
        c["path"] = t.selection.path
        c["element"] = t.selection.element
        c["pickedBy"] = t.selection.pickedBy
        let minutes = { (d: Date?) in d.map { ($0.distance(to: t.at) / 6).rounded() / 10 } }
        c["chats"] = t.chats.filter { !$0.isNew }.map { ch -> [String: Any] in
            var o: [String: Any] = ["key": ch.key, "title": ch.title]
            o["project"] = ch.project
            o["branch"] = ch.branch
            o["folder"] = ch.folder
            o["status"] = ch.status
            o["lastMessage"] = ch.lastMessage
            o["openedMinutesAgo"] = minutes(ch.openedAt)
            o["activeMinutesAgo"] = minutes(ch.activityAt)
            return o
        }
        if let data = try? JSONEncoder().encode(t.signals), let o = try? JSONSerialization.jsonObject(with: data) { c["signals"] = o }
        if let a = t.answer {
            c["learned"] = ["pick": a.pick, "p": a.probabilities[a.pick] ?? 0,
                            "ranked": a.ranked.prefix(5).map { ["key": $0.key, "p": $0.p] }] as [String: Any]
        }
        return c
    }

    /// "20261207T152529Z" in UTC. No date formatter: a new one took ms of the main thread at
    /// each send.
    private static func stamp(_ d: Date) -> String {
        var t = time_t(d.timeIntervalSince1970.rounded(.down))
        var c = tm()
        gmtime_r(&t, &c)
        return String(format: "%04d%02d%02dT%02d%02d%02dZ", c.tm_year + 1900, c.tm_mon + 1, c.tm_mday,
                      c.tm_hour, c.tm_min, c.tm_sec)
    }

    /// The selection landed in `destination`: keeps it as a learned case.
    static func learn(_ t: RouteTrace, destination: String, kind: Kind) {
        queue.async {
            let dir = folder.appendingPathComponent("learned")
            guard makeDir(dir), makeDir(dir.appendingPathComponent("shots")) else { return }
            let name = "\(stamp(t.at))-\(kind.rawValue)-\(UUID().uuidString.prefix(4).lowercased())"
            var image: String?
            if let jpeg = t.selection.jpeg, write(jpeg, to: dir.appendingPathComponent("shots/\(name).jpg")) {
                image = "shots/\(name).jpg"
            }
            let expect = expect(destination, in: t.chats)
            var tags = ["learned", kind.rawValue, destination == t.lastOpened ? "stay" : "move",
                        t.selection.comment.isEmpty ? "no-comment" : "comment"]
            if t.answer == nil { tags.append(t.hard ? "hard" : "no-call") }
            let file = dir.appendingPathComponent("cases.json")
            var spec = (try? Data(contentsOf: file)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            var cases = spec["cases"] as? [[String: Any]] ?? []
            cases.append(caseObject(t, name: name, expect: expect, tags: tags, image: image))
            for old in cases.dropLast(maxLearned) {
                if let img = old["image"] as? String { try? FileManager.default.removeItem(at: dir.appendingPathComponent(img)) }
            }
            cases = Array(cases.suffix(maxLearned))
            spec["cases"] = cases
            spec["rules"] = t.rules
            spec["projects"] = Array(Set(t.chats.filter(\.isNew).compactMap(\.project))).sorted()
            if let data = try? JSONSerialization.data(withJSONObject: spec, options: [.prettyPrinted, .sortedKeys]) {
                _ = write(data, to: file)
            }
        }
    }

    /// A learned case turned out wrong (a wrong route was marked): it now expects `expect`.
    static func relabel(sentAt: Date, to expect: String) {
        queue.async {
            let file = folder.appendingPathComponent("learned/cases.json")
            guard let data = try? Data(contentsOf: file),
                  var spec = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  var cases = spec["cases"] as? [[String: Any]] else { return }
            let prefix = stamp(sentAt) + "-"
            for i in cases.indices where (cases[i]["name"] as? String)?.hasPrefix(prefix) == true {
                cases[i]["expect"] = expect
                cases[i]["tags"] = ((cases[i]["tags"] as? [String]) ?? []).map {
                    ["accepted", "chosen"].contains($0) ? Kind.corrected.rawValue : $0
                }
            }
            spec["cases"] = cases
            if let d = try? JSONSerialization.data(withJSONObject: spec, options: [.prettyPrinted, .sortedKeys]) { _ = write(d, to: file) }
        }
    }

    // MARK: The send log

    /// One selection sent at once, as `t3notch route log` lists it.
    struct Send: Codable, Sendable {
        var id: String
        var at: Date
        /// The chat it went to, its key and title.
        var chat: String
        var title: String
        /// The message T3 got, when known.
        var messageId: String?
        /// How the chat was chosen: model, local (strong local evidence, no call), hard, chosen (by
        /// hand) or stayed (no call).
        var how: String
        /// The model's top chats: key, title, p.
        var ranked: [Choice]
        /// The case file with the replay data, relative to `sends/`.
        var file: String
        struct Choice: Codable, Sendable { var key: String; var title: String; var p: Double }

        /// Routing chose the chat on its own: the model or local evidence.
        var routed: Bool { how == "model" || how == "local" }
        /// The model's best choice other than the chat it went to.
        var next: Choice? { ranked.first { $0.key != chat } }
    }

    /// Keeps the send: its case (expect is the chat it went to) and the draft that was sent, so
    /// it can be sent again to the right chat.
    @discardableResult
    static func logSend(_ t: RouteTrace, to chat: String, title: String, messageId: String?, how: String,
                        draft: ChatDraft, titles: [String: String]) -> Send {
        let id = String(UUID().uuidString.prefix(8)).lowercased()
        let name = "\(stamp(t.at))-\(id)"
        let ranked = (t.answer?.ranked ?? []).prefix(5).map {
            Send.Choice(key: $0.key, title: titles[$0.key] ?? $0.key, p: ($0.p * 1000).rounded() / 1000)
        }
        let send = Send(id: id, at: t.at, chat: chat, title: title, messageId: messageId, how: how,
                        ranked: Array(ranked), file: name + ".json")
        queue.async {
            let dir = folder.appendingPathComponent("sends")
            guard makeDir(dir) else { return }
            var image: String?
            if let jpeg = t.selection.jpeg, write(jpeg, to: dir.appendingPathComponent(name + ".jpg")) { image = name + ".jpg" }
            var o: [String: Any] = ["case": caseObject(t, name: name, expect: expect(chat, in: t.chats),
                                                       tags: ["send", how], image: image)]
            for (k, v) in [("send", try? JSONEncoder.iso.encode(send)), ("draft", try? JSONEncoder().encode(draft))] {
                if let v, let obj = try? JSONSerialization.jsonObject(with: v) { o[k] = obj }
            }
            o["rules"] = t.rules
            o["projects"] = Array(Set(t.chats.filter(\.isNew).compactMap(\.project))).sorted()
            if let data = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]) {
                _ = write(data, to: dir.appendingPathComponent(name + ".json"))
            }
            // The oldest go, with their pictures.
            let files = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasSuffix(".json") }.sorted()
            for old in files.dropLast(maxSends) {
                try? FileManager.default.removeItem(at: dir.appendingPathComponent(old))
                try? FileManager.default.removeItem(at: dir.appendingPathComponent(old.replacingOccurrences(of: ".json", with: ".jpg")))
            }
        }
        return send
    }

    /// The logged sends, newest first.
    static func sends() -> [Send] {
        queue.sync {}
        let dir = folder.appendingPathComponent("sends")
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasSuffix(".json") }.sorted()
        return files.reversed().compactMap { f in
            guard let data = try? Data(contentsOf: dir.appendingPathComponent(f)),
                  let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let s = o["send"],
                  let sd = try? JSONSerialization.data(withJSONObject: s) else { return nil }
            return try? JSONDecoder.iso.decode(Send.self, from: sd)
        }
    }

    /// The full record of a logged send: its case, draft, rules and projects.
    static func record(of send: Send) -> [String: Any]? {
        queue.sync {}
        let url = folder.appendingPathComponent("sends").appendingPathComponent(send.file)
        return (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    static func draft(of send: Send) -> ChatDraft? {
        guard let d = record(of: send)?["draft"], let data = try? JSONSerialization.data(withJSONObject: d) else { return nil }
        return try? JSONDecoder().decode(ChatDraft.self, from: data)
    }

    /// The selection a logged send came from, for the routing memory.
    static func selection(of send: Send) -> RouteSelection? {
        guard let c = record(of: send)?["case"] as? [String: Any] else { return nil }
        return RouteSelection(jpeg: nil, comment: c["comment"] as? String ?? "", appName: c["app"] as? String,
                              windowTitle: c["window"] as? String, host: c["host"] as? String,
                              path: c["path"] as? String, element: c["element"] as? String,
                              pickedBy: c["pickedBy"] as? String)
    }

    // MARK: Failures

    /// Saves a send reported as the wrong chat as a failure case: the right chat when known
    /// (`should`, a key or `new:<project>`), else `not:<the chat it went to>`. Returns the file.
    @discardableResult
    static func saveFailure(_ send: Send, should: String?, why: String?, by: String) -> URL? {
        guard let rec = record(of: send), var c = rec["case"] as? [String: Any] else { return nil }
        let dir = folder.appendingPathComponent("failures")
        guard makeDir(dir) else { return nil }
        let name = stamp(Date())
        if let img = c["image"] as? String {
            let from = folder.appendingPathComponent("sends").appendingPathComponent(img)
            let to = dir.appendingPathComponent(name + ".jpg")
            try? FileManager.default.removeItem(at: to)
            if (try? FileManager.default.copyItem(at: from, to: to)) != nil {
                chmod(to.path, 0o600)
                c["image"] = name + ".jpg"
            } else { c["image"] = nil }
        }
        c["name"] = "failure-\(name)"
        c["expect"] = should ?? "not:" + send.chat
        c["tags"] = ["failure", send.how, should == nil ? "expect-not" : "expect-known"]
        var o: [String: Any] = ["at": ISO8601DateFormatter().string(from: Date()), "by": by, "case": c,
                                "wrongChat": send.chat, "wrongTitle": send.title,
                                "scores": send.ranked.map { ["key": $0.key, "title": $0.title, "p": $0.p] }]
        o["why"] = why
        o["should"] = should
        o["rules"] = rec["rules"]
        o["projects"] = rec["projects"]
        let url = dir.appendingPathComponent(name + ".json")
        guard let data = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys]),
              write(data, to: url) else { return nil }
        Routing.log.notice("route failure saved \(url.lastPathComponent, privacy: .public) how=\(send.how, privacy: .public)")
        return url
    }

    /// Sets the right chat of a saved failure, once it is known.
    static func setShould(_ url: URL, _ should: String) {
        guard let data = try? Data(contentsOf: url), var o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              var c = o["case"] as? [String: Any] else { return }
        c["expect"] = should
        c["tags"] = ((c["tags"] as? [String]) ?? []).map { $0 == "expect-not" ? "expect-known" : $0 }
        o["case"] = c
        o["should"] = should
        if let d = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys]) { _ = write(d, to: url) }
    }

    static func failures() -> [URL] {
        let dir = folder.appendingPathComponent("failures")
        return ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { $0.hasSuffix(".json") }.sorted().reversed().map { dir.appendingPathComponent($0) }
    }

    // MARK: Files

    private static func makeDir(_ url: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            chmod(url.path, 0o700)
            return true
        } catch { return false }
    }

    private static func write(_ data: Data, to url: URL) -> Bool {
        guard (try? data.write(to: url, options: .atomic)) != nil else { return false }
        chmod(url.path, 0o600)
        return true
    }
}

extension JSONEncoder {
    static var iso: JSONEncoder { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e }
}

extension JSONDecoder {
    static var iso: JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }
}

// MARK: - Taking a wrong route back

/// A send went to the wrong chat: take it back there and send it to the right one.
///
/// T3 can take a message back cleanly only while its run waits in the queue
/// (`queued-run.cancel`). Once the run started, T3 offers `run.interrupt` and a checkpoint
/// rollback; a rollback can also restore files, which in a shared checkout would undo other
/// work, so it is not used. Then the run is stopped and the wrong chat gets one short fixed
/// notice. The note itself goes to the right chat unchanged, with its pictures and references.
@MainActor
enum RouteCorrection {
    struct Outcome: Sendable {
        /// The message was taken back before its run started.
        var retracted = false
        /// The run it started was stopped.
        var interrupted = false
        /// The wrong chat got the notice.
        var noticed = false
        /// The note went to the right chat.
        var resent = false
        var error: String?

        var summary: String {
            var parts: [String] = []
            if retracted { parts.append("taken back from the wrong chat") }
            if interrupted { parts.append("its run stopped") }
            if noticed { parts.append("notice sent to the wrong chat") }
            parts.append(resent ? "sent to the right chat" : "not sent again" + (error.map { " (\($0))" } ?? ""))
            return parts.joined(separator: ", ")
        }
    }

    /// The fixed notice: it names the note by its first words.
    static func notice(firstWords: String, to title: String) -> String {
        let words = firstWords.isEmpty ? "the selection" : "\u{201C}\(firstWords)\u{201D}"
        return "Wrong chat: T3 Notch sent the note above (\(words)) here by mistake. It now went to \(title). "
            + "Ignore it, and stop or undo any work you started for it."
    }

    static func firstWords(_ text: String) -> String {
        let words = text.split(whereSeparator: \.isWhitespace).prefix(8).joined(separator: " ")
        return words.count > 60 ? String(words.prefix(60)) + "…" : words
    }

    /// Takes `send` back from its chat and sends its note to `dest`.
    static func correct(_ send: RouteLearning.Send, to dest: String, store: Store) async -> Outcome {
        var out = Outcome()
        guard let draft = RouteLearning.draft(of: send) else { out.error = "the note is no longer kept"; return out }
        let wrong = send.chat
        if let messageId = send.messageId, let runs = await store.runs(of: wrong),
           let run = runs.first(where: { $0["userMessageId"].string == messageId }), let runId = run["id"].string {
            switch run["status"].string {
            case "queued", "preparing":
                out.retracted = await store.command(["type": "queued-run.cancel", "runId": .string(runId)], on: wrong)
            case "starting", "running", "waiting":
                out.interrupted = await store.command(["type": "run.interrupt", "runId": .string(runId)], on: wrong)
            default: break
            }
        }
        if !out.retracted {
            let words = firstWords(draft.clips.first?.comment.isEmpty == false ? draft.clips[0].comment : draft.text)
            out.noticed = await store.send(notice(firstWords: words, to: store.title(of: dest) ?? "another chat"), to: wrong)
        }
        out.resent = await store.send(draft.text, steer: Settings.enterSteers, clips: draft.clips, to: dest)
        if !out.resent { out.error = store.lastSendError }
        if let s = RouteLearning.selection(of: send) { RouteSignals.remember(s, dest, corrected: true) }
        Routing.log.notice("route corrected: \(out.summary, privacy: .public)")
        return out
    }
}
