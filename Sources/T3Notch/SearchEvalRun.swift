import Foundation

/// One run of `--search-eval` or `--search-tune` (see `SearchEval`). Plain code, no actor: it
/// reads files and ranks, with no app around it.
///
/// Flags:
/// - `--search-cases <folder>`: the made-up cases (default `scripts/search-eval`).
/// - `--search-private <folder>`: the snapshot and private cases (default `SearchEval.folder`).
/// - `--search-routes <folder>`: the route-eval cases and results to make context cases from
///   (default `~/.local/share/t3-notch/route-eval`), read-only.
/// - `--search-weights <file>`: weights to score in place of the shipped ones.
/// - `--search-misses`: prints each private or made-up case the ranker misses (titles too; for
///   the terminal only).
struct SearchEvalRun {
    let args: [String]

    func value(_ flag: String) -> String? {
        args.firstIndex(of: flag).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
    }

    // MARK: - Case files

    /// A made-up chat: times as minutes ago.
    struct SynthChat: Codable {
        var key: String
        var title: String
        var project: String
        var machine: String?
        var ago: Double
        var visitedAgo: Double?
        var state: String?
        var section: String?
    }

    struct TextCase: Codable {
        var query: String
        var want: [String]
        var `class`: String
        var current: String?
    }

    struct TextFile: Codable {
        var chats: [SynthChat]?
        var current: String?
        var cases: [TextCase]
    }

    struct ContextCase: Codable {
        var name: String
        var target: String
        var current: String?
        var prior: [String: Double]
        var chosen: [String]?
        /// The word typed; else the rarest word of the target's title.
        var word: String?
        /// The chats of this case; else the file's.
        var chats: [SynthChat]?
    }

    struct ContextFile: Codable {
        var chats: [SynthChat]?
        var cases: [ContextCase]
    }

    /// A text case ready to rank.
    struct Text {
        var id: String
        var set: String
        var query: String
        var want: Set<String>
        var cls: String
        var index: ChatSearch.Index
        var context: ChatSearch.Context
    }

    /// A context case ready to rank.
    struct Ctx {
        var id: String
        var set: String
        var target: String
        var word: String
        var index: ChatSearch.Index
        var context: ChatSearch.Context
        /// For the harm case: a wrong chat the prior points to.
        var wrong: String?
        /// The first three letters of the word name the target better than any other title.
        var distinct = false
    }

    static func docs(_ chats: [SynthChat], now: Double) -> [ChatSearch.Doc] {
        func section(_ c: SynthChat) -> ChatSearch.Section { ChatSearch.Section(rawValue: c.section ?? "active") ?? .active }
        func state(_ s: String?) -> ChatSearch.State {
            switch (s ?? "").lowercased() {
            case "needsyou", "input", "approval", "failed": .needsYou
            case "working": .working
            case "idle", "waiting": .idle
            default: .none
            }
        }
        // T3's sidebar order: pinned, active, settled, each newest first; archived after.
        let rank: [ChatSearch.Section: Int] = [.pinned: 0, .active: 1, .settled: 2, .archived: 3]
        let sorted = chats.sorted { a, b in
            let (ra, rb) = (rank[section(a)]!, rank[section(b)]!)
            return ra != rb ? ra < rb : a.ago < b.ago
        }
        return sorted.enumerated().map { i, c in
            ChatSearch.Doc(key: c.key, title: c.title, project: c.project, machine: c.machine ?? "",
                           activity: now - c.ago * 60_000, visited: c.visitedAgo.map { now - $0 * 60_000 },
                           state: state(c.state), section: section(c), order: i)
        }
    }

    /// The split of a case: about 60 % for tuning, the rest held out. By a hash of its id, so a
    /// case keeps its split.
    static func tuning(_ id: String) -> Bool {
        var h: UInt64 = 1469598103934665603
        for b in id.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        return h % 10 < 6
    }

    // MARK: - Loading

    func loadText() -> [Text] {
        var out: [Text] = []
        let now = 1_800_000_000_000.0
        let synthDir = URL(fileURLWithPath: value("--search-cases") ?? "scripts/search-eval")
        if let data = try? Data(contentsOf: synthDir.appendingPathComponent("cases.json")) {
            do {
                let f = try JSONDecoder().decode(TextFile.self, from: data)
                let index = ChatSearch.Index(Self.docs(f.chats ?? [], now: now))
                for (i, c) in f.cases.enumerated() {
                    out.append(Text(id: "synthetic-\(i)-\(c.query)", set: "made-up", query: c.query, want: Set(c.want), cls: c.class,
                                    index: index, context: ChatSearch.Context(now: now, current: c.current ?? f.current)))
                }
            } catch { SearchEval.say("made-up cases: \(error)") }
        } else { SearchEval.say("no made-up cases in \(synthDir.path)") }
        let priv = URL(fileURLWithPath: value("--search-private") ?? SearchEval.folder.path)
        if let snapData = try? Data(contentsOf: priv.appendingPathComponent("snapshot.json")),
           let snap = try? JSONDecoder().decode(SearchEval.Snapshot.self, from: snapData),
           let data = try? Data(contentsOf: priv.appendingPathComponent("cases.json")) {
            do {
                let f = try JSONDecoder().decode(TextFile.self, from: data)
                let index = ChatSearch.Index(snap.docs)
                let keys = Set(snap.docs.map(\.key))
                for (i, c) in f.cases.enumerated() {
                    let missing = c.want.filter { !keys.contains($0) }
                    if !missing.isEmpty { SearchEval.say("private case \(i) wants a chat the snapshot lacks"); continue }
                    out.append(Text(id: "private-\(i)-\(c.query)", set: "private", query: c.query, want: Set(c.want), cls: c.class,
                                    index: index, context: ChatSearch.Context(now: snap.savedAt, current: c.current ?? f.current ?? snap.current)))
                }
            } catch { SearchEval.say("private cases: \(error)") }
        } else { SearchEval.say("no private snapshot or cases in \(priv.path)") }
        return out
    }

    func loadContext() -> [Ctx] {
        var out: [Ctx] = []
        let now = 1_800_000_000_000.0
        let synthDir = URL(fileURLWithPath: value("--search-cases") ?? "scripts/search-eval")
        if let data = try? Data(contentsOf: synthDir.appendingPathComponent("context.json")) {
            do {
                let f = try JSONDecoder().decode(ContextFile.self, from: data)
                for c in f.cases {
                    let docs = Self.docs(c.chats ?? f.chats ?? [], now: now)
                    out.append(make(id: "made-up-\(c.name)", set: "made-up", docs: docs, target: c.target, word: c.word,
                                    context: ChatSearch.Context(now: now, current: c.current, prior: c.prior, chosen: Set(c.chosen ?? []))))
                }
            } catch { SearchEval.say("made-up context cases: \(error)") }
        }
        out += loadRouteCases()
        return out.compactMap { $0 }
    }

    private func make(id: String, set: String, docs: [ChatSearch.Doc], target: String, word: String?,
                      context: ChatSearch.Context) -> Ctx {
        let index = ChatSearch.Index(docs)
        let w = word ?? Self.rarestWord(of: target, in: docs)
        // The harm case's wrong chat: one the typed letters also match, but less well than the
        // target (a substring, a typo), else one that matches two letters, else one, else the
        // newest other chat. The prior then pulls a chat the user sees as he types.
        let others = docs.filter { $0.key != target }
        let (w1, w2, w3) = (String(w.prefix(1)), String(w.prefix(2)), String(w.prefix(3)))
        let own = docs.first { $0.key == target }.map { Self.textScore(w3, $0.title) } ?? 0
        func newest(_ list: [ChatSearch.Doc]) -> String? { list.max { $0.activity < $1.activity }?.key }
        let wrong = newest(others.filter { let s = Self.textScore(w3, $0.title); return s > 0 && s < own })
            ?? newest(others.filter { Self.textScore(w2, $0.title) > 0 && Self.textScore(w3, $0.title) == 0 })
            ?? newest(others.filter { Self.textScore(w1, $0.title) > 0 && Self.textScore(w3, $0.title) == 0 })
            ?? newest(others)
        let distinct = others.allSatisfy { Self.textScore(w3, $0.title) < own }
        return Ctx(id: id, set: set, target: target, word: w, index: index, context: context, wrong: wrong, distinct: distinct)
    }

    /// How well a text names a title on its own: the weakest word's match.
    static func textScore(_ q: String, _ title: String) -> Double {
        let words = ChatSearch.words(of: q), f = ChatSearch.Field(title), w = ChatSearch.Weights()
        return words.isEmpty ? 0 : words.map { ChatSearch.match($0, in: f, weights: w).score }.min() ?? 0
    }

    /// The word of the target's title the user would type: the one whose first three letters
    /// start a word in the fewest other titles, from three letters.
    static func rarestWord(of target: String, in docs: [ChatSearch.Doc]) -> String {
        guard let t = docs.first(where: { $0.key == target }) else { return "" }
        let words = t.title.split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count >= 3 }
        guard !words.isEmpty else { return t.title }
        func shared(_ w: String) -> Int {
            let p = String(w.prefix(3))
            return docs.filter { $0.key != target && ChatSearch.names(p, $0.title) }.count
        }
        return words.min { shared($0) < shared($1) } ?? words[0]
    }

    /// Context cases from the private route-eval cases: the case's chats, the chat it should go
    /// to, the last opened chat as the chat in view, the router's real scores from a stored run
    /// (`results/*-main-real.json`, the early answer's top five), and the routing memory's last
    /// pick from the place.
    private func loadRouteCases() -> [Ctx] {
        let dir = URL(fileURLWithPath: value("--search-routes")
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/t3-notch/route-eval").path)
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("cases.json")),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cases = root["cases"] as? [[String: Any]] else { SearchEval.say("no route-eval cases in \(dir.path)"); return [] }
        let resultsDir = dir.appendingPathComponent("results")
        let results = (try? FileManager.default.contentsOfDirectory(atPath: resultsDir.path)) ?? []
        let file = value("--search-route-results") ?? results.filter { $0.hasSuffix("-main-real.json") }.sorted().last
        var priors: [String: [String: Double]] = [:]
        if let file, let d = try? Data(contentsOf: resultsDir.appendingPathComponent(file)),
           let list = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] {
            for r in list {
                guard let name = r["name"] as? String, let stages = r["stages"] as? [[String: Any]],
                      let top = stages.first?["top"] as? [[Any]] else { continue }
                var p: [String: Double] = [:]
                for e in top where e.count == 2 {
                    if let k = e[0] as? String, let v = (e[1] as? String).flatMap(Double.init) ?? (e[1] as? Double) { p[k] = v }
                }
                // As the island has it: the router's prior (`RouterPrior.scores`), then the chat
                // list's part of it (`SearchPrior.chatScores`).
                priors[name] = SearchPrior.chatScores(RouterPrior.scores(p))
            }
        }
        SearchEval.say("route-eval: \(cases.count) cases, router scores for \(priors.count) (\(file ?? "no results file"))")
        let now = 1_800_000_000_000.0
        var out: [Ctx] = []
        for c in cases {
            guard let name = c["name"] as? String, let expect = c["expect"] as? String,
                  let chats = c["chats"] as? [[String: Any]], chats.contains(where: { $0["key"] as? String == expect }) else { continue }
            let synth = chats.map { ch -> SynthChat in
                let status = ch["status"] as? String
                return SynthChat(key: ch["key"] as? String ?? "", title: ch["title"] as? String ?? "", project: ch["project"] as? String ?? "",
                                 machine: nil, ago: ch["activeMinutesAgo"] as? Double ?? 100_000, visitedAgo: ch["openedMinutesAgo"] as? Double,
                                 state: status == "Working" ? "working" : nil, section: status == "settled" ? "settled" : "active")
            }
            let signals = c["signals"] as? [String: Any]
            let chosen = ["lastPick", "corrected"].compactMap { (signals?[$0] as? [String: Any])?["chats"] as? [String] }.flatMap { $0 }
            out.append(make(id: "route-\(name)", set: "route", docs: Self.docs(synth, now: now), target: expect, word: nil,
                            context: ChatSearch.Context(now: now, current: c["lastOpened"] as? String, prior: priors[name] ?? [:],
                                                        chosen: Set(chosen))))
        }
        return out
    }

    // MARK: - Scoring

    enum Ranker { case before, after }

    func ranked(_ query: String, _ index: ChatSearch.Index, _ c: ChatSearch.Context, _ r: Ranker,
                _ w: ChatSearch.Weights) -> [String] {
        let hits = r == .before ? ChatSearch.baseline(query, in: index) : ChatSearch.rank(query, in: index, context: c, weights: w)
        return hits.map { index.docs[$0.doc].key }
    }

    struct Score {
        var n = 0, top1 = 0, top3 = 0
        var rr = 0.0
        mutating func add(_ list: [String], _ want: Set<String>) {
            n += 1
            let rank = list.firstIndex(where: want.contains)
            if rank == 0 { top1 += 1 }
            if let r = rank, r < 3 { top3 += 1 }
            if let r = rank { rr += 1 / Double(r + 1) }
        }
        var line: String {
            guard n > 0 else { return "   -" }
            return String(format: "%4d  %5.1f %%  %5.1f %%  %.3f", n, 100 * Double(top1) / Double(n), 100 * Double(top3) / Double(n), rr / Double(n))
        }
        var value: Double { n == 0 ? 0 : (Double(top1) + Double(top3) + rr) / (3 * Double(n)) }
    }

    /// Rows that keep their place between a search and the same search with one more letter.
    func moved(_ a: [String], _ b: [String]) -> Int {
        let top = Array(a.prefix(10)), next = Array(b.prefix(10))
        return top.enumerated().filter { i, k in next.firstIndex(of: k).map { $0 != i } ?? false }.count
    }

    struct ContextScore {
        var byLength = [Score](repeating: Score(), count: 4)
        var keys = [Int](repeating: 0, count: 5)
        var harmPass = 0, harmN = 0, distinctPass = 0, distinctN = 0
        var meanKeys: Double {
            let n = keys.reduce(0, +)
            return n == 0 ? 0 : Double(keys.enumerated().reduce(0) { $0 + $1.offset * $1.element }) / Double(n)
        }
    }

    func scoreContext(_ cases: [Ctx], _ r: Ranker, prior: Bool, _ w: ChatSearch.Weights) -> ContextScore {
        var s = ContextScore()
        for c in cases {
            var ctx = c.context
            if !prior { ctx.prior = [:]; ctx.chosen = [] }
            var first: Int?
            for n in 0...3 {
                let q = String(c.word.prefix(n))
                let list = ranked(q, c.index, ctx, r, w)
                s.byLength[n].add(list, [c.target])
                if first == nil, list.first == c.target { first = n }
            }
            s.keys[first ?? 4] += 1
            // The harm case: the prior points to a wrong chat; the right one must be row 1
            // within three letters of its name.
            if prior, let wrong = c.wrong {
                var bad = c.context
                bad.prior = [wrong: 0.9, c.target: 0.02]
                bad.chosen = [wrong]
                let pass = (1...3).contains { ranked(String(c.word.prefix($0)), c.index, bad, r, w).first == c.target }
                s.harmN += 1
                if pass { s.harmPass += 1 }
                if c.distinct { s.distinctN += 1; if pass { s.distinctPass += 1 } }
            }
        }
        return s
    }

    // MARK: - The run

    func run() -> Bool {
        var weights = ChatSearch.Weights()
        if let f = value("--search-weights") {
            guard let d = try? Data(contentsOf: URL(fileURLWithPath: f)), let w = try? JSONDecoder().decode(ChatSearch.Weights.self, from: d)
            else { SearchEval.say("cannot read weights \(f)"); return false }
            weights = w
        }
        let text = loadText()
        let ctx = loadContext()
        guard !text.isEmpty else { SearchEval.say("no cases"); return false }
        if args.contains("--search-tune") { weights = tune(text: text.filter { Self.tuning($0.id) }, ctx: ctx.filter { Self.tuning($0.id) }, from: weights) }
        report(text: text, ctx: ctx, weights: weights)
        timing(text: text, weights: weights)
        return true
    }

    private func report(text: [Text], ctx: [Ctx], weights w: ChatSearch.Weights) {
        func say(_ s: String) { SearchEval.say(s) }
        say("text cases: \(text.count) (\(text.filter { Self.tuning($0.id) }.count) tuning)")
        say("set       split     ranker      n   top-1    top-3    MRR")
        for set in ["made-up", "private"] {
            for (split, keep) in [("tuning", true), ("held-out", false)] {
                let cases = text.filter { $0.set == set && Self.tuning($0.id) == keep }
                for r in [Ranker.before, .after] {
                    var s = Score()
                    for c in cases { s.add(ranked(c.query, c.index, c.context, r, w), c.want) }
                    say("\(set.padding(toLength: 9, withPad: " ", startingAt: 0)) \(split.padding(toLength: 9, withPad: " ", startingAt: 0)) \(r == .before ? "before" : "after ")  \(s.line)")
                }
            }
        }
        say("by class (all text cases): before | after")
        for cls in Set(text.map(\.cls)).sorted() {
            var b = Score(), a = Score()
            for c in text where c.cls == cls {
                b.add(ranked(c.query, c.index, c.context, .before, w), c.want)
                a.add(ranked(c.query, c.index, c.context, .after, w), c.want)
            }
            say("  \(cls.padding(toLength: 12, withPad: " ", startingAt: 0)) \(b.line) | \(a.line)")
        }
        // Stability: rows of the top 10 that change place when one more letter is typed.
        for r in [Ranker.before, .after] {
            var moves = 0, steps = 0
            for c in text where c.query.count >= 2 {
                let chars = Array(c.query)
                for n in 1..<chars.count where chars[n] != " " {
                    let a = ranked(String(chars[..<n]), c.index, c.context, r, w)
                    let b = ranked(String(chars[...n]), c.index, c.context, r, w)
                    moves += moved(a, b); steps += 1
                }
            }
            say(String(format: "stability %@: %.2f rows of the top 10 change place per letter (%d letters)", r == .before ? "before" : "after ", Double(moves) / Double(max(steps, 1)), steps))
        }
        if args.contains("--search-misses") {
            for c in text {
                let list = ranked(c.query, c.index, c.context, .after, w)
                guard list.first.map({ !c.want.contains($0) }) ?? true else { continue }
                let title = { (k: String) in c.index.docs.first { $0.key == k }.map { "\($0.title) [\($0.project)]" } ?? k }
                let rank = list.firstIndex(where: c.want.contains).map { "\($0 + 1)" } ?? "-"
                say("miss \(c.set) \(c.cls) \"\(c.query)\": want \(c.want.map(title).joined(separator: " / ")) at \(rank); top \(list.prefix(3).map(title).joined(separator: " | "))")
            }
        }
        if args.contains("--search-misses") {
            for c in ctx {
                let q = String(c.word.prefix(3))
                let list = ranked(q, c.index, c.context, .after, w)
                guard list.first != c.target else { continue }
                let title = { (k: String) in c.index.docs.first { $0.key == k }.map { "\($0.title) [\($0.project)]" } ?? k }
                say("context miss \(c.id) \"\(q)\": want \(title(c.target)); top \(list.prefix(3).map(title).joined(separator: " | "))")
            }
            for c in ctx where c.distinct {
                guard let wrong = c.wrong else { continue }
                var bad = c.context
                bad.prior = [wrong: 0.9, c.target: 0.02]
                bad.chosen = [wrong]
                let q = String(c.word.prefix(3))
                let list = ranked(q, c.index, bad, .after, w)
                guard list.first != c.target else { continue }
                let title = { (k: String) in c.index.docs.first { $0.key == k }.map { "\($0.title) [\($0.project)]" } ?? k }
                say("harm miss \(c.id) \"\(q)\": want \(title(c.target)); wrong \(title(wrong)); top \(list.prefix(3).map(title).joined(separator: " | "))")
            }
        }
        guard !ctx.isEmpty else { return }
        say("context cases: \(ctx.count) (\(ctx.filter { Self.tuning($0.id) }.count) tuning); each: no text, then 1, 2 and 3 letters of a word of the right chat")
        say("set       split     ranker        len   n   top-1    top-3    MRR      | keys to row 1: 0 1 2 3 >3, mean; harm")
        for set in Array(Set(ctx.map(\.set))).sorted() {
            for (split, keep) in [("tuning", true), ("held-out", false)] {
                let cases = ctx.filter { $0.set == set && Self.tuning($0.id) == keep }
                guard !cases.isEmpty else { continue }
                for (name, r, prior) in [("before", Ranker.before, false), ("no prior", .after, false), ("prior", .after, true)] {
                    let s = scoreContext(cases, r, prior: prior, w)
                    for n in 0...3 {
                        var line = "\(set.padding(toLength: 9, withPad: " ", startingAt: 0)) \(split.padding(toLength: 9, withPad: " ", startingAt: 0)) \(name.padding(toLength: 9, withPad: " ", startingAt: 0))  \(n)  \(s.byLength[n].line)"
                        if n == 3 {
                            line += String(format: " | %@, %.2f", s.keys.map(String.init).joined(separator: " "), s.meanKeys)
                            if prior { line += "; harm \(s.harmPass)/\(s.harmN), distinct \(s.distinctPass)/\(s.distinctN)" }
                        }
                        say(line)
                    }
                }
            }
        }
    }

    // MARK: - Timing

    private func timing(text: [Text], weights w: ChatSearch.Weights) {
        // The largest list: the private snapshot, and a made-up list of 3,000 chats.
        var lists: [(String, ChatSearch.Index, ChatSearch.Context, [String])] = []
        if let p = text.first(where: { $0.set == "private" }) {
            lists.append(("private snapshot", p.index, p.context, text.filter { $0.set == "private" }.map(\.query)))
        }
        if let m = text.first(where: { $0.set == "made-up" }) {
            var docs: [ChatSearch.Doc] = []
            let base = m.index.docs
            for i in 0..<3000 {
                var d = base[i % base.count]
                d.key = "big-\(i)"; d.title += " \(i)"; d.order = i
                d.activity -= Double(i) * 600_000
                docs.append(d)
            }
            let started = ContinuousClock.now
            let index = ChatSearch.Index(docs)
            let build = (ContinuousClock.now - started).seconds * 1000
            SearchEval.say(String(format: "index of 3000 made-up chats built in %.1f ms", build))
            lists.append(("3000 made-up chats", index, m.context, text.filter { $0.set == "made-up" }.map(\.query)))
        }
        for (name, index, c, queries) in lists {
            var times: [Double] = []
            for q in queries {
                // Each prefix too: the list ranks on every key.
                for n in 1...max(q.count, 1) {
                    let s = String(q.prefix(n))
                    for _ in 0..<5 {
                        let t = ContinuousClock.now
                        _ = ChatSearch.rank(s, in: index, context: c, weights: w)
                        times.append((ContinuousClock.now - t).seconds * 1000)
                    }
                }
            }
            times.sort()
            guard !times.isEmpty else { continue }
            let p = { (f: Double) in times[min(times.count - 1, Int(Double(times.count) * f))] }
            SearchEval.say(String(format: "time per key on %@ (%d chats): p50 %.2f ms, p95 %.2f ms, max %.2f ms (%d runs)",
                                  name, index.docs.count, p(0.5), p(0.95), times.last!, times.count))
        }
    }

    // MARK: - Tuning

    /// Coordinate search over the weights on the tuning split: each weight in turn times a few
    /// factors, kept when the objective rises. The objective: the text cases' top-1, top-3 and
    /// MRR, the context cases' mean keys to row 1, and every harm case passing.
    private func tune(text: [Text], ctx: [Ctx], from start: ChatSearch.Weights) -> ChatSearch.Weights {
        func objective(_ w: ChatSearch.Weights) -> Double {
            var s = Score()
            for c in text { s.add(ranked(c.query, c.index, c.context, .after, w), c.want) }
            let c = scoreContext(ctx, .after, prior: true, w)
            let harm = c.distinctN == 0 ? 1 : Double(c.distinctPass) / Double(c.distinctN)
            return s.value + 0.25 * (1 - c.meanKeys / 4) + (harm < 1 ? (harm - 1) * 2 : 0)
        }
        // Each weight with the range it may take: the cases are few, so the bounds keep the
        // rules that the cases do not test (the state counts, the text takes over as it grows).
        let paths: [(WritableKeyPath<ChatSearch.Weights, Double>, ClosedRange<Double>)] = [
            (\.prefix, 0.5...0.95), (\.start, 0...0.1), (\.coverage, 0...0.5), (\.initials, 0.4...0.9),
            (\.substring, 0.2...0.6), (\.typo, 0.3...0.7), (\.gaps, 0.1...0.5), (\.project, 0.5...0.95),
            (\.machine, 0.3...0.8), (\.inOrder, 0...0.1), (\.halfLife, 6...72), (\.recency, 0.25...1),
            (\.needsYou, 0.15...0.6), (\.working, 0.1...0.5), (\.idle, 0...0.2), (\.settled, 0...0.2),
            (\.pinned, 0...0.2), (\.current, 0...0.3), (\.picked, 0...0.4), (\.prior, 0.2...1.2),
            (\.chosen, 0.1...0.8), (\.priorAt, 0.25...4), (\.textAt, 1...6),
        ]
        var best = start, bestValue = objective(start)
        SearchEval.say(String(format: "tune: start %.4f", bestValue))
        for round in 1...3 {
            var changed = false
            for (p, range) in paths {
                for f in [0.0, 0.5, 0.75, 1.33, 2.0] {
                    var w = best
                    let v0 = best[keyPath: p] == 0 ? (f == 0 ? 0 : 0.1 * f) : best[keyPath: p] * f
                    w[keyPath: p] = min(max(v0, range.lowerBound), range.upperBound)
                    if w[keyPath: p] == best[keyPath: p] { continue }
                    let v = objective(w)
                    if v > bestValue + 1e-6 { best = w; bestValue = v; changed = true }
                }
            }
            SearchEval.say(String(format: "tune: round %d %.4f", round, bestValue))
            if !changed { break }
        }
        if let d = try? JSONEncoder.sorted.encode(best), let s = String(data: d, encoding: .utf8) { SearchEval.say("tuned weights:\n" + s) }
        return best
    }
}
