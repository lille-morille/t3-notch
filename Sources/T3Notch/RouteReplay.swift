import Foundation
@_spi(Eval) @_spi(Checks) import NotchRouter

/// The typing replay: what the card shows while a case's note is typed, word by word, and how
/// often it changes. Two steps, so the rule can be tuned without new calls:
///
/// `T3Notch --route-replay-collect <cases.json> --route-replay-answers <answers.json> [eval flags]`
/// asks the model once for each case without its note (the anchor) and once for each prefix of
/// the note (`steps`); a case with no note gets the anchor only, through the router module, and writes the answers. They hold note text:
/// keep the file in the private eval folder. A second run asks only for what is missing.
///
/// `T3Notch --route-replay <cases.json> --route-replay-answers <answers.json> [--route-replay-margin M]
/// [--route-replay-streak N] [--route-replay-weak W] [--route-replay-weak-note P] [--route-replay-weak-streak N]
/// [--route-replay-words N] [--route-replay-grid] [eval flags]` types each
/// note again with those answers and an instant clock, and prints, for each rule:
/// - `anchor right`: the route with no note;
/// - `R→W` and `W→R`: changes of the card from the right chat to a wrong one, and back;
/// - `changes`: all the card's changes per case, from the anchor on;
/// - `final right`: where ⏎ lands.
/// The rules: `raw` shows each answer (the phone today), `hold` keeps the card unless an answer
/// beats it by 0.15 (the Mac's card rule, if it read the note while typed), `mac` reads the note
/// only at ⏎ (the Mac before this change), and `stable` is `RouterSession`'s rule. Two kinds of
/// typing: `word` rests after each word (the worst case), `pause` only after a sentence's end or
/// a comma and at the end.
enum RouteReplay {
    static func runIfAsked() {
        let args = CommandLine.arguments
        func value(_ flag: String) -> String? {
            args.firstIndex(of: flag).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
        }
        let collect = value("--route-replay-collect")
        guard let path = collect ?? value("--route-replay") else { return }
        guard let answers = value("--route-replay-answers") else {
            print("route-replay: give --route-replay-answers <file>"); exit(2)
        }
        let file = URL(fileURLWithPath: path), out = URL(fileURLWithPath: answers)
        let variant = RouteVariant(args: args, value: value)
        var tuning = RouterTuning()
        if let m = value("--route-replay-margin").flatMap(Double.init) { tuning.margin = m }
        if let n = value("--route-replay-streak").flatMap(Int.init) { tuning.streak = n }
        if let w = value("--route-replay-weak").flatMap(Double.init) { tuning.weakAnchor = w }
        if let n = value("--route-replay-words").flatMap(Int.init) { tuning.minWords = n }
        if let p = value("--route-replay-weak-note").flatMap(Double.init) { tuning.weakNote = p }
        if let n = value("--route-replay-weak-streak").flatMap(Int.init) { tuning.weakStreak = n }
        let grid = args.contains("--route-replay-grid")
        // `ROUTE_REPLAY_LOG`: the session's `route` log lines (ids and counts) on stdout.
        if ProcessInfo.processInfo.environment["ROUTE_REPLAY_LOG"] != nil { Router.log = PrintLog() }
        Task { @MainActor in
            let code = collect != nil
                ? await Self.collect(file: file, out: out, variant: variant)
                : await Self.replay(file: file, answers: out, variant: variant, tuning: tuning, grid: grid)
            exit(code)
        }
        RunLoop.main.run()
    }

    // MARK: - Steps

    /// One place in the note where routing may read it: the text so far, whether the typist
    /// rests there in `pause` typing, and whether it is collected (`word` typing reads it).
    struct Step { var text: String; var pause: Bool; var read: Bool }

    /// The note's prefixes at each word's end. `word` typing reads each of the first 12 words,
    /// then every 4th, the pauses and the end, so a long note costs a few calls, not one per word.
    static func steps(_ note: String) -> [Step] {
        var ends: [String.Index] = []
        var i = note.startIndex
        while i < note.endIndex {
            while i < note.endIndex, note[i].isWhitespace { i = note.index(after: i) }
            guard i < note.endIndex else { break }
            while i < note.endIndex, !note[i].isWhitespace { i = note.index(after: i) }
            ends.append(i)
        }
        return ends.enumerated().map { k, end in
            let n = k + 1
            let text = String(note[..<end])
            let pause = n == ends.count || ",.;:!?".contains(text.last ?? " ")
            return Step(text: text, pause: pause, read: pause || n <= 12 || n % 4 == 0)
        }
    }

    static func key(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    // MARK: - Answers

    struct Answer: Codable {
        var pick: String
        var probabilities: [String: Double]
        var model: String?
        init(_ a: RouteAnswer) { pick = a.pick; probabilities = a.probabilities; model = a.model }
        var route: RouteAnswer { RouteAnswer(pick: pick, probabilities: probabilities, seconds: 0, model: model) }
    }

    struct CaseAnswers: Codable {
        var anchor: Answer?
        var notes: [String: Answer] = [:]
    }

    /// The model, from collected answers: by the note sent.
    struct ReplayModel: RouterModel {
        let answers: CaseAnswers
        func outcome(_ s: RouteSelection, chats: [RouteChat], lastOpened: String, now: Date) async
            -> Result<RouteAnswer, RouteFailure> {
            let k = RouteReplay.key(s.comment)
            if k.isEmpty { return answers.anchor.map { .success($0.route) } ?? .failure(.notAnswered) }
            return answers.notes[k].map { .success($0.route) } ?? .failure(.notAnswered)
        }
    }

    static func load(_ url: URL) -> [String: CaseAnswers] {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([String: CaseAnswers].self, from: $0) } ?? [:]
    }

    static func save(_ all: [String: CaseAnswers], to url: URL) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        guard let data = try? enc.encode(all) else { return }
        FileManager.default.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600])
    }

    /// The cases (a case with no note too: its card is the anchor, and ⏎ lands there), the file and
    /// the client, as `--route-check` reads them.
    @MainActor
    static func open(_ file: URL, variant: RouteVariant) -> (RouteCheck.World, [RouteCheck.Case])? {
        guard let data = try? Data(contentsOf: file), let spec = try? JSONDecoder().decode(RouteCheck.File.self, from: data) else {
            print("route-replay: cannot read \(file.path)"); return nil
        }
        let world = RouteCheck.World(spec: spec, file: file, variant: variant, rules: spec.rules ?? "", now: Date())
        let args = CommandLine.arguments
        let only = args.firstIndex(of: "--route-cases").flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
            .map { Set($0.split(separator: "|").map(String.init)) }
        let cases = spec.cases.filter {
            variant.runs($0.tags) && (only?.contains($0.name) ?? true)
        }
        return (world, cases)
    }

    // MARK: - Collect

    @MainActor
    static func collect(file: URL, out: URL, variant: RouteVariant) async -> Int32 {
        guard let (world, cases) = open(file, variant: variant) else { return 2 }
        let env = ProcessInfo.processInfo.environment["T3NOTCH_ROUTE_KEY"].flatMap { $0.isEmpty ? nil : $0 }
        guard let apiKey = env ?? RouteKey.read() else { print("route-replay: no key"); return 2 }
        var client = DecisionClient(key: apiKey)
        client.rules = world.rules
        if let text = variant.instructions { client.builtIn = text }
        var all = load(out)
        let calls = cases.reduce(0) { n, c in
            let have = all[c.name]
            return n + (have?.anchor == nil ? 1 : 0)
                + steps(c.comment ?? "").filter { $0.read && have?.notes[key($0.text)] == nil }.count
        }
        print("route-replay: \(cases.count) cases, \(calls) calls to make")
        var done = 0, failed = 0
        let model = client
        // Six cases at a time, each with up to four calls at once.
        let width = ProcessInfo.processInfo.environment["ROUTE_REPLAY_CASES_AT_ONCE"].flatMap(Int.init) ?? 6
        for chunk in stride(from: 0, to: cases.count, by: width).map({ Array(cases[$0..<min($0 + width, cases.count)]) }) {
            let tasks = chunk.map { c in
                let have = all[c.name] ?? CaseAnswers()
                return Task { @MainActor in await one(c, world: world, client: model, have: have) }
            }
            for t in tasks {
                let (name, answers, misses) = await t.value
                all[name] = answers
                done += 1
                failed += misses
            }
            save(all, to: out)
            print("route-replay: \(done) of \(cases.count) cases")
        }
        save(all, to: out)
        print("route-replay: done, \(failed) calls failed (run again to ask for them)"
              + (failures.isEmpty ? "" : ": " + failures.map { "\($0.value) \($0.key)" }.joined(separator: ", ")))
        return failed == 0 ? 0 : 1
    }

    @MainActor private static var failures: [String: Int] = [:]

    @MainActor
    private static func one(_ c: RouteCheck.Case, world: RouteCheck.World, client: DecisionClient, have: CaseAnswers) async
        -> (String, CaseAnswers, Int) {
        var answers = have
        guard case .success(let p) = world.prepare(c),
              let session = RouterSession(RouterSetup(lastOpened: c.lastOpened, candidates: p.chats, model: client,
                                                      rules: world.rules, clock: EvalClock(date: world.now)))
        else { return (c.name, answers, 1) }
        session.capture(capture(p.selection), signals: c.signals ?? RouteCaseSignals(), evidence: world.variant.signals)
        await session.earlyAnswer()
        if answers.anchor == nil, case .success(let a)? = session.stages.first(where: { $0.stage == "early" })?.outcome {
            answers.anchor = Answer(a)
        }
        var misses = answers.anchor == nil ? 1 : 0
        let todo = Array(Set(steps(c.comment ?? "").filter(\.read).map { key($0.text) }).filter { answers.notes[$0] == nil })
        for batch in stride(from: 0, to: todo.count, by: 4).map({ Array(todo[$0..<min($0 + 4, todo.count)]) }) {
            let tasks = batch.map { text in Task { @MainActor in (text, await session.answer(note: text)) } }
            for t in tasks {
                let (text, outcome) = await t.value
                switch outcome {
                case .success(let a)?: answers.notes[text] = Answer(a)
                case .failure(let f)?: misses += 1; failures[String(f.description.prefix(40)), default: 0] += 1
                case nil: misses += 1; failures["no selection", default: 0] += 1
                }
            }
        }
        return (c.name, answers, misses)
    }

    static func capture(_ s: RouteSelection) -> RouterCapture {
        RouterCapture(jpeg: s.jpeg, app: s.appName, window: s.windowTitle, host: s.host, path: s.path, element: s.element,
                      screenText: s.screenText)
    }

    // MARK: - Replay

    enum Typing: String, CaseIterable { case word, pause }

    /// One case under one rule: the card's places from the anchor on, and where ⏎ lands.
    struct Run {
        var shown: [String] = []
        var landed: String?
        /// For `ROUTE_REPLAY_SHOW`: the note's word count at each change.
        var at: [Int] = []
    }

    struct Tally {
        var cases = 0, anchorRight = 0, finalRight = 0, rightToWrong = 0, wrongToRight = 0, changes = 0, changed = 0
        var casesWithFlip = 0

        /// Changes count by what the card names (a suggestion's chip too); rightness by where ⏎
        /// would land. A landing at ⏎ other than the card's last place counts as a change.
        mutating func add(_ run: Run, expect: String, lastOpened: String) {
            func right(_ k: String) -> Bool { expect.hasPrefix("not:") ? k != String(expect.dropFirst(4)) : k == expect }
            func landing(_ p: String) -> String { p.hasPrefix("suggest:") ? lastOpened : p }
            cases += 1
            if let a = run.shown.first, right(landing(a)) { anchorRight += 1 }
            if let l = run.landed, right(l) { finalRight += 1 }
            var places = run.shown
            if let l = run.landed, landing(places.last ?? lastOpened) != l { places.append(l) }
            var flips = 0, n = 0
            for (a, b) in zip(places, places.dropFirst()) where a != b {
                n += 1
                if right(landing(a)), !right(landing(b)) { rightToWrong += 1; flips += 1 }
                if !right(landing(a)), right(landing(b)) { wrongToRight += 1 }
            }
            changes += n
            if n > 0 { changed += 1 }
            if flips > 0 { casesWithFlip += 1 }
        }

        func line(_ name: String) -> String {
            String(format: "%-48@ anchor right %3d  final right %3d of %3d  R→W %3d (%2d cases)  W→R %3d  changes %.2f per case (%d cases)",
                   name as NSString, anchorRight, finalRight, cases, rightToWrong, casesWithFlip, wrongToRight,
                   Double(changes) / Double(max(cases, 1)), changed)
        }
    }

    /// Where the card shows the selection going for a card state: the chat a move names, else the
    /// last opened chat. A suggestion counts as a place too, since the card names it.
    static func place(_ s: RouterState, lastOpened: String) -> String {
        switch s.kind {
        case .move: return s.target ?? lastOpened
        case .suggest: return "suggest:" + (s.target ?? "")
        case .stay: return lastOpened
        }
    }

    /// Where an answer lands.
    static func land(_ a: RouteAnswer?, lastOpened: String) -> String {
        guard let a else { return lastOpened }
        let s = RouterCheckRules.state(of: a, lastOpened: lastOpened)
        return s.kind == .move ? (s.target ?? lastOpened) : lastOpened
    }

    @MainActor
    static func replay(file: URL, answers url: URL, variant: RouteVariant, tuning: RouterTuning, grid: Bool) async -> Int32 {
        guard let (world, cases) = open(file, variant: variant) else { return 2 }
        let all = load(url)
        let ready = cases.filter { c in
            guard let a = all[c.name], a.anchor != nil else { return false }
            return steps(c.comment ?? "").filter(\.read).allSatisfy { a.notes[key($0.text)] != nil }
        }
        print("route-replay: \(ready.count) of \(cases.count) cases with all answers"
              + (variant.only.map { ", only \($0)" } ?? ""))
        func tally(_ runs: [(RouteCheck.Case, Run)]) -> Tally {
            var t = Tally()
            for (c, r) in runs { t.add(r, expect: c.expect, lastOpened: c.lastOpened) }
            return t
        }
        for typing in Typing.allCases {
            print("--- \(typing.rawValue) typing")
            for pauseAtEnd in [true, false] {
                let suffix = pauseAtEnd ? "" : ", ⏎ with no pause"
                var baselines: [String: [(RouteCheck.Case, Run)]] = [:]
                for c in ready {
                    let a = all[c.name]!
                    for (name, run) in baselineRuns(c, a, typing: typing, pauseAtEnd: pauseAtEnd) {
                        baselines[name, default: []].append((c, run))
                    }
                }
                for name in ["raw", "hold", "mac"] where pauseAtEnd || name != "mac" {
                    print(tally(baselines[name] ?? []).line(name + suffix))
                }
                var settings = [tuning]
                if grid {
                    settings = []
                    // The weak-anchor rule off (weak 0), or on with how strong and how steady the
                    // note's answer must be.
                    let weakRules = [(0.0, 0.6, 1)] + [0.6, 0.7, 0.8, 0.9].flatMap { p in [1, 2].map { (0.6, p, $0) } }
                    for words in [3, 4, 6] {
                        for (weak, note, steady) in weakRules {
                            for streak in [1, 2, 3] {
                                for margin in [0.25, 0.35, 0.5, 2] {
                                    var t = tuning
                                    t.margin = margin; t.streak = streak; t.weakAnchor = weak; t.minWords = words
                                    t.weakNote = note; t.weakStreak = steady
                                    settings.append(t)
                                }
                            }
                        }
                    }
                }
                for t in settings {
                    var runs: [(RouteCheck.Case, Run)] = []
                    for c in ready {
                        if let r = await stableRun(c, all[c.name]!, world: world, tuning: t, typing: typing, pauseAtEnd: pauseAtEnd) {
                            runs.append((c, r))
                        }
                    }
                    if ProcessInfo.processInfo.environment["ROUTE_REPLAY_SHOW"] != nil {
                        for (c, r) in runs {
                            var one = Tally()
                            one.add(r, expect: c.expect, lastOpened: c.lastOpened)
                            guard one.rightToWrong + one.wrongToRight > 0 else { continue }
                            print("  \(c.name): \(one.rightToWrong > 0 ? "R→W" : "W→R") at \(r.at.map(String.init).joined(separator: ","))")
                        }
                    }
                    var name = String(format: "stable m%.2f s%d w%.1f n%d", t.margin, t.streak, t.weakAnchor, t.minWords)
                    if t.weakAnchor > 0 { name += String(format: " wp%.1f ws%d", t.weakNote, t.weakStreak) }
                    name += suffix
                    print(tally(runs).line(name))
                }
            }
        }
        return 0
    }

    /// The rules before this change, from the same answers.
    static func baselineRuns(_ c: RouteCheck.Case, _ a: CaseAnswers, typing: Typing, pauseAtEnd: Bool) -> [String: Run] {
        let last = c.lastOpened
        guard let anchor = a.anchor?.route else { return [:] }
        let all = steps(c.comment ?? "")
        let read = all.enumerated().filter { i, s in
            let isLast = i == all.count - 1
            if isLast && !pauseAtEnd { return false }
            return typing == .word ? s.read : s.pause
        }.compactMap { a.notes[key($0.element.text)]?.route }
        func state(_ x: RouteAnswer) -> String { place(RouterCheckRules.state(of: x, lastOpened: last), lastOpened: last) }
        var raw = Run(shown: [state(anchor)])
        var hold = Run(shown: [state(anchor)])
        var held = anchor
        for x in read {
            raw.shown.append(state(x))
            held = RouterCheckRules.hold(held, x, lastOpened: last)
            hold.shown.append(state(held))
        }
        raw.landed = land(read.last ?? anchor, lastOpened: last)
        hold.landed = land(held, lastOpened: last)
        // The Mac before: the card shows the anchor; at ⏎ a note asks once more when the anchor
        // was not sure, and the selection lands where that answer, held, says.
        var mac = Run(shown: [state(anchor)])
        var atEnter = anchor
        if (anchor.probabilities[anchor.pick] ?? 0) < RouterCheckRules.sureAt, let full = a.notes[key(c.comment ?? "")]?.route {
            atEnter = RouterCheckRules.hold(anchor, full, lastOpened: last)
        }
        mac.landed = land(atEnter, lastOpened: last)
        return ["raw": raw, "hold": hold, "mac": mac]
    }

    /// `RouterSession` types the note with the collected answers.
    @MainActor
    static func stableRun(_ c: RouteCheck.Case, _ a: CaseAnswers, world: RouteCheck.World, tuning: RouterTuning, typing: Typing,
                          pauseAtEnd: Bool) async -> Run? {
        guard case .success(let p) = world.prepare(c),
              let session = RouterSession(RouterSetup(lastOpened: c.lastOpened, candidates: p.chats, projects: world.projects(c),
                                                      model: ReplayModel(answers: a), rules: world.rules,
                                                      clock: EvalClock(date: world.now)))
        else { return nil }
        session.tuning = tuning
        var run = Run()
        let last = c.lastOpened
        var words = 0
        session.onState = { s in
            let next = place(s, lastOpened: last)
            if run.shown.last != next { run.shown.append(next); run.at.append(words) }
        }
        session.capture(capture(p.selection), signals: c.signals ?? RouteCaseSignals(), evidence: world.variant.signals)
        await session.earlyAnswer()
        if run.shown.isEmpty { run.shown = [place(session.state, lastOpened: last)] }
        let all = steps(c.comment ?? "")
        for (i, s) in all.enumerated() {
            words = i + 1
            let isLast = i == all.count - 1
            // The space after each word, where a cue counts; the last word has none.
            session.noteChanged(isLast ? s.text : s.text + " ")
            let rests = typing == .word ? s.read : s.pause
            if rests && (!isLast || pauseAtEnd) { await session.settle() }
        }
        let to = await session.send(note: c.comment ?? "").value
        run.landed = to ?? last
        return run
    }
}

struct PrintLog: RouterLog {
    func note(_ line: String) { print("    log: " + line) }
}
