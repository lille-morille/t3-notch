import Foundation
@_spi(Eval) import NotchRouter

/// `T3Notch --route-stable-check <cases.json>`: types made-up notes into the router module's
/// session with a fake model, and checks what the card shows and where ⏎ lands
/// (`scripts/route-eval/stable-cases.json`). No key, no T3 and no call. Exits 1 when a case fails.
enum RouteStableCheck {
    struct Chat: Decodable { var key: String; var title: String; var project: String? }
    struct Range: Decodable { var from: Int; var to: Int; var p: [String: Double] }
    struct ShellChat: Decodable {
        var id: String
        var title: String
        var activeMinutesAgo: Double
        var settledMinutesAgo: Double?
        var openedMinutesAgo: Double?
    }
    struct Case: Decodable {
        /// Exercise the Mac candidate index before the shared router.
        var shell: [ShellChat]?
        var candidates: [String]?
        var name: String
        var lastOpened: String
        var anchor: [String: Double]
        var answers: [Range]?
        var note: String
        var retype: String?
        var choose: String?
        var lateSeconds: Double?
        var shown: [String]
        var landed: String
        /// The capture's context as the app has it: each chat's footprint texts
        /// (`RouteFootprintCheck`), the page's address and the app's bundle id. With footprints the
        /// capture runs as in the app (its local guess included), not as in the eval.
        var footprints: [String: [RouteFootprintCheck.Text]]?
        var host: String?
        var bundle: String?
        /// How many times the model must be asked before the note (0: the card moved with no call).
        var anchorCalls: Int?
        /// How many times the model must be asked while typing the note.
        var noteCalls: Int?
        /// If set, model note calls fail with HTTP <code> instead of answering.
        var failNoteHTTP: Int?
        /// New chats among the candidates, by project (`new:<project>`).
        var newChats: [String]?
        /// A message with no capture, as the phone sends it: an empty `RouterCapture`, and a model
        /// that answers only with a note.
        var noCapture: Bool?
        /// The chat the capture shows (`RouterCapture.shownChat`), set as any client sets it.
        var shownChat: String?
        /// The list's prior (`RouterSession.prior.scores`) after the note, rounded to 2 decimals.
        var prior: [String: Double]?
    }
    struct File: Decodable { var chats: [Chat]; var projects: [String]?; var cases: [Case] }

    /// The model: the anchor without a note, else the answer for the note's word count.
    final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func add() { lock.lock(); n += 1; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return n }
    }
    struct FakeModel: RouterModel {
        let c: Case
        let anchorCalls = Calls()
        let noteCalls = Calls()
        func outcome(_ s: RouteSelection, chats: [RouteChat], lastOpened: String, now: Date) async
            -> Result<RouteAnswer, RouteFailure> {
            let words = s.comment.split(whereSeparator: \.isWhitespace).count
            if words == 0 { anchorCalls.add() } else { noteCalls.add() }
            if words == 0, c.noCapture == true { return .failure(.notAnswered) }
            if words > 0, let code = c.failNoteHTTP { return .failure(.http(code, "{\"error\":{\"message\":\"rate limited\"}}")) }
            var p = c.anchor
            if words > 0 {
                if let late = c.lateSeconds { try? await Task.sleep(for: .seconds(late)) }
                p = c.answers?.last { $0.from <= words && words <= $0.to }?.p ?? c.anchor
            }
            let pick = p.max { $0.value < $1.value }?.key ?? lastOpened
            return .success(RouteAnswer(pick: pick, probabilities: p, seconds: 0))
        }
    }

    static func runIfAsked() {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--route-stable-check"), args.indices.contains(i + 1) else { return }
        let url = URL(fileURLWithPath: args[i + 1])
        Task { @MainActor in exit(await run(url)) }
        RunLoop.main.run()
    }

    @MainActor
    static func run(_ url: URL) async -> Int32 {
        guard let data = try? Data(contentsOf: url), let file = try? JSONDecoder().decode(File.self, from: data) else {
            print("route-stable-check: cannot read \(url.path)"); return 2
        }
        Store.demo = true
        let chats = file.chats.map { RouteChat(key: $0.key, title: $0.title, project: $0.project, projectKey: $0.project) }
        var titles: [String] = []
        for t in file.chats.compactMap(\.project) + (file.projects ?? []) where !titles.contains(t) { titles.append(t) }
        let projects = titles.map { RouterProject(key: $0, title: $0) }
        var failed = 0
        for c in file.cases {
            let news = (c.newChats ?? []).map { RouteChat(key: ChatKey.newChat(project: $0), title: $0, isNew: true) }
            let options = c.shell.map { candidates($0, last: c.lastOpened) } ?? chats
            let (shown, landed, note, prior) = await type(c, chats: options + news, projects: projects)
            let optionsOK = c.candidates.map { $0 == options.map(\.key) } ?? true
            if !optionsOK { print("unexpected candidates: \(options.map(\.key))") }
            let priorOK = c.prior.map { $0 == prior } ?? true
            let ok = shown == c.shown && landed == c.landed && priorOK && optionsOK
            if !ok { failed += 1 }
            let priorLine = c.prior == nil ? "" : ", prior \(Self.line(prior))" + (priorOK ? "" : " (expected \(Self.line(c.prior ?? [:])))")
            print("\(ok ? "PASS" : "FAIL") \(c.name): shown \(shown.joined(separator: " → ")), landed \(landed)"
                  + (ok ? "" : " (expected \(c.shown.joined(separator: " → ")), landed \(c.landed))") + priorLine + note)
        }
        print("---\n\(file.cases.count - failed) of \(file.cases.count) passed")
        return failed == 0 ? 0 : 1
    }

    @MainActor
    static func candidates(_ rows: [ShellChat], last: String) -> [RouteChat] {
        let store = Store()
        store.demoConnect()
        let now = Date().timeIntervalSince1970 * 1000
        func stamp(_ minutes: Double) -> JSON { .number(now - minutes * 60_000) }
        let chats: [JSON] = rows.map { row in
            ["id": .string(row.id), "projectId": "p", "title": .string(row.title), "status": "idle",
             "latestUserMessageAt": stamp(row.activeMinutesAgo),
             "opens": ["openedAt": row.openedMinutesAgo.map(stamp) ?? .null],
             "settledAt": row.settledMinutesAgo.map(stamp) ?? .null,
             "settledOverride": row.settledMinutesAgo == nil ? .null : "settled"]
        }
        store.demoApply(["kind": "snapshot", "snapshot": [
            "snapshotSequence": .number(1), "threads": .array(chats),
            "projects": [["id": "p", "title": "Garden", "workspaceRoot": "/tmp/garden"]]]])
        return store.routeCandidates(lastOpened: last)
    }

    static func line(_ p: [String: Double]) -> String {
        p.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .map { "\($0.key) \(String(format: "%.2f", $0.value))" }.joined(separator: ", ")
    }

    /// Types the case's note word by word, with a pause after each word (the most reads), or
    /// with none and ⏎ at once when its answers come late.
    @MainActor
    static func type(_ c: Case, chats: [RouteChat], projects: [RouterProject]) async -> ([String], String, String, [String: Double]) {
        let model = FakeModel(c: c), now = Date()
        let index = c.footprints.map { all in
            RouteFootprintIndex(footprints: all.reduce(into: [String: RouteFootprint]()) { out, chat in
                out[chat.key] = RouteFootprintCheck.footprint(.init(key: chat.key, texts: chat.value), now: now)
            })
        }
        guard let session = RouterSession(RouterSetup(lastOpened: c.lastOpened, candidates: chats, projects: projects,
                                                      model: model, clock: EvalClock(date: now), footprints: index))
        else { return ([], "no session", "", [:]) }
        var shown: [String] = []
        let last = c.lastOpened
        session.onState = { s in
            let p = RouteReplay.place(s, lastOpened: last)
            if shown.last != p { shown.append(p) }
        }
        // Only the public init, as a client outside the Mac app has it.
        let capture = c.noCapture == true ? RouterCapture(shownChat: c.shownChat)
            : RouterCapture(app: "Safari", window: "Made-up page", host: c.host, shownChat: c.shownChat, bundleID: c.bundle)
        // Footprints, a chat in view and no capture run as in the app; the rest as in the eval.
        if index != nil || c.shownChat != nil || c.noCapture == true {
            session.capture(capture)
        } else {
            session.capture(capture, signals: RouteCaseSignals(), evidence: [])
        }
        await session.earlyAnswer()
        if shown.isEmpty { shown = [RouteReplay.place(session.state, lastOpened: last)] }
        if let chat = c.choose { session.choose(chat, how: "check") }
        let late = c.lateSeconds != nil
        func typeWords(_ text: String) async {
            let words = text.split(whereSeparator: \.isWhitespace)
            for n in 1...max(words.count, 1) where !words.isEmpty {
                session.noteChanged(words.prefix(n).joined(separator: " ") + (n < words.count ? " " : ""))
                if !late { await session.settle() }
            }
        }
        await typeWords(c.note)
        var final = c.note
        if let retype = c.retype {
            session.noteChanged("")
            await typeWords(retype)
            final = retype
        }
        let prior = session.prior.scores.mapValues { ($0 * 100).rounded() / 100 }
        // A late answer: the note's read starts, then ⏎ comes before its answer.
        if late {
            // Yielding a fixed number of times can send before the detached
            // model task even starts. Wait for the request, never its answer.
            let deadline = ContinuousClock.now + .seconds(1)
            while model.noteCalls.count == 0 && ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(1))
            }
        }
        let to = await session.send(note: final).value
        var note = ""
        if let seconds = c.lateSeconds {
            try? await Task.sleep(for: .seconds(seconds * 2))
            let came = session.stages.contains { $0.stage == "note" }
            let p = RouteReplay.place(session.state, lastOpened: last)
            if shown.last != p { shown.append(p) }
            note = came ? "; the note's answer came after ⏎ and was dropped" : "; the note's answer never came (not tested)"
            if !came { shown.append("no late answer") }
        }
        let landed = session.manual ? (c.choose ?? last) : (to ?? last)
        if let want = c.anchorCalls, model.anchorCalls.count != want {
            shown.append("model asked \(model.anchorCalls.count) times before the note, want \(want)")
        }
        if let want = c.noteCalls, model.noteCalls.count != want {
            shown.append("model asked \(model.noteCalls.count) times for the note, want \(want)")
        }
        return (shown, landed, note, prior)
    }
}
