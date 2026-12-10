import AppKit
@_spi(Eval) import NotchRouter

/// `T3Notch --route-check <cases.json> [--route-repeat N] [--route-detail low|high] [--route-model id]
/// [--route-rules <file>]`:
/// runs routing against fake chats, with no T3 and no island, and prints each decision, its
/// probabilities and its time, split into steps (`RouteTiming`).
///
/// For latency: `--route-cold` gives each case a new session, so its first call opens a new
/// connection, as a first call in the app does after a pause. `--route-warm` opens it first
/// (`DecisionClient.warmUp`), as select mode does when it starts. `--route-ab` does both in turn:
/// each case gets a new session, and every other case a warm-up, so slow and fast spells of the
/// provider fall on both halves alike (`--route-ab-start warm` starts with a warm-up). `--route-gap S` waits S seconds
/// before each case. `--route-side N` and `--route-quality Q` change the picture, `--route-pad N`
/// adds made-up chats up to N, `--route-cases "a|b"` runs only those cases.
///
/// It takes the key from `T3NOTCH_ROUTE_KEY` when set, else from the Keychain, and never prints it.
///
/// The file:
/// ```
/// {"rules": "optional: the user's own rules (Settings → Routing)",
///  "chats": [{"key": "a", "title": "…", "project": "…", "branch": "…", "openedMinutesAgo": 3,
///             "activeMinutesAgo": 1, "status": "Working", "lastMessage": "…"}],
///  "cases": [{"name": "…", "image": "shot.png", "comment": "…", "app": "Safari",
///             "window": "…", "host": "localhost:3000", "lastOpened": "a", "expect": "b"}]}
/// ```
/// A case may carry its own `"chats"` (they replace the file's) and `"tags"`. `--route-out <file.json>`
/// writes one record per case run (`RouteRecord`), for `scripts/route-eval`.
///
/// The projects of the chats (and the file's `"projects": ["Home"]`) that the rules name are new chats
/// the model may choose, as the app offers them (`Store.routeNewChats`), keyed `new:<project>`; a case
/// expects one by that key. The file's `"providers"` (as `server.getConfig` gives them) are the models
/// the rules may name (`Store.ruleModels`); a case's `"expectModel"` is the model a new chat should
/// get: `"<slug>/<effort>"`, `"<slug>"` or `"default"`.
///
/// Image paths are relative to the file. The case's last opened chat counts as opened a minute ago. Each case runs as the app runs it, through the router
/// module's session: one call without the comment (the anchor), then the comment pasted at once with a
/// pause before ⏎ (one read of it, `RouterSession`). `--route-replay` types it word by word.
enum RouteCheck {
    static func runIfAsked() {
        let args = CommandLine.arguments
        // `--store-route-key` saves the key it reads on stdin to the Keychain and quits, so a
        // key can be put on a Mac over ssh without showing it. `--has-route-key` says if one is saved.
        if args.contains("--store-route-key") {
            let input = String(data: FileHandle.standardInput.readDataToEndOfFile(), encoding: .utf8) ?? ""
            let key = input.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { print("route key: nothing on stdin"); exit(2) }
            let saved = RouteKey.save(key) && RouteKey.read() == key
            print(saved ? "route key: saved" : "route key: the Keychain refused it")
            exit(saved ? 0 : 1)
        }
        // `--route-local-guess <cases.json>`: the app's guess from each case's signals, with no
        // call: the guess the card shows at once (no searches yet) and the one after the searches,
        // and whether it is sure enough to skip the call. `scripts/route-eval/speed.py` reads it.
        if let i = args.firstIndex(of: "--route-local-guess"), args.indices.contains(i + 1) {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: args[i + 1])),
                  let spec = try? JSONDecoder().decode(File.self, from: data) else { print("route-local-guess: cannot read the file"); exit(2) }
            var out: [[String: Any]] = []
            let dump = RouteFootprintDumpFile.load(next: URL(fileURLWithPath: args[i + 1]))
            let now = Date()
            for c in spec.cases {
                var o: [String: Any] = ["name": c.name]
                if var s = c.signals {
                    // The footprints with `--route-footprint-on`; else as before.
                    if args.contains("--route-footprint-on"), let dump {
                        let sel = RouteSelection(appName: c.app, windowTitle: c.window, host: c.host, path: c.path, element: c.element,
                                                 screenText: (c.tags ?? []).contains("src:phone") ? c.ocr : nil)
                        s.footprint = dump.hits(sel, chats: (c.chats ?? spec.chats ?? []).map { ($0.key, $0.footprint) }, at: c.at, now: now)
                        if let h = s.footprint { o["footprint"] = h.mapValues { "\($0.level).\($0.reason)" } }
                    }
                    // Content origin unless `--route-origin-off`.
                    if !args.contains("--route-origin-off") { s.origin = origin(c.chats ?? spec.chats ?? []) }
                    if let h = s.origin { o["origin"] = h.mapValues { "\($0.level)" } }
                    let after = s.localGuess()
                    s.port = nil
                    s.file = nil
                    s.host = nil
                    let first = s.localGuess()
                    o["first"] = first?.key
                    o["guess"] = after?.key
                    o["sure"] = after?.sure ?? false
                    o["reason"] = after?.reason
                }
                out.append(o)
            }
            let json = (try? JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys])) ?? Data()
            print(String(data: json, encoding: .utf8) ?? "[]")
            exit(0)
        }
        if args.contains("--has-route-key") {
            print(RouteKey.read() != nil ? "route key: saved" : "route key: none")
            exit(0)
        }
        guard let i = args.firstIndex(of: "--route-check"), args.indices.contains(i + 1) else { return }
        let file = URL(fileURLWithPath: args[i + 1])
        func value(_ flag: String) -> String? {
            args.firstIndex(of: flag).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
        }
        var options = Options()
        options.repeats = value("--route-repeat").flatMap(Int.init) ?? 1
        options.detail = value("--route-detail")
        options.model = value("--route-model")
        options.cold = args.contains("--route-cold")
        options.warm = args.contains("--route-warm")
        options.ab = args.contains("--route-ab")
        options.abWarmFirst = value("--route-ab-start") == "warm"
        options.gap = value("--route-gap").flatMap(Double.init) ?? 0
        options.side = value("--route-side").flatMap(Double.init).map { CGFloat($0) } ?? Router.imageSide
        options.quality = value("--route-quality").flatMap(Double.init) ?? Router.jpegQuality
        options.pad = value("--route-pad").flatMap(Int.init) ?? 0
        options.only = value("--route-cases").map { Set($0.split(separator: "|").map(String.init)) }
        options.out = value("--route-out").map(URL.init(fileURLWithPath:))
        options.variant = RouteVariant(args: args, value: value)
        // `--route-origin-medium N`: the tokens a content origin evidence line needs (medium).
        if let n = value("--route-origin-medium").flatMap(Int.init) { RouteOrigin.mediumCount = n }
        let run = options
        Task { @MainActor in
            let code = await Self.run(file: file, run)
            exit(code)
        }
        RunLoop.main.run()
    }

    struct Chat: Decodable {
        var key: String, title: String
        var project: String?, branch: String?, status: String?, lastMessage: String?, folder: String?
        var openedMinutesAgo: Double?, activeMinutesAgo: Double?
        var messages: [String]?, hosts: [String]?, served: [String]?
        /// The chat's key in the footprint dump (`RouteFootprintDumpFile`).
        var footprint: String?
        /// The selected text's distinctive tokens this chat's recent messages hold (content
        /// origin, `RouteOrigin`; generate.py writes them, the text itself stays out), and the
        /// number of its word runs they share.
        var origin: [String]?
        var originRuns: Int?
    }

    /// Content origin from the cases' chats: the match on the tokens each chat holds and the runs
    /// it shares. The tokens no chat holds change nothing in `RouteOrigin.match`, so their union
    /// stands for the selection.
    static func origin(_ chats: [Chat]) -> [String: RouteOrigin.Hit]? {
        let sets = chats.reduce(into: [String: Set<String>]()) { out, c in if let o = c.origin { out[c.key] = Set(o) } }
        let runs = chats.reduce(into: [String: Int]()) { out, c in if let r = c.originRuns { out[c.key] = r } }
        let hits = RouteOrigin.match(picked: sets.values.reduce(into: Set<String>()) { $0.formUnion($1) }, chats: sets, runs: runs)
        return hits.isEmpty ? nil : hits
    }

    struct Case: Decodable {
        var name: String
        var image: String?
        var comment: String?
        var ocr: String?
        var app: String?, window: String?, host: String?, path: String?, element: String?
        var lastOpened: String
        var expect: String
        var chats: [Chat]?
        var tags: [String]?
        var signals: RouteCaseSignals?
        var expectModel: String?
        /// When the selection was made, in seconds since 1970: the footprints count what came before.
        var at: Double?
    }

    struct File: Decodable {
        var rules: String?; var chats: [Chat]?; var cases: [Case]; var projects: [String]?; var providers: [JSON]?
    }

    struct Options: Sendable {
        var repeats = 1
        var detail: String?, model: String?
        var cold = false, warm = false, ab = false, abWarmFirst = false
        var gap: Double = 0
        var side = Router.imageSide
        var quality = Router.jpegQuality
        var pad = 0
        var only: Set<String>?
        /// `--route-out`: one record per case (`RouteRecord`), for `scripts/route-eval`.
        var out: URL?
        /// What the eval leaves out or changes (`RouteVariant`).
        var variant = RouteVariant()
    }

    /// A new session like `DecisionClient.session`, with no open connection.
    private static func freshSession() -> URLSession {
        URLSession(configuration: DecisionClient.session.configuration)
    }

    @MainActor static func run(file: URL, _ o: Options) async -> Int32 {
        let (repeats, detail, model, variant) = (o.repeats, o.detail, o.model, o.variant)
        guard let data = try? Data(contentsOf: file), let spec = try? JSONDecoder().decode(File.self, from: data) else {
            print("route-check: cannot read \(file.path)")
            return 2
        }
        let env = ProcessInfo.processInfo.environment["T3NOTCH_ROUTE_KEY"].flatMap { $0.isEmpty ? nil : $0 }
        guard let key = env ?? RouteKey.read() else {
            print("route-check: no key (set T3NOTCH_ROUTE_KEY or save one in Settings)")
            return 2
        }
        var client = DecisionClient(key: key, detail: detail)
        if let model { client.model = model }
        // The rules come from the file or `--route-rules`, never from this Mac's settings, so a
        // run is the same everywhere.
        client.rules = spec.rules ?? ""
        if let path = CommandLine.arguments.firstIndex(of: "--route-rules").flatMap({ i in
            CommandLine.arguments.indices.contains(i + 1) ? CommandLine.arguments[i + 1] : nil
        }) {
            guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
                print("route-check: cannot read \(path)")
                return 2
            }
            client.rules = text
        }
        if let text = variant.instructions { client.builtIn = text }
        let now = Date()
        let world = World(spec: spec, file: file, variant: variant, rules: client.rules, now: now, pad: o.pad)
        let chats = world.chats
        let dump = variant.signals.contains("footprint") ? RouteFootprintDumpFile.load(next: file) : nil
        if variant.signals.contains("footprint") && dump == nil { print("route-check: no footprints.json for the footprint signal"); return 2 }
        var records: [RouteRecord] = []
        print("model \(client.model) at \(client.endpoint), \(chats.count) chats, through the router module"
              + (detail.map { ", detail \($0)" } ?? "")
              + ", picture \(Int(o.side)) px q\(o.quality)" + (o.cold ? ", cold" : "") + (o.warm ? ", warm-up" : "")
              + (o.gap > 0 ? ", gap \(o.gap) s" : "") + (client.rules.isEmpty ? "" : ", with the user's rules"))
        var right = 0, wrong = 0, leftAlone = 0, failed = 0
        var modelRight = 0, modelWrong = 0
        var times: [Double] = [], costs: [Double] = [], tokens: [Int] = []
        var firsts: [RouteTiming] = [], seconds: [RouteTiming] = [], jpegs: [Double] = [], warmUps: [Double] = []
        var firstTotals: [Double] = []
        var abTotals: [Bool: [Double]] = [:]
        var index = 0
        for _ in 0..<max(repeats, 1) {
            for c in spec.cases where (o.only?.contains(c.name) ?? true) && variant.runs(c.tags) {
                index += 1
                let warmThis = o.ab ? (index % 2 == 1) == o.abWarmFirst : o.warm
                if o.gap > 0 { try? await Task.sleep(for: .seconds(o.gap)) }
                if o.cold || o.ab { client.session = freshSession() }
                if warmThis {
                    let t = ContinuousClock.now
                    await client.warmUp()
                    warmUps.append((ContinuousClock.now - t).seconds)
                }
                let selection: RouteSelection, chats: [RouteChat]
                switch world.prepare(c, side: o.side, quality: o.quality) {
                case .failure(let why): print("\(c.name): \(why.text)"); failed += 1; continue
                case .success(let p):
                    (selection, chats) = (p.selection, p.chats)
                    if let t = p.jpegSeconds { jpegs.append(t) }
                }
                let started = ContinuousClock.now
                var rec = RouteRecord(name: c.name, tags: c.tags ?? [], expect: c.expect, lastOpened: c.lastOpened,
                                      chats: chats.count)
                // As the app routes: the router module's session, with the case's picture and
                // signals, and the case's time as the clock's. The answer before the note first.
                guard let session = RouterSession(RouterSetup(lastOpened: c.lastOpened, candidates: chats, projects: world.projects(c),
                                                              model: client,
                                                              rules: client.rules, clock: EvalClock(date: now))) else {
                    print("\(c.name): one chat, nothing to route"); failed += 1; continue
                }
                var signals = c.signals ?? RouteCaseSignals()
                signals.origin = Self.origin(c.chats ?? spec.chats ?? [])
                if let dump {
                    var sel = selection
                    if (c.tags ?? []).contains("src:phone") { sel.screenText = c.ocr }
                    signals.footprint = dump.hits(sel, chats: (c.chats ?? spec.chats ?? []).map { ($0.key, $0.footprint) }, at: c.at, now: now)
                }
                session.capture(RouterCapture(jpeg: selection.jpeg, app: selection.appName, window: selection.windowTitle,
                                              host: selection.host, path: selection.path, element: selection.element,
                                              screenText: selection.screenText),
                                signals: signals, evidence: variant.signals)
                await session.earlyAnswer()
                // The note as one paste with a pause before ⏎: one read of it (`RouterSession`).
                // The typing replay (`--route-replay`) types it word by word.
                let comment = c.comment?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                session.noteChanged(comment)
                await session.settle()
                let to = await session.send(note: comment).value
                var stages: [String] = []
                var final: RouteAnswer?
                for (stage, outcome) in session.stages {
                    switch outcome {
                    case .success(let a):
                        final = session.trace?.answer ?? a
                        stages.append(describe(a, stage))
                        record(a, &times, &costs, &tokens)
                        if stage == "early" {
                            firsts.append(a.timing)
                            firstTotals.append(a.seconds)
                            abTotals[warmThis, default: []].append(a.seconds)
                        } else { seconds.append(a.timing) }
                        rec.add(a, stage)
                    case .failure(let f):
                        stages.append("\(stage) failed: \(f)")
                        rec.add(f, stage)
                    }
                }
                // The answer the session landed on (the anchor, the note's, or a cue's), for `score.py`.
                if let a = session.trace?.answer { rec.add(a, "final") }
                let total = (ContinuousClock.now - started).seconds
                let landed = to ?? c.lastOpened
                let verdict: String
                if final == nil { failed += 1; verdict = "FAILED (stays)" }
                // `not:<key>`: a reported wrong route whose right chat is not known; any other chat is right.
                else if c.expect.hasPrefix("not:") ? landed != String(c.expect.dropFirst(4)) : landed == c.expect { right += 1; verdict = to == nil ? "right (stayed)" : "right (moved)" }
                else if to == nil { leftAlone += 1; verdict = "LEFT ALONE (expected \(c.expect))" }
                else { wrong += 1; verdict = "WRONG (moved to \(landed), expected \(c.expect))" }
                // The new chat's model: the option the answer kept, or the project's default.
                var modelNote = ""
                if ChatKey.isNewChat(landed), final != nil, spec.providers != nil {
                    let m = final?.model.flatMap { k in chats.first { $0.key == k }?.model }
                    let got = m.map { [$0.slug, $0.effort].compactMap { $0 }.joined(separator: "/") } ?? "default"
                    modelNote = "  model \(got)"
                    if let want = c.expectModel, landed == c.expect {
                        if want == got { modelRight += 1 } else { modelWrong += 1; modelNote += " (expected \(want))" }
                    }
                }
                print(String(format: "%-28@ %@%@  total %4.0f ms  %@", c.name as NSString, verdict, modelNote, total * 1000,
                             stages.joined(separator: "; ")))
                rec.finish(hasComment: !comment.isEmpty, destination: to, landed: final == nil ? nil : landed,
                           expect: c.expect, ms: total * 1000)
                records.append(rec)
            }
        }
        if let out = o.out { RouteRecord.write(records, to: out) }
        let sorted = times.sorted()
        let median = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
        print("---")
        print("right \(right), wrong \(wrong), left alone \(leftAlone), failed \(failed)"
              + (modelRight + modelWrong > 0 ? "; new chat model right \(modelRight), wrong \(modelWrong)" : ""))
        print(String(format: "calls %d, median %.0f ms, worst %.0f ms, best %.0f ms", sorted.count, median * 1000,
                     (sorted.last ?? 0) * 1000, (sorted.first ?? 0) * 1000))
        func ms(_ v: [Double]) -> String {
            let v = v.sorted()
            return v.isEmpty ? "-" : String(Int((v[v.count / 2] * 1000).rounded()))
        }
        print("median ms: jpeg \(ms(jpegs))" + (warmUps.isEmpty ? "" : ", warm-up \(ms(warmUps))"))
        for (name, list) in [("first calls", firsts), ("comment calls", seconds)] where !list.isEmpty {
            let reused = list.filter { $0.reused == true }.count
            let kb = list.map(\.bytesSent).reduce(0, +) / max(list.count, 1) / 1024
            var line = "  \(name) (\(list.count), \(reused) on an open connection):"
            line += " prep \(ms(list.map(\.prepare))) dns \(ms(list.compactMap(\.dns)))"
            line += " conn \(ms(list.compactMap(\.connect))) send \(ms(list.compactMap(\.send)))"
            line += " wait \(ms(list.compactMap(\.wait))) recv \(ms(list.compactMap(\.receive))), body \(kb) KB"
            print(line)
        }
        if !firstTotals.isEmpty { print("  first calls total: median \(ms(firstTotals)) ms") }
        if o.ab {
            for warm in [false, true] {
                let v = abTotals[warm] ?? []
                print("  \(warm ? "with warm-up" : "new connection"): \(v.count) first calls, median \(ms(v)) ms, "
                      + "all \(v.map { String(Int(($0 * 1000).rounded())) }.joined(separator: " "))")
            }
        }
        if !costs.isEmpty {
            print(String(format: "cost per call: mean $%.7f, max $%.7f; input tokens mean %d", costs.reduce(0, +) / Double(costs.count),
                         costs.max() ?? 0, tokens.isEmpty ? 0 : tokens.reduce(0, +) / tokens.count))
        }
        return 0
    }

    private static func record(_ a: RouteAnswer, _ times: inout [Double], _ costs: inout [Double], _ tokens: inout [Int]) {
        times.append(a.seconds)
        if let c = a.cost { costs.append(c) }
        if let t = a.inputTokens { tokens.append(t) }
    }

    private static func describe(_ a: RouteAnswer, _ stage: String) -> String {
        let top = a.ranked.prefix(3).map { String(format: "%@ %.2f", $0.key, $0.p) }.joined(separator: ", ")
        return String(format: "%@ %.0f ms [%@] (%@)", stage, a.seconds * 1000, top, a.timing.summary)
    }
}

/// The eval's clock: the case's time for the chat lines, and waits that pass at once (the note's
/// pause). The eval waits for the anchor before ⏎, so ⏎ never waits on it.
struct EvalClock: RouterClock {
    let date: Date
    func now() -> Date { date }
    func sleep(for duration: Duration) async throws {
        await Task.yield()
        try Task.checkCancellation()
    }
}

extension RouteCheck {
    struct Why: Error { let text: String }
    struct Prepared { var selection: RouteSelection; var chats: [RouteChat]; var jpegSeconds: Double? }

    /// A case file's chats and cases as the app routes them, with the eval's variant.
    struct World {
        let spec: File, file: URL, variant: RouteVariant, rules: String, now: Date
        let specChats: [Chat]
        let chats: [RouteChat]

        init(spec: File, file: URL, variant: RouteVariant, rules: String, now: Date, pad: Int = 0) {
            self.spec = spec; self.file = file; self.variant = variant; self.rules = rules; self.now = now
            var list = spec.chats ?? []
            for n in list.count..<max(pad, list.count) {
                list.append(Chat(key: "pad\(n)", title: "Older chat \(n): tidy up module \(n)",
                                 project: "misc-\(n % 4)", branch: "chore/tidy-\(n)",
                                 openedMinutesAgo: Double(2000 + n * 90), activeMinutesAgo: Double(1900 + n * 90)))
            }
            specChats = list
            chats = Self.routeChats(list, variant: variant, now: now)
        }

        static func routeChats(_ list: [Chat], variant: RouteVariant, now: Date) -> [RouteChat] {
            list.map { c in
                RouteChat(key: c.key, title: c.title, project: c.project, projectKey: c.project, branch: c.branch,
                          folder: variant.without.contains("folder") ? nil : c.folder,
                          openedAt: c.openedMinutesAgo.map { now.addingTimeInterval(-$0 * 60) },
                          activityAt: c.activeMinutesAgo.map { now.addingTimeInterval(-$0 * 60) },
                          status: c.status,
                          lastMessage: variant.without.contains("message")
                              || (variant.without.contains("settledMessage") && c.status == "settled") ? nil : c.lastMessage,
                          earlierMessages: variant.without.contains("messages") ? nil : c.messages.map { Array($0.dropFirst()) },
                          hosts: variant.with.contains("hosts") ? c.hosts : nil,
                          served: variant.with.contains("served") ? c.served : nil)
            }
        }

        /// The projects of a case: its chats' and the file's, keyed by title (`new:<title>`).
        func projectTitles(_ list: [Chat]) -> [String] {
            var titles: [String] = []
            for t in list.compactMap(\.project) + (spec.projects ?? []) where !titles.contains(t) { titles.append(t) }
            return titles
        }

        /// New chats, as the app offers them: the projects of the chats and the file's that the rules name.
        func newChats(_ list: [Chat]) -> [RouteChat] {
            let models = NewChatOptions.ruleModels(spec.providers ?? [], rules: rules)
            return NewChatOptions.make(projectTitles(list).map { ("new:" + $0, $0) }, rules: rules, models: { _ in models })
        }

        /// The projects a note can name, for `RouterIntent`.
        func projects(_ c: Case) -> [RouterProject] {
            projectTitles(c.chats ?? specChats).map { RouterProject(key: $0, title: $0) }
        }

        /// The case's selection and chats.
        func prepare(_ c: Case, side: CGFloat = Router.imageSide, quality: Double = Router.jpegQuality) -> Result<Prepared, Why> {
            // `--route-without port` sends the host as the app did before it kept the port.
            let host = variant.without.contains("port")
                ? c.host?.replacingOccurrences(of: #":\d+$"#, with: "", options: .regularExpression) : c.host
            var selection = RouteSelection(appName: c.app, windowTitle: c.window, host: host,
                                           path: variant.without.contains("path") ? nil : c.path,
                                           element: variant.without.contains("element") ? nil : c.element,
                                           screenText: variant.with.contains("ocr") ? c.ocr : nil)
            var jpegSeconds: Double?
            if let image = c.image {
                let url = URL(fileURLWithPath: image, relativeTo: file.deletingLastPathComponent())
                guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return .failure(Why(text: "cannot read \(url.path)")) }
                let t = ContinuousClock.now
                selection.jpeg = DecisionClient.jpeg(cg, side: side, quality: quality)
                jpegSeconds = (ContinuousClock.now - t).seconds
            }
            // The last opened chat was opened last: a minute ago, unless it says less.
            let chats = (c.chats.map { Self.routeChats($0, variant: variant, now: now) } ?? chats).map { chat -> RouteChat in
                var chat = chat
                guard chat.key == c.lastOpened else { return chat }
                chat.openedAt = max(chat.openedAt ?? .distantPast, now.addingTimeInterval(-60))
                return chat
            } + newChats(c.chats ?? specChats)
            return .success(Prepared(selection: selection, chats: chats, jpegSeconds: jpegSeconds))
        }
    }
}
