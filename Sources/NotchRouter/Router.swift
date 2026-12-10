import Foundation

// NotchRouter: where a screen selection and its note go. One module for the Mac and the phone.
//
// A caller opens a `RouterSession` with the capture's facts and the candidate chats, feeds it
// the note as it changes and a chat chosen by hand, and reads one state: the chat the card
// shows, whether the selection moves there or it is only a suggestion, how sure, and whether a
// choice by hand locked it. At send it takes the session's target. Everything else stays in
// here: the candidates' messages, the signals and hard matches, the prompt and the call, the
// scores and their limits, and the log lines (ids and counts only).
//
// What the module cannot do itself comes in as small protocols: the T3 server (`RouterServer`),
// the decision model (`RouterModel`, `DecisionClient` by default), the clock (`RouterClock`) and
// the log (`RouterLog`). The eval and the checks run the same code with fakes.

/// One T3 server: a unary RPC call, as T3's `/ws` protocol takes it.
public protocol RouterServer: Sendable {
    func call(_ tag: String, _ payload: JSON) async throws -> JSON
}

/// The decision model: which of `chats` should get the selection.
public protocol RouterModel: Sendable {
    func outcome(_ selection: RouteSelection, chats: [RouteChat], lastOpened: String, now: Date) async
        -> Result<RouteAnswer, RouteFailure>
    /// Opens the connection before the first call. Nil when no reply came.
    func warmUp() async -> RouteTiming?
}

extension RouterModel {
    public func warmUp() async -> RouteTiming? { nil }
}

/// The time: the date the chat lines count from, and the waits.
public protocol RouterClock: Sendable {
    func now() -> Date
    func sleep(for duration: Duration) async throws
}

public struct SystemClock: RouterClock {
    public init() {}
    public func now() -> Date { Date() }
    public func sleep(for duration: Duration) async throws { try await Task.sleep(for: duration) }
}

/// The `route` log. Each line holds chat ids (`Router.short`), counts, times and flags only:
/// never a chat title, a note or screen content.
public protocol RouterLog: Sendable {
    func note(_ line: String)
}

public struct SilentLog: RouterLog {
    public init() {}
    public func note(_ line: String) {}
}

public enum Router {
    /// Where the module's log lines go. The app sets it once at launch.
    nonisolated(unsafe) public static var log: any RouterLog = SilentLog()

    /// The most chats the model chooses from. The caller lists one more (`candidates`), so the
    /// last opened chat is not counted twice.
    public static let maxChats = 30
    /// The picture's longest side, in pixels, and its JPEG quality.
    public static let imageSide: CGFloat = 768
    public static let jpegQuality = 0.72
    /// The longest rules text that goes to the model.
    public static let maxRules = 2000

    /// A chat key in the `route` log: the first 8 characters of its thread id ("new:" and the
    /// project's for a new chat). Ids only: no title, message or screen content goes to the log.
    public static func short(_ key: String?) -> String {
        guard let key else { return "none" }
        let new = ChatKey.isNewChat(key)
        let id = key.split(separator: "/").last.map(String.init) ?? key
        // A T3 id with a kind (`mcp:<uuid>`) keeps the kind and 8 characters of the uuid: the kind
        // alone does not tell the chats apart (scripts/route-eval/misses.py joins by it).
        if !new, let colon = id.firstIndex(of: ":") { return String(id[...colon]) + String(id[id.index(after: colon)...].prefix(8)) }
        return (new ? "new:" : "") + String(id.prefix(8))
    }

    /// The candidate keys, in order: the last opened chat first when the list shows it, then the
    /// most recent ones (`latest`, most recent first), at most `maxChats`.
    public static func candidates(lastOpened: String, listed: Bool, latest: [String]) -> [String] {
        let first = listed ? [lastOpened] : []
        return first + latest.filter { $0 != lastOpened }.prefix(maxChats - first.count)
    }
}

/// The limits on the model's scores. Inside the module: no caller decides on a score.
enum RouterRules {
    /// The move level: another chat wins over the last opened one only when the answer gives it
    /// at least this. The lowest level where a move from the capture alone was right in about 95%
    /// of the eval's tune cases (scripts/route-eval/README.md, "Moves"); at 0.6 it was 73%. A
    /// sure local guess (strong evidence, `RouteCaseSignals.localGuess`) gives 1, so it moves at
    /// once with no call. Set only by the eval (`RouterLevels`).
    nonisolated(unsafe) static var threshold = 0.85
    /// Below the move level, from this probability up, the card offers that chat as a
    /// suggestion (a chip ⇥ takes). The selection stays with the last opened chat.
    static let suggestAt = 0.3
    /// An answer from before the note that gives its chat less than this asks again with the
    /// note, at ⏎. Clear selections got 0.96 to 1.00 in the test set, unclear ones 0.26 to 0.89.
    static let sureAt = 0.9
    /// The longest a selection waits for an answer after ⏎.
    static let deadline: Duration = .milliseconds(1500)
    /// How much more a later answer must give its chat than the chat the card shows, to replace it.
    static let holdMargin = 0.15

    /// The answer the card goes on showing when `new` comes while `shown` shows, and where the
    /// selection lands at ⏎: a chat the card shows (moved there or suggested) stays until an
    /// answer beats it clearly. So the card does not change for a weaker answer, and the
    /// selection goes where the card said. `new` replaces it when:
    /// - the card shows no other chat;
    /// - `new` shows the same chat (it then says how sure: moved or suggested);
    /// - `new` shows another chat and gives it `holdMargin` more than the shown chat;
    /// - `new` shows no chat, and stays with the last opened chat by `holdMargin` more than the
    ///   shown chat, or gives the shown chat less than `suggestAt - holdMargin`.
    static func hold(_ shown: RouteAnswer?, _ new: RouteAnswer, lastOpened: String) -> RouteAnswer {
        guard let shown, let chat = shown.destination(lastOpened: lastOpened) ?? shown.suggestion(lastOpened: lastOpened)
        else { return new }
        let next = new.destination(lastOpened: lastOpened) ?? new.suggestion(lastOpened: lastOpened)
        if next == chat { return new }
        let p = new.probabilities[chat] ?? 0, top = new.probabilities[new.pick] ?? 0
        if next != nil { return top >= p + holdMargin ? new : shown }
        let stays = new.pick == lastOpened && top >= p + holdMargin
        return stays || p < suggestAt - holdMargin ? new : shown
    }
}

/// Eval: the move level, to replay other levels with the same answers.
@_spi(Eval) public enum RouterLevels {
    public static var move: Double {
        get { RouterRules.threshold }
        set { RouterRules.threshold = newValue }
    }
}

/// Chat keys: `<environment>/<thread id>`, and `new:<project key>` for a new chat in a project.
public enum ChatKey {
    public static let newChatPrefix = "new:"
    /// Between a new chat's key and the number of its model, in a routing option's key.
    public static let modelMark: Character = "~"

    public static func make(_ environmentId: String, _ id: String) -> String { environmentId + "/" + id }

    /// The environment of a chat key.
    public static func environment(of key: String) -> String? {
        key.firstIndex(of: "/").map { String(key[..<$0]) }
    }

    public static func newChat(project: String) -> String { newChatPrefix + project }

    /// The project key in a new-chat key; nil for a chat's key.
    public static func newChatProject(_ key: String?) -> String? {
        guard let key, key.hasPrefix(newChatPrefix) else { return nil }
        return String(key.dropFirst(newChatPrefix.count))
    }

    public static func isNewChat(_ key: String?) -> Bool { newChatProject(key) != nil }

    /// A routing option's key without its model: the place itself.
    public static func withoutModel(_ key: String) -> String {
        guard key.hasPrefix(newChatPrefix), let i = key.lastIndex(of: modelMark),
              !key[key.index(after: i)...].isEmpty, key[key.index(after: i)...].allSatisfy(\.isNumber) else { return key }
        return String(key[..<i])
    }
}

/// The value of `task`, or nil when `limit` passes first on `clock`. The task goes on.
func valueOf<T: Sendable>(_ task: Task<T, Never>, within limit: Duration, clock: any RouterClock = SystemClock()) async -> T? {
    guard limit > .zero else { return nil }
    return await withCheckedContinuation { cont in
        let once = ResumeOnce(cont)
        let value = Task { once.resume(await task.value) }
        Task {
            try? await clock.sleep(for: limit)
            once.resume(nil)
            _ = value
        }
    }
}

/// Resumes a continuation once; later calls do nothing.
private final class ResumeOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<T?, Never>?
    init(_ c: CheckedContinuation<T?, Never>) { cont = c }
    func resume(_ v: T?) {
        lock.lock(); let c = cont; cont = nil; lock.unlock()
        c?.resume(returning: v)
    }
}

extension Duration {
    public var seconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}
