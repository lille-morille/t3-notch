import AppKit

/// `t3notch route …`: what routing sent, and a report when it chose the wrong chat. For agents:
/// when the user says a note from T3 Notch landed in the wrong chat, the agent in that chat
/// runs `t3notch route wrong`. It reads the send log and failures in the private eval folder
/// (`RouteLearning`), so it works on the Mac that runs the app. Output is TOON, `--json` for JSON.
@MainActor
enum RouteCLI {
    static let help = """
        usage: t3notch route <log|wrong|cases|suggest-rules> [--json]
        commands:
          log [--limit N]                 the last selections sent at once, with the model's scores
          wrong [--chat <thread id>] [--send <id> | --message <id> | --words "<first words>"]
                [--should <thread id> | --should-new <project>] [--why "<text>"]
                                          report a send that went to the wrong chat: saves it as a failure
                                          case and records the correction. With --should, the running app
                                          takes the note back from the wrong chat (or tells that chat it
                                          was a mistake) and sends it to the right one.
          cases                           the saved failures
          suggest-rules                   prints routing rule lines made from the failures, to apply with
                                          `t3notch settings set routeRules`. Made on this Mac; nothing is sent.
        defaults: --chat is $T3CODE_THREAD_ID (the agent's own chat); the send is the newest one to that chat.
        files: \(tilde(RouteLearning.folder.path)) (private, on this Mac only)
        """

    static func run(_ args: [String], json: Bool) -> Int32 {
        var rest = args
        guard let sub = rest.first, !["--help", "-h", "help"].contains(sub) else { print(help); return 0 }
        rest.removeFirst()
        if rest.contains("--help") || rest.contains("-h") { print(help); return 0 }
        switch sub {
        case "log": return log(&rest, json: json)
        case "wrong": return wrong(&rest, json: json)
        case "cases": return cases(json: json)
        case "suggest-rules": return suggestRules()
        default:
            print("error: unknown route command \(sub)")
            print("help: commands: log, wrong, cases, suggest-rules. Run `t3notch route --help`")
            return 2
        }
    }

    // MARK: Commands

    private static func log(_ args: inout [String], json: Bool) -> Int32 {
        let limit = value("--limit", &args).flatMap(Int.init) ?? 10
        let sends = Array(RouteLearning.sends().prefix(limit))
        if json { printJSON(sends.map(object)); return 0 }
        print("sends[\(sends.count)]{id,at,chat,how,next,nextP,top}:")
        for s in sends {
            let top = s.ranked.first.map { "\($0.title) \(fmt($0.p))" } ?? "none"
            print("  " + [s.id, iso(s.at), s.title, s.how, s.next?.title ?? "none", s.next.map { fmt($0.p) } ?? "-", top]
                .map(toon).joined(separator: ","))
        }
        print("help[1]:")
        print("  Run `t3notch route wrong --send <id>` when one went to the wrong chat")
        return 0
    }

    private static func wrong(_ args: inout [String], json: Bool) -> Int32 {
        let chat = value("--chat", &args) ?? ProcessInfo.processInfo.environment["T3CODE_THREAD_ID"]
        let sendId = value("--send", &args), messageId = value("--message", &args), words = value("--words", &args)
        let should = value("--should", &args), shouldNew = value("--should-new", &args), why = value("--why", &args)
        if let flag = args.first { print("error: unknown argument \(flag)"); print("help: run `t3notch route --help`"); return 2 }
        if should != nil && shouldNew != nil { print("error: give --should or --should-new, not both"); return 2 }
        let sends = RouteLearning.sends()
        let found = sends.first { s in
            if let sendId { return s.id == sendId }
            if let messageId { return s.messageId == messageId }
            if let chat, !s.chat.hasSuffix(chat) { return false }
            if let words {
                let d = RouteLearning.draft(of: s), comment = (RouteLearning.record(of: s)?["case"] as? [String: Any])?["comment"]
                let text = ([d?.text ?? "", comment as? String ?? ""] + (d?.clips.map(\.comment) ?? []))
                    .joined(separator: " ").lowercased()
                return text.contains(words.lowercased())
            }
            return true
        }
        guard let send = found else {
            print("error: no send found\(chat.map { " to chat \($0)" } ?? "") in the send log on this Mac")
            print("help: run `t3notch route log` to see the sends; a send from another Mac is in that Mac's log")
            return 1
        }
        // The right chat as a send's chat key: the same environment as the wrong chat.
        let env = send.chat.split(separator: "/").first.map(String.init) ?? ""
        let shouldKey = should.map { $0.contains("/") ? $0 : env + "/" + $0 }
        let expect = shouldKey ?? shouldNew.map { "new:" + $0 }
        guard let url = RouteLearning.saveFailure(send, should: expect, why: why, by: "cli") else {
            print("error: could not save the failure in \(tilde(RouteLearning.folder.path))")
            return 1
        }
        var did = ["saved the failure case", "recorded the correction for the next selection from that place"]
        if let s = RouteLearning.selection(of: send), let key = shouldKey {
            RouteSignals.remember(s, key, corrected: true, wait: true)
            SettingsSync.post(key: "routeCorrections")
        }
        if let expect { RouteLearning.relabel(sentAt: send.at, to: expect) }
        var outcome: String?
        if let target = shouldKey ?? shouldNew.map({ "new:" + $0 }) {
            outcome = RouteRequest.ask(send: send, to: target)
            did.append(outcome ?? "the app did not answer: is T3 Notch running on this Mac? The note was not sent again")
        }
        if json {
            printJSON(["send": object(send), "file": url.path, "did": did, "candidates": send.ranked.filter { $0.key != send.chat }
                .map { ["key": $0.key, "title": $0.title, "p": Decimal(string: fmt($0.p)) ?? 0] }])
            return outcome == nil && expect != nil ? 1 : 0
        }
        print("reported:")
        print("  send: \(send.id)")
        print("  wrongChat: \(toon(send.title))")
        print("  how: \(send.how)")
        print("  file: \(tilde(url.path))")
        print("did[\(did.count)]:")
        for d in did { print("  \(d)") }
        if expect == nil {
            let others = send.ranked.filter { $0.key != send.chat }
            print("candidates[\(others.count)]{chat,title,p}:")
            for c in others { print("  " + [c.key.split(separator: "/").last.map(String.init) ?? c.key, c.title, fmt(c.p)].map(toon).joined(separator: ",")) }
            print("help[1]:")
            print("  Ask the user which chat was right, then run `t3notch route wrong --send \(send.id) --should <thread id>`")
        }
        // Saved, but the note did not go to the right chat.
        return outcome == nil && expect != nil ? 1 : 0
    }

    private static func cases(json: Bool) -> Int32 {
        let items = RouteLearning.failures().compactMap { url -> [String: Any]? in
            guard let d = try? Data(contentsOf: url), var o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
            o["file"] = url.path
            o["case"] = nil
            o["rules"] = nil
            return o
        }
        if json { printJSON(items); return 0 }
        print("failures[\(items.count)]{at,wrongTitle,should,by,why,file}:")
        for o in items {
            print("  " + [o["at"] as? String ?? "", o["wrongTitle"] as? String ?? "", o["should"] as? String ?? "unknown",
                          o["by"] as? String ?? "", o["why"] as? String ?? "", tilde(o["file"] as? String ?? "")]
                .map(toon).joined(separator: ","))
        }
        print("help[1]:")
        print("  Replay them: python3 scripts/route-eval/collect.py, then ROUTE_EVAL_CASES=<file> scripts/route-eval/run.sh")
        return 0
    }

    /// Rule lines from the failures whose right chat is known: one per place (page host or app),
    /// with the user's reasons. A local summary; no model call.
    private static func suggestRules() -> Int32 {
        var byPlace: [String: (should: [String], why: [String])] = [:]
        for url in RouteLearning.failures() {
            guard let d = try? Data(contentsOf: url), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let c = o["case"] as? [String: Any], let should = o["should"] as? String else { continue }
            let chats = c["chats"] as? [[String: Any]] ?? []
            let title = should.hasPrefix("new:") ? "a new chat in \(should.dropFirst(4))"
                : (chats.first { $0["key"] as? String == should }?["title"] as? String).map { "the chat \u{201C}\($0)\u{201D}" } ?? should
            let place = (c["host"] as? String).map { "a page on \($0)" } ?? (c["app"] as? String).map { "\($0)" } ?? "this kind of selection"
            byPlace[place, default: ([], [])].should.append(title)
            if let why = o["why"] as? String, !why.isEmpty { byPlace[place]?.why.append(why) }
        }
        guard !byPlace.isEmpty else {
            print("rules: none yet (no failure with a known right chat)")
            print("help: report with `t3notch route wrong --should <thread id> --why \"<reason>\"`")
            return 0
        }
        print("rules: |")
        for (place, v) in byPlace.sorted(by: { $0.key < $1.key }) {
            let most = Dictionary(grouping: v.should, by: { $0 }).max { $0.value.count < $1.value.count }?.key ?? ""
            let why = v.why.isEmpty ? "" : " (\(Set(v.why).sorted().joined(separator: "; ")))"
            print("  A selection from \(place) goes to \(most)\(why).")
        }
        print("help[1]:")
        print("  Edit the lines, then add them with `t3notch settings set routeRules --file <file>`")
        return 0
    }

    // MARK: Helpers

    private static func object(_ s: RouteLearning.Send) -> [String: Any] {
        var o: [String: Any] = ["id": s.id, "at": iso(s.at), "chat": s.chat, "title": s.title, "how": s.how,
                                "ranked": s.ranked.map { ["key": $0.key, "title": $0.title, "p": Decimal(string: fmt($0.p)) ?? 0] }]
        o["messageId"] = s.messageId
        return o
    }

    private static func value(_ flag: String, _ args: inout [String]) -> String? {
        guard let i = args.firstIndex(of: flag), args.indices.contains(i + 1) else { return nil }
        let v = args[i + 1]
        args.removeSubrange(i...(i + 1))
        return v
    }

    private static func iso(_ d: Date) -> String { ISO8601DateFormatter().string(from: d) }
    private static func fmt(_ p: Double) -> String { String(format: "%.2f", p) }
    static func tilde(_ path: String) -> String { path.replacingOccurrences(of: NSHomeDirectory(), with: "~") }

    private static func toon(_ s: String) -> String {
        s.contains(",") || s.contains("\"") || s.contains("\n") || s.hasPrefix(" ") || s.hasSuffix(" ")
            ? "\"" + s.replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "\n", with: " ") + "\"" : s
    }

    private static func printJSON(_ o: Any) {
        if let d = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys]),
           let s = String(data: d, encoding: .utf8) { print(s) }
    }
}

/// `t3notch route wrong --should …` asks the running app to send the note again: the command
/// line has no T3 connection of its own. The request is a file in the private eval folder and a
/// distributed notification; the app writes its answer beside the request.
enum RouteRequest {
    static var name: Notification.Name {
        Notification.Name((Bundle.main.bundleIdentifier ?? "dev.t3notch.app") + ".routeCorrect")
    }

    private static var dir: URL { RouteLearning.folder.appendingPathComponent("requests") }

    /// Asks the app and waits up to 20 s. Returns what the app did, or nil with no answer.
    @MainActor
    static func ask(send: RouteLearning.Send, to target: String) -> String? {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let id = UUID().uuidString.lowercased()
        let req = dir.appendingPathComponent(id + ".json"), answer = dir.appendingPathComponent(id + ".answer")
        guard let data = try? JSONSerialization.data(withJSONObject: ["send": send.id, "to": target]),
              (try? data.write(to: req, options: .atomic)) != nil else { return nil }
        chmod(req.path, 0o600)
        defer { try? FileManager.default.removeItem(at: req); try? FileManager.default.removeItem(at: answer) }
        DistributedNotificationCenter.default().postNotificationName(name, object: id, userInfo: nil, deliverImmediately: true)
        let until = Date().addingTimeInterval(20)
        while Date() < until {
            if let text = try? String(contentsOf: answer, encoding: .utf8) { return text }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        return nil
    }

    /// In the app: runs each request with `handle` and writes its answer.
    static func observe(_ handle: @escaping @MainActor (_ send: RouteLearning.Send, _ to: String) async -> String) -> NSObjectProtocol {
        DistributedNotificationCenter.default().addObserver(forName: name, object: nil, queue: .main) { note in
            guard let id = note.object as? String, id.allSatisfy({ $0.isHexDigit || $0 == "-" }) else { return }
            let req = dir.appendingPathComponent(id + ".json")
            guard let d = try? Data(contentsOf: req), let o = try? JSONSerialization.jsonObject(with: d) as? [String: String],
                  let sendId = o["send"], let to = o["to"],
                  let send = RouteLearning.sends().first(where: { $0.id == sendId }) else { return }
            _ = MainActor.assumeIsolated {
                Task { @MainActor in
                    let text = await handle(send, to)
                    let url = dir.appendingPathComponent(id + ".answer")
                    try? text.write(to: url, atomically: true, encoding: .utf8)
                    chmod(url.path, 0o600)
                }
            }
        }
    }
}
