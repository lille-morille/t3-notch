import Foundation

/// Content origin: which chat wrote the selected text. An agent often writes a draft, a summary or
/// a list in its chat, and the user then sees that text in another app (a mail or chat composer,
/// a dashboard that another chat built). The chat that built the app owns the page, but the chat
/// that wrote the text is where a note on it belongs.
///
/// The selected text is matched against each candidate chat's recent messages (`RouteMessages`,
/// read in the background at the select start, never on a key), two ways:
/// - runs of `runWords` words in a row: a chat that wrote the text shares many of them with it,
///   a chat on the same topic shares single words. One chat with `runStrong` runs and `runLead`
///   times the next chat's is strong evidence, before the app's owner
///   (`RouteCaseSignals.localGuess`);
/// - distinctive tokens (issue and pull request numbers, identifiers, paths, addresses, long
///   words), each counted `1 / chats that hold it`: one chat that holds clearly more of them gives
///   the model an evidence line (medium), not a guess. Off by default: on the eval, tokens alone
///   named chats on the same topic as often as the writer, and the line added wrong moves on the
///   tune half (scripts/route-eval/README.md, *Content origin*).
/// A chat id in the selected text names its chat: hard evidence.
///
/// The text stays on this device: the model gets counts only (`RouteEvidence.origin`). The eval
/// reads the same tokens and runs (`origin_tokens` and `origin_runs` in
/// scripts/route-eval/generate.py).
public enum RouteOrigin {
    public struct Hit: Codable, Sendable, Equatable {
        public enum Level: Int, Codable, Sendable, Comparable {
            case weak = 1, medium = 2, strong = 3, hard = 4
            public static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }
        }
        public var level: Level
        /// The selected text's tokens this chat's messages hold, and how many of its tokens any
        /// candidate holds.
        public var count: Int
        public var of: Int
        /// The sum of `1 / chats that hold it` over the tokens this chat holds.
        public var score: Double
        /// The selected text's word runs this chat's messages share.
        public var runs: Int
        public init(level: Level, count: Int, of: Int, score: Double, runs: Int = 0) {
            self.level = level; self.count = count; self.of = of; self.score = score; self.runs = runs
        }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            level = try c.decode(Level.self, forKey: .level)
            count = try c.decodeIfPresent(Int.self, forKey: .count) ?? 0
            of = try c.decodeIfPresent(Int.self, forKey: .of) ?? 0
            score = try c.decodeIfPresent(Double.self, forKey: .score) ?? 0
            runs = try c.decodeIfPresent(Int.self, forKey: .runs) ?? 0
        }
    }

    /// A text's tokens and word runs, as the match reads them.
    public struct Text: Sendable, Equatable {
        public var tokens: Set<String>
        public var runs: Set<Int>
        public init(tokens: Set<String> = [], runs: Set<Int> = []) { self.tokens = tokens; self.runs = runs }
        public init(_ text: String) { self.init(tokens: RouteOrigin.tokens(in: text), runs: RouteOrigin.runs(in: text)) }
        public var isEmpty: Bool { tokens.isEmpty && runs.isEmpty }
    }

    /// Strong: at least `runStrong` shared runs and `runLead` times the next chat's (chosen on the
    /// eval's tune half). Medium (an evidence line only): at least `mediumCount` tokens and the
    /// best token score alone; nil, the default, gives no medium (`--route-origin-medium N` in the
    /// eval).
    nonisolated(unsafe) public static var runStrong = 10
    nonisolated(unsafe) public static var runLead = 3.0
    nonisolated(unsafe) public static var mediumCount: Int?
    /// The words in a run.
    public static let runWords = 4
    /// The most tokens and runs kept per chat (the newest messages first).
    public static let maxChatTokens = 3000
    public static let maxChatRuns = 20000

    /// The text's runs of `runWords` words in a row, lowercased, as hashes (`origin_runs` in
    /// generate.py counts the same runs). A hash is the same within one run of the app only, and
    /// the picked text and the chats are hashed in the same run.
    public static func runs(in text: String) -> Set<Int> {
        let ns = text.lowercased() as NSString
        let words = word.matches(in: ns as String, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) }
        guard words.count >= runWords else { return [] }
        var out = Set<Int>()
        for i in 0...(words.count - runWords) { out.insert(words[i..<(i + runWords)].joined(separator: " ").hashValue) }
        return out
    }

    /// The number of the text's runs (for the check against generate.py).
    @_spi(Checks) public static func runCount(in text: String) -> Int { runs(in: text).count }

    private static let word = try! NSRegularExpression(pattern: #"[\p{L}\p{N}]+"#)

    /// The distinctive tokens of a text, lowercased. Plain words count only when long and rare in
    /// prose; the weight across chats (`match`) takes out the ones every chat uses.
    public static func tokens(in text: String) -> Set<String> {
        var out = Set<String>()
        let ns = text as NSString
        for m in pattern.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            var raw = ns.substring(with: m.range)
            while let last = raw.last, ".,:;!?)]}'\"-/".contains(last) { raw.removeLast() }
            var t = raw.lowercased()
            if t.hasPrefix("https://") { t.removeFirst(8) } else if t.hasPrefix("http://") { t.removeFirst(7) }
            guard t.count >= 4, t.count <= 80, distinctive(t) || camel(raw) else { continue }
            out.insert(t)
        }
        return out
    }

    /// A camelCase word of 6 letters or more (`useState`, `RouterSession`).
    static func camel(_ raw: String) -> Bool {
        guard raw.count >= 6, raw.allSatisfy(\.isLetter) else { return false }
        return zip(raw, raw.dropFirst()).contains { $0.isLowercase && $1.isUppercase }
    }

    /// `#123`, a UUID, a number of 5 digits or more, a word with `.`, `_`, `/` or `::` inside, a
    /// hyphenated word with a digit, or a plain word of 9 letters or more.
    static func distinctive(_ t: String) -> Bool {
        if t.hasPrefix("#") { return t.dropFirst().allSatisfy(\.isNumber) && t.count >= 3 }
        if t.allSatisfy(\.isNumber) { return t.count >= 5 }
        if t.contains(where: { "._/:".contains($0) }) { return t.contains(where: \.isLetter) }
        if t.contains("-") { return t.contains(where: \.isNumber) && t.contains(where: \.isLetter) }
        return t.count >= 9 && !common.contains(t)
    }

    /// The raw text keeps its case for camelCase: `pattern` matches words, and a camelCase word
    /// keeps its tail.
    private static let pattern = try! NSRegularExpression(
        pattern: #"https?://[^\s<>"'`)\]]+|#\d{2,6}\b|[A-Za-z0-9][A-Za-z0-9_\-]*(?:(?:\.|/|::)[A-Za-z0-9_\-]+)+|[A-Za-z0-9_\-]{4,}"#)

    /// Long words that prose uses everywhere.
    static let common: Set<String> = [
        "something", "everything", "otherwise", "important", "different", "following", "currently",
        "available", "therefore", "basically", "including", "according", "certainly", "obviously",
        "yesterday", "beautiful", "interesting", "information", "understand", "everybody", "somewhere",
        "questions", "probably", "definitely", "especially", "absolutely", "completely", "immediately",
        "anything", "together", "actually", "although", "possible", "whatever", "tomorrow",
    ]

    /// The chats whose messages match the selected text, by chat key.
    public static func match(picked: Text, chats: [String: Text]) -> [String: Hit] {
        match(picked: picked.tokens, chats: chats.mapValues(\.tokens),
              runs: picked.runs.isEmpty ? [:] : chats.mapValues { $0.runs.intersection(picked.runs).count })
    }

    /// The same on tokens and on the count of shared runs per chat (the eval keeps counts only). A
    /// chat whose id (the key's last part) is in the tokens is a hard match.
    public static func match(picked: Set<String>, chats: [String: Set<String>], runs: [String: Int] = [:]) -> [String: Hit] {
        var out: [String: Hit] = [:]
        // A chat id in the text names the chat (`ChatKey`: environment/id).
        for key in chats.keys where !picked.isEmpty {
            // T3 ids may carry a kind (`mcp:<uuid>`): the text names the uuid.
            guard let id = key.split(separator: "/").last?.split(separator: ":").last.map({ String($0).lowercased() }),
                  id.count >= 8 else { continue }
            if picked.contains(id) { out[key] = Hit(level: .hard, count: 1, of: 1, score: 1) }
        }
        if out.count == 1 { return out }
        out = [:]
        var holders: [String: Int] = [:]
        for set in chats.values { for t in picked where set.contains(t) { holders[t, default: 0] += 1 } }
        let found = holders.count
        for key in Set(chats.keys).union(runs.keys) {
            let mine = picked.filter { chats[key]?.contains($0) ?? false }
            let shared = runs[key] ?? 0
            guard !mine.isEmpty || shared > 0 else { continue }
            let score = mine.reduce(0) { $0 + 1 / Double(holders[$1] ?? 1) }
            out[key] = Hit(level: .weak, count: mine.count, of: found, score: score, runs: shared)
        }
        // Strong: the chat that shares far more runs than any other.
        let byRuns = out.sorted { $0.value.runs > $1.value.runs || ($0.value.runs == $1.value.runs && $0.key < $1.key) }
        if let best = byRuns.first, best.value.runs >= runStrong,
           Double(best.value.runs) >= runLead * Double(byRuns.dropFirst().first?.value.runs ?? 0) {
            out[best.key]?.level = .strong
            return out
        }
        // Medium: the chat that holds the most of the distinctive tokens.
        let ranked = out.sorted { $0.value.score > $1.value.score || ($0.value.score == $1.value.score && $0.key < $1.key) }
        if let need = mediumCount, let best = ranked.first, best.value.count >= need,
           best.value.score > (ranked.dropFirst().first?.value.score ?? 0) {
            out[best.key]?.level = .medium
        }
        return out
    }
}
