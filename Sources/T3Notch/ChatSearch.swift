import Foundation

/// The ⌘K search: which chats match a search text, and in which order. Local and
/// deterministic: no model call and no network on a key. The island and the eval
/// (`SearchEval.swift`, `--search-eval`) run this same code.
///
/// A chat's score is a blend of two parts:
/// - the match (`match`, 0...1): how well the text names the chat's title, its project or its
///   machine. An exact word beats the start of a word, which beats initials, a substring, a
///   typo and letters in order with gaps. A title match beats a project match.
/// - the context (`context`): recent activity (a smooth decay), the state (it waits on the user,
///   it works), the chat in view, the chats picked from this list before, and the router's
///   scores (`Context.prior`) and the user's own choices from the same place (`Context.chosen`).
///
/// The text weighs more as it gets longer (`Weights.textAt`): for "app" many titles match
/// equally well, and the context decides; for "checkout totals" the text decides. With no text
/// the order is T3's sidebar order, or with a prior the context's order.
///
/// The index (`Index`) folds and splits each title once, when the chat list changes. A key
/// costs one pass over the chats' bytes.
enum ChatSearch {
    /// One chat, as the search sees it. Saved as is in the private snapshot (`--search-snapshot`).
    struct Doc: Codable, Sendable, Equatable {
        var key: String
        var title: String
        var project: String
        /// The linked machine's name; empty for a chat on this Mac.
        var machine: String
        /// Latest activity (`Store.activityMs`), in ms since 1970.
        var activity: Double
        /// When T3 last showed the chat to the user (`lastVisitedAt`), in ms since 1970.
        var visited: Double?
        var state: State
        var section: Section
        /// The place in T3's sidebar order (`Store.sidebarThreads`); archived chats after.
        var order: Int
        /// End of a settled chat's follow-up window. Text search still finds it.
        var routeUntil: Double?
    }

    enum State: Int, Codable, Sendable {
        /// Nothing to do: no run, or done and seen.
        case none = 0
        /// The agent is done and waits for the next message.
        case idle = 1
        /// The agent works.
        case working = 2
        /// The chat waits on the user: a question, an approval, a guest, a failure.
        case needsYou = 3
    }

    enum Section: String, Codable, Sendable { case pinned, active, settled, archived }

    /// What the search knows besides the chats.
    struct Context: Sendable {
        var now: Double
        /// The chat in view (the island's focused chat).
        var current: String?
        /// Chats picked from this list before: how often, and when last (ms).
        var picks: [String: Pick] = [:]
        /// The router's scores over the candidate chats for the place in front or the pick
        /// (0...1 each). Empty when there is none.
        var prior: [String: Double] = [:]
        /// Chats the user chose by hand before for the same place (the routing memory).
        var chosen: Set<String> = []

        init(now: Double, current: String? = nil, picks: [String: Pick] = [:], prior: [String: Double] = [:],
             chosen: Set<String> = []) {
            self.now = now; self.current = current; self.picks = picks; self.prior = prior; self.chosen = chosen
        }

        var hasPrior: Bool { !prior.isEmpty || !chosen.isEmpty }
    }

    struct Pick: Codable, Sendable, Equatable {
        var count: Int
        var last: Double
    }

    /// The tuned weights. `--search-tune` finds them on the tuning split; the defaults are the
    /// shipped values.
    struct Weights: Codable, Sendable, Equatable {
        // The match, per word of the search text.
        var exact = 1.0
        var prefix = 0.8
        /// More when the word starts the title.
        var start = 0.0
        /// A prefix loses up to this share of `prefix` when it covers little of the word.
        var coverage = 0.25
        var initials = 0.7
        var substring = 0.4
        var typo = 0.5
        var gaps = 0.3
        /// A project match counts this much of a title match; a machine match `machine`.
        var project = 0.75
        var machine = 0.5
        /// The words of the text come in the title's order.
        var inOrder = 0.05
        // The context.
        /// Hours until recency is half (`τ / (τ + hours)`).
        var halfLife = 9.0
        var recency = 0.5
        var needsYou = 0.35
        var working = 0.25
        var idle = 0.1
        var settled = 0.05
        var pinned = 0.05
        var current = 0.05
        var picked = 0.2
        var prior = 0.6
        var chosen = 0.4
        /// Letters at which the prior and the chosen chat count half.
        var priorAt = 1.0
        /// Letters at which the text and the context weigh the same.
        var textAt = 3.0

        init() {}
    }

    /// A chat that matched, with the letters to show bright: character offsets in the title and
    /// in the project name.
    struct Hit: Sendable, Equatable {
        var doc: Int
        var score: Double
        var title: [Range<Int>] = []
        var project: [Range<Int>] = []
    }

    // MARK: - Folding

    /// Text folded for matching: lower case, no accents, the Norwegian letters as their plain
    /// forms (æ as ae, ø as o, å as a), split into words at spaces, punctuation, a change of case
    /// (camelCase) and between letters and digits.
    struct Field: Sendable {
        var bytes: [UInt8] = []
        /// The original character each byte comes from.
        var charOf: [Int32] = []
        /// A word starts at this byte.
        var starts: [Bool] = []
        /// A word ends before this byte (one more entry than `bytes`).
        var ends: [Bool] = [false]
        /// The first byte of each word, for initials.
        var wordStarts: [Int32] = []

        init() {}

        init(_ text: String) {
            enum Kind { case sep, lower, upper, digit, other }
            var prev = Kind.sep
            let chars = Array(text)
            bytes.reserveCapacity(chars.count)
            for (i, c) in chars.enumerated() {
                let kind: Kind
                let folded: [UInt8]
                if let a = c.asciiValue {
                    switch a {
                    case 65...90: kind = .upper; folded = [a + 32]
                    case 97...122: kind = .lower; folded = [a]
                    case 48...57: kind = .digit; folded = [a]
                    default: kind = .sep; folded = []
                    }
                } else if c.isLetter || c.isNumber {
                    kind = c.isNumber ? .digit : (c.isUppercase ? .upper : (c.isLowercase ? .lower : .other))
                    folded = Array(Field.fold(c).utf8)
                } else {
                    kind = .sep; folded = []
                }
                if kind == .sep {
                    if prev != .sep { ends[ends.count - 1] = true }
                    prev = .sep
                    continue
                }
                let next: Kind? = i + 1 < chars.count ? (chars[i + 1].isLowercase ? .lower : nil) : nil
                let boundary: Bool = switch (prev, kind) {
                case (.sep, _): true
                case (.lower, .upper), (.other, .upper): true
                case (.upper, .upper): next == .lower // "URLParser": a word at "P"
                case (.digit, .lower), (.digit, .upper), (.digit, .other): true
                case (.lower, .digit), (.upper, .digit), (.other, .digit): true
                default: false
                }
                if boundary && !bytes.isEmpty { ends[ends.count - 1] = true }
                for (j, b) in folded.enumerated() {
                    if boundary && j == 0 { wordStarts.append(Int32(bytes.count)) }
                    starts.append(boundary && j == 0)
                    bytes.append(b)
                    charOf.append(Int32(i))
                    ends.append(false)
                }
                prev = kind
            }
            if !bytes.isEmpty { ends[ends.count - 1] = true }
        }

        /// One letter folded: lower case, no accents, and the letters that do not lose their
        /// accent that way as their plain forms.
        static func fold(_ c: Character) -> String {
            let s = String(c).folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            switch s {
            case "ø": return "o"
            case "æ": return "ae"
            case "œ": return "oe"
            case "ß": return "ss"
            case "đ", "ð": return "d"
            case "ł": return "l"
            case "þ": return "th"
            default: return s
            }
        }

        /// Character ranges for byte ranges, merged.
        func characters(_ ranges: [Range<Int>]) -> [Range<Int>] {
            var out: [Range<Int>] = []
            for r in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) where !r.isEmpty && r.upperBound <= charOf.count {
                let c = Int(charOf[r.lowerBound])..<(Int(charOf[r.upperBound - 1]) + 1)
                if let last = out.last, last.upperBound >= c.lowerBound {
                    out[out.count - 1] = last.lowerBound..<max(last.upperBound, c.upperBound)
                } else { out.append(c) }
            }
            return out
        }
    }

    /// The words of a search text, folded as titles are.
    static func words(of query: String) -> [[UInt8]] {
        let f = Field(query)
        var out: [[UInt8]] = []
        var current: [UInt8] = []
        // Split only where a separator was left out: "t3notch" stays one word of the search.
        for (i, b) in f.bytes.enumerated() {
            if i > 0, f.charOf[i] > f.charOf[i - 1] + 1 { out.append(current); current = [] }
            current.append(b)
        }
        if !current.isEmpty { out.append(current) }
        return out
    }

    // MARK: - The index

    /// The chats, folded once. Build it when the list changes, not on a key. Project and machine
    /// names are kept once each (`groups`), so a search matches each name once, not once per chat.
    struct Index: Sendable {
        let docs: [Doc]
        let titles: [Field]
        let groups: [Field]
        let projectOf: [Int32]
        /// -1 for a chat on this Mac.
        let machineOf: [Int32]

        init(_ docs: [Doc], reuse old: Index? = nil) {
            self.docs = docs
            // A title folds once: the old index's fields are kept while the text is the same.
            var oldTitle: [String: Field] = [:]
            if let old { for (i, d) in old.docs.enumerated() { oldTitle[d.title] = old.titles[i] } }
            titles = docs.map { oldTitle[$0.title] ?? Field($0.title) }
            var names: [String: Int32] = [:], groups: [Field] = []
            func group(_ s: String) -> Int32 {
                if let g = names[s] { return g }
                let g = Int32(groups.count)
                names[s] = g
                groups.append(Field(s))
                return g
            }
            projectOf = docs.map { group($0.project) }
            machineOf = docs.map { $0.machine.isEmpty ? -1 : group($0.machine) }
            self.groups = groups
        }
    }

    // MARK: - Matching

    /// How one word of the search text matched one field, and where.
    struct WordMatch {
        var score = 0.0
        var range: Range<Int>?
    }

    /// The best match of a search word in a field.
    static func match(_ w: [UInt8], in f: Field, weights: Weights) -> WordMatch {
        w.withUnsafeBufferPointer { w in
            f.bytes.withUnsafeBufferPointer { b in
                f.starts.withUnsafeBufferPointer { st in
                    f.ends.withUnsafeBufferPointer { en in
                        f.wordStarts.withUnsafeBufferPointer { ws in match(w, b, st, en, ws, weights) }
                    }
                }
            }
        }
    }

    private static func match(_ w: UnsafeBufferPointer<UInt8>, _ b: UnsafeBufferPointer<UInt8>, _ st: UnsafeBufferPointer<Bool>,
                              _ en: UnsafeBufferPointer<Bool>, _ ws: UnsafeBufferPointer<Int32>, _ weights: Weights) -> WordMatch {
        let n = w.count, count = b.count
        guard n > 0, count > 0 else { return WordMatch() }
        var best = WordMatch()
        if n <= count {
            let first = w[0], last = count - n
            var i = 0
            while i <= last {
                if b[i] == first {
                    var j = 1
                    while j < n && b[i + j] == w[j] { j += 1 }
                    if j == n {
                        var s = 0.0
                        if st[i] {
                            // A whole word only when no other word starts inside: "usertest" in
                            // "User test" is the start of two words, not one word.
                            var inside = false
                            var k = 1
                            while k < n { if st[i + k] { inside = true; break }; k += 1 }
                            if en[i + n] && !inside {
                                s = weights.exact
                            } else {
                                // A prefix counts more the more of the word it covers: "app" names
                                // "App" better than "Approve".
                                var e = i + n
                                while e < count && !en[e] { e += 1 }
                                s = weights.prefix * (1 - weights.coverage * (1 - Double(n) / Double(e - i)))
                            }
                            s += i == 0 ? weights.start : 0
                        } else if n >= 3 {
                            // Inside a word: only from three letters, else nearly every title has it.
                            s = weights.substring
                        }
                        if s > best.score { best = WordMatch(score: s, range: i..<(i + n)) }
                        if s >= weights.exact { break }
                    }
                }
                i += 1
            }
        }
        if best.score >= weights.initials { return best }
        // Initials: "ncp" for "New Chat Picker".
        if n >= 2, ws.count >= n {
            var k = 0
            while k + n <= ws.count {
                var j = 0
                while j < n && b[Int(ws[k + j])] == w[j] { j += 1 }
                if j == n {
                    let s = weights.initials + (k == 0 ? weights.start : 0)
                    if s > best.score { best = WordMatch(score: s, range: nil) }
                    break
                }
                k += 1
            }
        }
        if best.score > 0 { return best }
        // A typo: one letter wrong, missing, extra or two swapped (two from eight letters), at
        // the start of a word.
        if n >= 4 && n <= 40 {
            let allowed = n >= 8 ? 2 : 1
            for start in ws {
                let s = Int(start)
                // One of the first two letters is in place, or the two are swapped.
                let c0 = b[s], c1: UInt8 = s + 1 < count ? b[s + 1] : 0
                guard c0 == w[0] || c1 == w[1] || (c0 == w[1] && c1 == w[0]) else { continue }
                for len in max(1, n - allowed)...(n + allowed) where s + len <= count {
                    // The compared part ends where a word ends, or is as long as the search word.
                    guard en[s + len] || len == n else { continue }
                    if distance(w, b, from: s, length: len, limit: allowed) <= allowed {
                        let score = weights.typo * (en[s + len] ? 1 : 0.9)
                        if score > best.score { best = WordMatch(score: score, range: s..<(s + len)) }
                    }
                }
            }
            if best.score > 0 { return best }
        }
        // Letters in order with a few gaps, from the start of a word: "chkout" for "checkout".
        if n >= 4 {
            for start in ws where b[Int(start)] == w[0] {
                var i = Int(start), j = 0
                let limit = min(count, i + 2 * n)
                while i < limit && j < n { if b[i] == w[j] { j += 1 }; i += 1 }
                if j == n {
                    let score = weights.gaps * Double(n) / Double(i - Int(start))
                    if score > best.score { best = WordMatch(score: score, range: Int(start)..<i) }
                }
            }
        }
        return best
    }

    /// Damerau-Levenshtein distance between `a` and `b[from..<from+length]`, stopped at `limit + 1`.
    static func distance(_ a: UnsafeBufferPointer<UInt8>, _ b: UnsafeBufferPointer<UInt8>, from: Int, length m: Int,
                         limit: Int) -> Int {
        let n = a.count
        if abs(n - m) > limit { return limit + 1 }
        return withUnsafeTemporaryAllocation(of: Int.self, capacity: 3 * (m + 1)) { buf in
            var prev2 = buf.baseAddress!, prev = prev2 + (m + 1), cur = prev + (m + 1)
            for j in 0...m { prev[j] = j; prev2[j] = 0 }
            for i in 1...n {
                cur[0] = i
                var rowMin = i
                for j in 1...m {
                    let cost = a[i - 1] == b[from + j - 1] ? 0 : 1
                    var v = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost)
                    if i > 1, j > 1, a[i - 1] == b[from + j - 2], a[i - 2] == b[from + j - 1] { v = min(v, prev2[j - 2] + 1) }
                    cur[j] = v
                    rowMin = min(rowMin, v)
                }
                if rowMin > limit { return limit + 1 }
                (prev2, prev, cur) = (prev, cur, prev2)
            }
            return prev[m]
        }
    }

    /// How well the search words name one chat, with the letters that matched; nil when a word
    /// matches nothing. `groups` holds each project and machine name's match per word.
    static func match(_ words: [[UInt8]], doc i: Int, in index: Index, groups: [[WordMatch]], weights: Weights) -> Hit? {
        var total = 0.0
        var titleRanges: [Range<Int>] = [], projectRanges: [Range<Int>] = []
        var lastTitleStart = -1, inOrder = true, allInTitle = true
        let project = groups[Int(index.projectOf[i])], machine = index.machineOf[i]
        for (k, w) in words.enumerated() {
            let t = match(w, in: index.titles[i], weights: weights)
            let p = project[k]
            let ts = t.score, ps = p.score * weights.project
            let ms = machine < 0 ? 0 : groups[Int(machine)][k].score * weights.machine
            let best = max(ts, ps, ms)
            guard best > 0 else { return nil }
            total += best
            if ts >= ps && ts >= ms {
                if let r = t.range { titleRanges.append(r); if r.lowerBound < lastTitleStart { inOrder = false }; lastTitleStart = r.lowerBound }
            } else {
                allInTitle = false
                if ps >= ms, let r = p.range { projectRanges.append(r) }
            }
        }
        var score = total / Double(words.count)
        if words.count > 1, allInTitle, inOrder { score += weights.inOrder }
        return Hit(doc: i, score: score, title: index.titles[i].characters(titleRanges),
                   project: index.groups[Int(index.projectOf[i])].characters(projectRanges))
    }

    // MARK: - Context

    /// What speaks for a chat besides the text: 0 and up, about 0...1.5.
    /// `memory` scales the router's prior and the hand-chosen chat: it fades as the text grows.
    static func context(_ d: Doc, _ c: Context, weights w: Weights, memory: Double = 1) -> Double {
        let latest = max(d.activity, d.visited ?? 0)
        let hours = max(0, c.now - latest) / 3_600_000
        // Half at `halfLife` hours, and a long tail, so a week-old chat still beats a month-old one.
        var s = w.recency * w.halfLife / (w.halfLife + hours)
        switch d.section {
        case .pinned: s += w.pinned
        case .active: break
        case .settled: s -= w.settled
        case .archived: s -= w.settled * 2
        }
        // The state counts only in the active list: a settled chat is done, whatever it shows.
        if d.section == .active || d.section == .pinned {
            switch d.state {
            case .needsYou: s += w.needsYou
            case .working: s += w.working
            case .idle: s += w.idle
            case .none: break
            }
        }
        if d.key == c.current { s += w.current }
        if let p = c.picks[d.key] {
            let days = max(0, c.now - p.last) / 86_400_000
            s += w.picked * min(1, log2(1 + Double(p.count)) / 4) * pow(0.5, days / 14)
        }
        if let p = c.prior[d.key] { s += memory * w.prior * p }
        if c.chosen.contains(d.key) { s += memory * w.chosen }
        return s
    }

    // MARK: - Ranking

    /// The chats for a search text, best first, up to `limit`. With no text: T3's sidebar order,
    /// or with a prior the context's order. Archived chats come only for a text, after the rest.
    static func rank(_ query: String, in index: Index, context c: Context, weights w: Weights = Weights(),
                     limit: Int = 60) -> [Hit] {
        let words = words(of: query)
        let docs = index.docs
        if words.isEmpty {
            let open = docs.indices.filter { docs[$0].section != .archived }
            guard c.hasPrior else {
                return open.sorted { docs[$0].order < docs[$1].order }.prefix(limit).map { Hit(doc: $0, score: 0) }
            }
            let suggested = open.filter { docs[$0].key == c.current || (docs[$0].routeUntil ?? .infinity) > c.now }
            let scored = suggested.map { (i: $0, s: context(docs[$0], c, weights: w)) }
            return scored.sorted { $0.s != $1.s ? $0.s > $1.s : docs[$0.i].order < docs[$1.i].order }
                .prefix(limit).map { Hit(doc: $0.i, score: $0.s) }
        }
        // Each project and machine name once per word.
        let groups = index.groups.map { g in words.map { match($0, in: g, weights: w) } }
        let letters = Double(words.reduce(0) { $0 + $1.count })
        let text = letters / (letters + max(w.textAt, 0.01))
        // The router's guess fades faster than the rest: from a few letters it only breaks ties,
        // so a wrong guess never hides the chat whose name is typed.
        let memory = w.priorAt / (w.priorAt + letters)
        var hits: [Hit] = []
        hits.reserveCapacity(64)
        for i in docs.indices {
            guard var h = match(words, doc: i, in: index, groups: groups, weights: w) else { continue }
            h.score = text * h.score + (1 - text) * context(docs[i], c, weights: w, memory: memory)
            hits.append(h)
        }
        hits.sort { a, b in
            let (da, db) = (docs[a.doc], docs[b.doc])
            if (da.section == .archived) != (db.section == .archived) { return db.section == .archived }
            if a.score != b.score { return a.score > b.score }
            return da.order < db.order
        }
        return Array(hits.prefix(limit))
    }

    /// Today's search before this ranker, for the eval's baseline: a chat matches when its title,
    /// project or machine holds the text (lower case, as typed), in T3's sidebar order, the first 60.
    static func baseline(_ query: String, in index: Index, limit: Int = 60) -> [Hit] {
        let q = query.lowercased()
        return index.docs.indices.filter { index.docs[$0].section != .archived }
            .sorted { index.docs[$0].order < index.docs[$1].order }
            .filter { i in
                let d = index.docs[i]
                return q.isEmpty || d.title.lowercased().contains(q) || d.project.lowercased().contains(q)
                    || d.machine.lowercased().contains(q)
            }
            .prefix(limit).map { Hit(doc: $0, score: 0) }
    }

    /// True when a search text names this text (a project's name, for the new-chat rows).
    static func names(_ query: String, _ text: String) -> Bool {
        let words = words(of: query), f = Field(text), w = Weights()
        return !words.isEmpty && words.allSatisfy { match($0, in: f, weights: w).score > 0 }
    }
}
