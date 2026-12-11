import Foundation

/// One chat the selection can go to.
public struct RouteChat: Sendable, Codable {
    public var key: String
    public var title: String
    public var project: String?
    /// The project's key, for a note that names the project (`RouterIntent`). Not sent.
    public var projectKey: String?
    public var branch: String?
    /// The worktree or project folder in short ("t3-notch/route-eval").
    public var folder: String?
    /// The chat's worktree path on disk, for the dev context match (`DevContextMatcher`). Not sent.
    public var worktreePath: String?
    /// The chat's project folder on disk, for the dev context match. Not sent.
    public var workspaceRoot: String?
    public var openedAt: Date?
    public var activityAt: Date?
    public var status: String?
    /// The chat's last message. Always sent: with it the model tells apart chats with names that
    /// look alike (79 to 102 right of 144 in the eval, scripts/route-eval/README.md).
    public var lastMessage: String?
    /// When the last message was written, for a fresh link to the selected page
    /// (`RouteSignals.linked`). Not sent.
    public var lastMessageAt: Date?
    /// Facts that tie this chat to the selection (`RouteEvidence`).
    public var evidence: [String]?
    /// Not a chat: a new chat in the project `title` names (`ChatKey.newChat`). The model
    /// sees it marked NEW CHAT, after the chats.
    public var isNew = false
    /// A new chat with this model, which the user's rules name (`NewChatOptions`).
    public var model: NewChatModel?
    /// A new chat with the project's default model, beside options with a model.
    public var defaultModel: Bool?
    /// The messages before the last, newest first (`RouteMessages`). Eval variants only
    /// (`--route-with hosts,served`): the `host:port` addresses its messages named and the ports
    /// its commands named. Neither earned its place (scripts/route-eval/README.md).
    public var earlierMessages: [String]?
    public var hosts: [String]?
    public var served: [String]?

    public init(key: String, title: String, project: String? = nil, projectKey: String? = nil, branch: String? = nil, folder: String? = nil,
                worktreePath: String? = nil, workspaceRoot: String? = nil, openedAt: Date? = nil, activityAt: Date? = nil, status: String? = nil, lastMessage: String? = nil,
                lastMessageAt: Date? = nil, evidence: [String]? = nil, isNew: Bool = false, model: NewChatModel? = nil,
                defaultModel: Bool? = nil, earlierMessages: [String]? = nil, hosts: [String]? = nil, served: [String]? = nil) {
        self.key = key; self.title = title; self.project = project; self.projectKey = projectKey; self.branch = branch; self.folder = folder
        self.worktreePath = worktreePath; self.workspaceRoot = workspaceRoot
        self.openedAt = openedAt; self.activityAt = activityAt; self.status = status; self.lastMessage = lastMessage
        self.lastMessageAt = lastMessageAt; self.evidence = evidence; self.isNew = isNew; self.model = model
        self.defaultModel = defaultModel; self.earlierMessages = earlierMessages; self.hosts = hosts; self.served = served
    }
}

/// What is known of the selection.
public struct RouteSelection: Sendable {
    public var jpeg: Data?
    public var comment = ""
    public var appName: String?
    public var windowTitle: String?
    /// The page's host, when the selection is in a browser.
    public var host: String?
    /// The page's path, without its query or fragment.
    public var path: String?
    /// The selected element in short: its label, nearest components and source file.
    public var element: String?
    /// How the selection was picked: `ax`, `dom`, `vision` or `region` (`PickSource`).
    public var pickedBy: String?
    /// The text on the screen, by text recognition (`--route-with ocr`; the phone sends it).
    public var screenText: String?
    /// What a dev-instrumented app says about itself (`DevContext`): a hard match when it names one chat.
    public var devContext: DevContext?
    /// The selected element's source file (`file:line`), from framework dev hooks.
    public var sourceFile: String?
    /// The selected text, read on this device, for content origin (`RouteOrigin`). It is never
    /// sent and never kept: the model gets a count of its tokens that a chat holds.
    public var pickedText: String?

    public init(jpeg: Data? = nil, comment: String = "", appName: String? = nil, windowTitle: String? = nil,
                host: String? = nil, path: String? = nil, element: String? = nil, pickedBy: String? = nil,
                screenText: String? = nil, devContext: DevContext? = nil, sourceFile: String? = nil, pickedText: String? = nil) {
        self.jpeg = jpeg; self.comment = comment; self.appName = appName; self.windowTitle = windowTitle
        self.host = host; self.path = path; self.element = element; self.pickedBy = pickedBy; self.screenText = screenText
        self.devContext = devContext; self.sourceFile = sourceFile; self.pickedText = pickedText
    }
}

/// One answer of the decision model, or of a local signal.
public struct RouteAnswer: Sendable, Equatable {
    /// The chat the model picked (its key).
    public var pick: String
    /// By chat key.
    public var probabilities: [String: Double]
    public var seconds: Double
    public var cost: Double?
    public var inputTokens: Int?
    public var timing = RouteTiming()
    /// The option key of the new chat's model (`NewChatOptions`), or nil for the project's
    /// default model.
    public var model: String?
    /// Why this chat, in short (`RouterState.reason`); not part of equality.
    public var reason: String?

    public init(pick: String, probabilities: [String: Double], seconds: Double, cost: Double? = nil,
                inputTokens: Int? = nil, timing: RouteTiming = RouteTiming(), model: String? = nil) {
        self.pick = pick; self.probabilities = probabilities; self.seconds = seconds; self.cost = cost
        self.inputTokens = inputTokens; self.timing = timing; self.model = model
    }

    public static func == (a: RouteAnswer, b: RouteAnswer) -> Bool {
        a.pick == b.pick && a.probabilities == b.probabilities && a.model == b.model
    }

    /// The same place with other models is one place: its scores add up, and `model` keeps
    /// the option of its best model. With no model options the answer stays as it is.
    func foldingModels() -> RouteAnswer {
        guard probabilities.keys.contains(where: { ChatKey.withoutModel($0) != $0 }) || ChatKey.withoutModel(pick) != pick
        else { return self }
        var folded: [String: Double] = [:]
        for (k, p) in probabilities { folded[ChatKey.withoutModel(k), default: 0] += p }
        let place = folded.max { $0.value < $1.value }?.key ?? ChatKey.withoutModel(pick)
        let best = probabilities.filter { ChatKey.withoutModel($0.key) == place }.max { $0.value < $1.value }?.key
        var a = self
        a.pick = place
        a.probabilities = folded
        a.model = best.flatMap { $0 == place ? nil : $0 }
        return a
    }

    /// The top chats, most likely first.
    public var ranked: [(key: String, p: Double)] {
        probabilities.sorted { $0.value > $1.value }.map { ($0.key, $0.value) }
    }

    /// The model is sure of one chat: a note would not change it.
    var isSure: Bool { (probabilities[pick] ?? 0) >= RouterRules.sureAt }

    /// Where the selection goes: another chat than the last opened one, or nil to leave it.
    func destination(lastOpened: String) -> String? {
        pick != lastOpened && (probabilities[pick] ?? 0) >= RouterRules.threshold ? pick : nil
    }

    /// Another chat the card offers, without moving the selection: the model's pick when it is
    /// not the last opened chat and scores from `suggestAt` up to the move limit.
    func suggestion(lastOpened: String) -> String? {
        let p = probabilities[pick] ?? 0
        return pick != lastOpened && p >= RouterRules.suggestAt && p < RouterRules.threshold ? pick : nil
    }

    /// A local guess as an answer: a sure one moves the selection, another is a suggestion.
    static func guess(_ g: (key: String, sure: Bool, reason: String)) -> RouteAnswer {
        var a = RouteAnswer(pick: g.key, probabilities: [g.key: g.sure ? 1 : (RouterRules.suggestAt + RouterRules.threshold) / 2],
                            seconds: 0)
        a.reason = g.reason
        return a
    }
}

/// Where one call's time went, in seconds. The network parts come from `URLSessionTaskMetrics`
/// and are nil when it gave none.
public struct RouteTiming: Sendable {
    /// The request body: the chat lines, base64 and JSON.
    public var prepare: Double = 0
    public var dns: Double?
    /// TCP and TLS, when the call opened a new connection.
    public var connect: Double?
    /// The body going out.
    public var send: Double?
    /// From the last byte sent to the first byte back: the provider's time.
    public var wait: Double?
    public var receive: Double?
    /// The call ran on a connection that was already open.
    public var reused: Bool?
    public var proto: String?
    /// The request body's size.
    public var bytesSent: Int = 0

    public init(prepare: Double = 0) { self.prepare = prepare }

    /// For the log and the route check: "prep 3 dns 12 conn 40 send 8 wait 260 recv 1 ms, new h2 120 KB".
    public var summary: String {
        func ms(_ v: Double?) -> String { v.map { String(Int(($0 * 1000).rounded())) } ?? "-" }
        let link = reused.map { $0 ? "reused" : "new" } ?? "?"
        return "prep \(ms(prepare)) dns \(ms(dns)) conn \(ms(connect)) send \(ms(send)) wait \(ms(wait)) "
            + "recv \(ms(receive)) ms, \(link) \(proto ?? "?") \(bytesSent / 1024) KB"
    }
}

public enum RouteFailure: Error, CustomStringConvertible, Sendable {
    case noKey, refused(Int), http(Int, String), notAnswered, malformed, timeout, network(String)

    public var description: String {
        switch self {
        case .noKey: return "no key"
        case .refused(let code): return "key refused (\(code))"
        case .http(let code, let body): return "HTTP \(code): \(body.prefix(200))"
        case .notAnswered: return "not answered"
        case .malformed: return "malformed answer"
        case .timeout: return "timeout"
        case .network(let s): return "network: \(s)"
        }
    }

    /// Short, user-facing summary without raw response bodies.
    public var shortDescription: String {
        switch self {
        case .noKey: return "No routing key"
        case .refused: return "Routing key rejected"
        case .http(429, _): return "Rate limited"
        case .http(let code, _): return "Router error (HTTP \(code))"
        case .notAnswered: return "No answer"
        case .malformed: return "Unexpected router reply"
        case .timeout: return "Router timed out"
        case .network: return "Network unavailable"
        }
    }
}

/// What routing found and answered for one selection, for learning and the send log.
public struct RouteTrace: Sendable {
    public var selection: RouteSelection
    /// The chats the model chose from, new chats too.
    public var chats: [RouteChat]
    public var signals: RouteCaseSignals
    public var lastOpened: String
    /// The answer the landing used, or the last one shown; nil when no call was made.
    public var answer: RouteAnswer?
    /// A hard match chose the chat, with no call.
    public var hard = false
    /// Strong local evidence chose the chat, with no call (`RouteCaseSignals.localGuess`).
    public var local = false
    public var rules: String?
    public var at = Date()

    public init(selection: RouteSelection, chats: [RouteChat], signals: RouteCaseSignals, lastOpened: String,
                answer: RouteAnswer? = nil, hard: Bool = false, local: Bool = false, rules: String? = nil, at: Date = Date()) {
        self.selection = selection; self.chats = chats; self.signals = signals; self.lastOpened = lastOpened
        self.answer = answer; self.hard = hard; self.local = local; self.rules = rules; self.at = at
    }
}
