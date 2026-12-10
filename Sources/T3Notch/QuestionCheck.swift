import AppKit

/// `T3Notch --question [kind] [--question-fail]`: opens the island on a fake chat that waits on
/// a question, for checking the question card. It never connects to T3 and sends nothing: the
/// answers or the decision are printed to stdout, and the card goes.
///
/// Kinds: `text` (one question, text only), `single` (options, one choice), `multi` (a
/// multi-select that is not required), `three` (three questions of mixed kinds, the default),
/// `long` (a long title and many options) and `approval` (a command approval).
/// `--question-fail` makes every send of answers fail, for the "Not sent" state. `--question-slow`
/// times it as T3 does: the question's item comes 2.5 s after the request, and the chat stops
/// waiting 1 s after the answers went. Answers being
/// written are kept in a scratch file of their own, so a relaunch with the same kind shows them.
@MainActor
final class QuestionCheck {
    enum Kind: String, CaseIterable { case text, single, multi, three, long, approval }

    nonisolated(unsafe) static var kind: Kind?
    static let fails = CommandLine.arguments.contains("--question-fail")
    static let slow = CommandLine.arguments.contains("--question-slow")
    static var answersFile: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("t3notch-question-check/answers.json")
    }

    /// Reads `--question [kind]`. The check runs as the demo does: with no T3 and no real drafts.
    static func parseArguments() {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--question") else { return }
        kind = args.indices.contains(i + 1) ? Kind(rawValue: args[i + 1]) ?? .three : .three
        Store.demo = true
    }

    private let panel: PanelController
    private let store: Store
    private let kind: Kind
    private static let threadId = "check"
    private var thread: [String: JSON] = [:]

    init(panel: PanelController, store: Store, kind: Kind) {
        self.panel = panel
        self.store = store
        self.kind = kind
    }

    func run() {
        store.onDemoRespond = { [weak self] decision in self?.handled("decision \(decision)") }
        store.onDemoAnswer = { [weak self] answers in self?.answered(answers) ?? false }
        let (requestId, summaryKind, item) = request()
        store.demoConnect()
        if Self.slow {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                self?.store.demoSetRequestItem(requestId, item)
                self?.log("item arrived")
            }
        } else {
            store.demoSetRequestItem(requestId, item)
        }
        let now = ISO8601DateFormatter().string(from: Date())
        thread = [
            "id": .string(Self.threadId), "title": "Plan the release", "projectId": "p-check",
            "providerInstanceId": "claudeAgent", "lineage": ["parentThreadId": .null],
            "createdAt": .string(now), "updatedAt": .string(now), "latestUserMessageAt": .string(now),
            "status": "waiting", "activityRunStatus": "waiting",
            "deletedAt": .null, "archivedAt": .null, "settledAt": .null, "pinnedAt": .null, "branch": .null,
            "pendingRuntimeRequest": ["id": .string(requestId), "kind": .string(summaryKind), "blocking": true,
                                      "createdAt": .string(now)],
            "latestVisibleMessage": ["id": "msg-check", "role": "assistant", "updatedAt": .string(now),
                                     "text": "Before I start, a few choices are yours."],
        ]
        // Two quiet chats beside it, so the chat lists have rows to move between.
        let others: [JSON] = [("check-docs", "Write the release notes"), ("check-icons", "Redraw the app icon")].map { id, title in
            .object(["id": .string(id), "title": .string(title), "projectId": "p-check", "providerInstanceId": "claudeAgent",
                     "lineage": ["parentThreadId": .null], "createdAt": .string(now), "updatedAt": .string(now),
                     "status": "idle", "activityRunStatus": "idle", "deletedAt": .null, "archivedAt": .null,
                     "settledAt": .null, "pinnedAt": .null, "branch": .null, "pendingRuntimeRequest": .null])
        }
        store.demoApply(["kind": "snapshot", "snapshot": [
            "snapshotSequence": .number(1), "threads": .array([.object(thread)] + others),
            "projects": [["id": "p-check", "title": "t3-notch", "workspaceRoot": "/tmp/t3-notch"]],
        ]])
        store.focusedThreadId = ChatKey.make("demo", Self.threadId)
        log("showing \(kind.rawValue)" + (Self.fails ? ", sends fail" : "") + (Self.slow ? ", slow" : ""))
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.panel.expand() }
    }

    private func answered(_ answers: [String: JSON]) -> Bool {
        let text = String(data: JSON.object(answers).encoded(), encoding: .utf8) ?? "?"
        guard !Self.fails else { log("not sent (--question-fail): \(text)"); return false }
        handled("answers \(text)")
        return true
    }

    /// Prints what would have gone to T3, and the chat no longer waits.
    private func handled(_ what: String) {
        log("sent \(what)")
        guard !Self.slow else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.stopWaiting() }
            return
        }
        stopWaiting()
    }

    private func stopWaiting() {
        thread["pendingRuntimeRequest"] = .null
        thread["status"] = "running"
        thread["activityRunStatus"] = "running"
        store.demoApply(["kind": "thread.updated", "sequence": .number(2), "location": "active", "thread": .object(thread)])
    }

    private func log(_ line: String) {
        print("question-check: \(line)")
        fflush(stdout)
    }

    // MARK: Requests

    private func request() -> (id: String, kind: String, item: JSON) {
        if kind == .approval {
            return ("check-approval", "command", [
                "type": "approval_request", "requestId": "check-approval", "requestKind": "command",
                "prompt": "swift test --filter LoginTests --repeat 20",
            ])
        }
        let questions: [JSON] = switch kind {
        case .text: [Self.name]
        case .single: [Self.database]
        case .multi: [Self.platforms]
        case .long: [Self.long]
        default: [Self.database, Self.platforms, Self.name]
        }
        let id = "check-\(kind.rawValue)"
        return (id, "user_input", ["type": "user_input_request", "requestId": .string(id), "questions": .array(questions)])
    }

    private static let name: JSON = [
        "id": "name", "header": "Name", "question": "What should the new command be called?", "options": [],
    ]

    private static let database: JSON = [
        "id": "database", "header": "Database", "question": "Which database should the service use?",
        "multiSelect": false,
        "options": [["label": "Postgres (Recommended)", "value": "postgres"],
                    ["label": "SQLite", "value": "sqlite"], ["label": "DynamoDB", "value": "dynamodb"]],
    ]

    private static let platforms: JSON = [
        "id": "platforms", "header": "Platforms", "question": "Which platforms should the release include?",
        "multiSelect": true, "required": false,
        "options": [["label": "macOS"], ["label": "iOS"], ["label": "Linux"], ["label": "Windows"]],
    ]

    private static let long: JSON = [
        "id": "migration", "header": "Migration",
        "question": """
        The old settings file and the new database both hold the user's shortcuts, and they disagree \
        for about a third of users. Which source should win when the app migrates them on first \
        launch, and what should happen to the values that lose?
        """,
        "multiSelect": false,
        "options": .array([
            "Keep the database values and drop the file", "Keep the file values and overwrite the database",
            "Keep whichever value changed last, by modification date", "Ask the user once, with both values side by side",
            "Keep the database values and save the file next to it as a backup",
            "Merge them: the file wins for global shortcuts, the database for the rest",
            "Skip the migration and keep reading the file", "Reset every shortcut to the defaults",
            "Keep both and let the settings card show a conflict mark",
            "Migrate in the background and log every value that loses",
            "Delay the migration to the next major version", "Let the agent decide per shortcut",
        ].map { JSON.object(["label": .string($0)]) }),
    ]
}
