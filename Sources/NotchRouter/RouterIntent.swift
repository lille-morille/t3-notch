import Foundation

/// A project a new chat can start in, for a note that names it.
public struct RouterProject: Sendable {
    /// The project's key (`ChatKey.newChat(project:)` makes its new chat's key).
    public var key: String
    public var title: String
    /// The project's folder name ("t3-notch").
    public var folder: String?

    public init(key: String, title: String, folder: String? = nil) {
        self.key = key; self.title = title; self.folder = folder
    }
}

/// What a note asks for in so many words: a new chat, a chat by its title, or a project by its
/// name. Found by words alone, with no model, so the same note always gives the same answer.
/// Each needs a cue ("new chat", "the … thread", "in <project>"), so a note that only talks
/// about the same things as some chat does not move the selection.
enum RouterIntent {
    enum Found: Equatable {
        /// The chat the note names; also the anchor's own chat for "this chat".
        case chat(String)
        /// A new chat in the project.
        case newChat(project: String)
    }

    /// The intent in `note`, as where the selection goes. `current` is where it goes now (the
    /// anchor), for "this chat" and for a project the current chat is in.
    static func find(_ note: String, chats: [RouteChat], projects: [RouterProject], current: String,
                     lastOpened: String) -> Found? {
        let text = note.lowercased()
        let words = tokens(text)
        guard !words.isEmpty else { return nil }
        let real = chats.filter { !$0.isNew }
        let project = namedProject(text, projects: projects)
        let currentProject = real.first { $0.key == current }?.projectKey ?? ChatKey.newChatProject(current)
        if asksNewChat(text) {
            guard let p = project ?? currentProject ?? real.first(where: { $0.key == lastOpened })?.projectKey else { return nil }
            return .newChat(project: p)
        }
        if namesThisChat(text) { return .chat(current) }
        if let chat = namedChat(words, text: text, chats: real) { return .chat(chat) }
        if let p = project {
            if currentProject == p { return .chat(current) }
            // The most recent chat in that project (the candidates come most recent first), else
            // a new chat there.
            if let chat = real.first(where: { $0.projectKey == p }) { return .chat(chat.key) }
            return .newChat(project: p)
        }
        return nil
    }

    // MARK: - New chat

    /// A new chat for this selection: "new chat" or "new thread: …" at the start of the note, "in a
    /// new thread", or "start a new chat for this". Not "start a new thread on fable that…" in a
    /// longer note: that tells the agent to start one, and the note belongs where it is.
    private static let newChat = try! NSRegularExpression(pattern: [
        #"^\W*(please\s+)?(a\s+)?(new|fresh|separate)\s+(chat|thread|conversation|session)\b"#,
        #"\b(in|into|to|as|on)\s+(a\s+)?(new|fresh|separate)\s+(chat|thread|conversation|session)\b"#,
        #"\b(start|open|create|make|begin)\s+(a\s+)?(new|fresh|separate)\s+(chat|thread|conversation|session)\s+(for|about|with|on)\s+(this|it|that)\b"#,
        #"^\W*(start|open|create|make|begin)\s+(a\s+)?(new|fresh|separate)\s+(chat|thread|conversation|session)\W*$"#,
        #"^\W*ny(tt)?\s+(tråd|chat|samtale|økt)\b"#,
        #"\b(i|til|som)\s+(en\s+|et\s+)?ny(tt)?\s+(tråd|chat|samtale|økt)\b"#,
        #"\b(start|lag|opprett|begynn|åpne)\s+(en\s+|et\s+)?ny(tt)?\s+(tråd|chat|samtale|økt)\s+(for|om|med)\s+(dette|det|denne)\b"#,
        #"^\W*(start|lag|opprett|begynn|åpne)\s+(en\s+|et\s+)?ny(tt)?\s+(tråd|chat|samtale|økt)\W*$"#,
    ].joined(separator: "|"), options: [.anchorsMatchLines])

    static func asksNewChat(_ text: String) -> Bool { matches(newChat, text) }

    // MARK: - This chat

    private static let thisChat = try! NSRegularExpression(pattern: [
        #"\b(this|the same|current|same)\s+(chat|thread|conversation)\b"#,
        #"\b(denne|samme)\s+(tråden|chatten|samtalen)\b"#,
        #"\b(tråden|chatten)\s+her\b"#,
    ].joined(separator: "|"))

    static func namesThisChat(_ text: String) -> Bool { matches(thisChat, text) }

    // MARK: - A chat by its title

    /// A word that names a chat: the title's words must be near one.
    private static let chatCues: Set<String> = [
        "chat", "chats", "thread", "threads", "conversation", "session", "tråd", "tråden", "chatten", "samtale", "samtalen",
    ]
    /// How near a title's words must be to the cue, in words.
    private static let cueWindow = 6

    /// The one chat whose title's words the note names near a cue word, with at least two of its
    /// words (one when the title has only one) and more than any other chat.
    static func namedChat(_ words: [String], text: String, chats: [RouteChat]) -> String? {
        let cues = words.indices.filter { chatCues.contains(words[$0]) }
        guard !cues.isEmpty else { return nil }
        var near = Set<String>()
        for i in cues {
            for j in max(0, i - cueWindow)...min(words.count - 1, i + cueWindow) where j != i { near.insert(words[j]) }
        }
        var scored: [(key: String, score: Int, need: Int)] = []
        for c in chats {
            let title = Set(tokens(c.title.lowercased()).filter(distinctive))
            guard !title.isEmpty else { continue }
            let score = title.intersection(near).count
            scored.append((c.key, score, min(2, title.count)))
        }
        scored.sort { $0.score > $1.score }
        guard let best = scored.first, best.score >= best.need else { return nil }
        let second = scored.dropFirst().first?.score ?? 0
        return best.score > second ? best.key : nil
    }

    // MARK: - A project by its name

    /// Words before a project's name that make it a place: "in meld", "for the notch app".
    private static let placeBefore = #"(in|for|to|into|under|on|inside|i|til|på|inni|under)\s+(the\s+|my\s+|our\s+|det\s+|den\s+)?"#
    /// Words after it: "the meld project", "notch-appen".
    private static let placeAfter = #"[\s-]+(project|repo|repository|app|codebase|prosjektet|prosjekt|appen|repoet)\b"#

    /// The one project the note names as a place; nil for none or more than one. A longer name
    /// wins over a shorter one it contains ("t3 notch ios" over "notch").
    static func namedProject(_ text: String, projects: [RouterProject]) -> String? {
        var found: [(key: String, length: Int)] = []
        for p in projects {
            let lengths = names(of: p).compactMap { name -> Int? in
                let n = NSRegularExpression.escapedPattern(for: name).replacingOccurrences(of: " ", with: "[\\s-]+")
                let re = try? NSRegularExpression(pattern: "\\b\(placeBefore)\(n)\\b|\\b\(n)\(placeAfter)")
                return re.map { matches($0, text) } == true ? name.count : nil
            }
            if let longest = lengths.max() { found.append((p.key, longest)) }
        }
        found.sort { $0.length > $1.length }
        guard let best = found.first else { return nil }
        if let second = found.dropFirst().first, second.length >= best.length { return nil }
        return best.key
    }

    /// A project's names: its title, its folder, each with spaces for dashes, and their words
    /// that are not common words.
    static func names(of p: RouterProject) -> Set<String> {
        var out = Set<String>()
        for raw in [p.title, p.folder].compactMap({ $0?.lowercased() }) where raw.count > 1 {
            out.insert(raw)
            let spaced = raw.replacingOccurrences(of: #"[-_.]+"#, with: " ", options: .regularExpression)
            out.insert(spaced)
            for w in tokens(spaced) where distinctive(w) { out.insert(w) }
        }
        return out
    }

    // MARK: - Words

    /// Words that say nothing about which chat or project: too short or too common.
    private static let common: Set<String> = [
        "the", "and", "for", "with", "this", "that", "from", "into", "when", "what", "make", "made", "add", "fix", "use", "new",
        "chat", "thread", "app", "apps", "web", "site", "page", "main", "test", "tests", "demo", "code", "project", "repo",
        "server", "client", "core", "docs", "work", "task", "file", "files", "issue", "bug", "update", "change", "changes",
        "button", "screen", "view", "show", "look", "check", "about", "should", "would", "could", "there", "here", "have",
        "også", "eller", "ikke", "skal", "kan", "med", "som", "det", "den", "til", "på", "for", "fra", "noe", "nye", "ny",
    ]

    static func distinctive(_ w: String) -> Bool { w.count >= 4 && !common.contains(w) && !w.allSatisfy(\.isNumber) }

    // MARK: - Notes with no route

    /// Whether a note has a word a chat could be chosen by. Pointers ("this", "it"), question
    /// and helper words ("should I", "what"), and verbs that fit a note on anything ("send",
    /// "fix", "check") carry none: "should I send this?" or "fix this" leaves the route where the
    /// selection put it. English and Norwegian.
    static func carriesRoute(_ note: String) -> Bool {
        tokens(note.lowercased()).contains { $0.count > 1 && !noRoute.contains($0) }
    }

    static let noRoute: Set<String> = [
        // English
        "this", "that", "these", "those", "it", "its", "here", "there", "what", "whats", "which", "who", "why",
        "how", "when", "where", "is", "are", "was", "were", "be", "been", "do", "does", "did", "should", "could",
        "would", "can", "will", "shall", "may", "might", "must", "we", "you", "me", "my", "our", "your", "an",
        "the", "to", "of", "for", "on", "in", "at", "with", "and", "or", "but", "so", "not", "no", "yes", "ok",
        "okay", "please", "pls", "look", "see", "check", "send", "fix", "change", "thing", "one", "good", "bad",
        "fine", "nice", "wrong", "right", "now", "again", "also", "just", "like", "think", "mean", "about", "hmm",
        "huh", "wdyt", "thoughts", "any", "some", "if", "am", "im", "id", "ill", "all", "still", "really", "wait",
        "sent", "ready", "go", "ship", "use", "try", "make", "same", "issue", "problem", "broken", "works",
        "work", "working", "better", "worse", "ugly", "off", "weird", "odd", "help", "need", "want",
        "as", "by", "from", "up", "out", "than", "then", "too", "very", "much", "more", "less", "get", "got",
        "let", "lets", "them", "they", "him", "his", "she", "he", "us", "has", "have", "had", "way", "yet",
        // Norwegian
        "dette", "denne", "disse", "det", "den", "her", "der", "hva", "hvorfor", "hvordan", "hvor", "når", "skal",
        "burde", "bør", "kan", "vil", "må", "jeg", "vi", "du", "meg", "min", "mitt", "sende", "sjekk", "fiks",
        "endre", "og", "eller", "men", "er", "var", "på", "til", "med", "ikke", "ja", "nei", "se", "ser",
        "bra", "feil", "nå", "igjen", "også", "bare", "tenk", "tenker", "mener", "om", "en", "et", "ei", "noe",
        "sånn", "slik", "funker", "virker", "rart", "stygt", "bedre", "verre", "klar",
    ]

    static func tokens(_ text: String) -> [String] {
        text.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    private static func matches(_ re: NSRegularExpression, _ text: String) -> Bool {
        re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
}

/// Checks: whether a note carries a route (`RouterIntent.carriesRoute`).
@_spi(Checks) public enum RouterIntentCheck {
    public static func carriesRoute(_ note: String) -> Bool { RouterIntent.carriesRoute(note) }
}
