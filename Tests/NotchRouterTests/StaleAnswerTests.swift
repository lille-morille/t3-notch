import Foundation
import Testing
@_spi(Eval) @testable import NotchRouter

/// Opens once; everyone who waited goes on.
private actor Gate {
    private var open = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    func wait() async { if !open { await withCheckedContinuation { waiting.append($0) } } }
    func release() { open = true; waiting.forEach { $0.resume() }; waiting = [] }
}

/// A clock whose short waits pass at once. A wait of at least `held` stays until the gate opens,
/// also when its task was cancelled: the wait was over just before the cancel came.
private final class TestClock: RouterClock, @unchecked Sendable {
    let gate = Gate()
    let held: Duration
    private let lock = NSLock()
    private var count = 0
    var waits: Int { lock.withLock { count } }
    init(held: Duration = .seconds(3600)) { self.held = held }
    func now() -> Date { Date(timeIntervalSince1970: 1_765_000_000) }
    func sleep(for duration: Duration) async throws {
        if duration >= held { lock.withLock { count += 1 }; await gate.wait() } else { await Task.yield() }
    }
}

/// The first pick's anchor names chat a, weakly. The second's names c and waits for its gate.
/// The note read with the first pick moves to b, after its gate; read with the second, it stays.
private final class TestModel: RouterModel, @unchecked Sendable {
    let oldNote = Gate(), secondAnchor = Gate()
    private let lock = NSLock()
    private var anchors = 0
    private var notes: [String] = []
    /// The answer to the note read with the first pick.
    var oldAnswer: Result<RouteAnswer, RouteFailure> = .success(RouteAnswer(pick: "e/b", probabilities: ["e/a": 0.01, "e/b": 0.99], seconds: 0))
    var anchorCalls: Int { lock.withLock { anchors } }
    /// The window of each selection the note was read with, in order.
    var noteWindows: [String] { lock.withLock { notes } }

    func outcome(_ s: RouteSelection, chats: [RouteChat], lastOpened: String, now: Date) async -> Result<RouteAnswer, RouteFailure> {
        let first = s.windowTitle == "one"
        if s.comment.isEmpty {
            lock.withLock { anchors += 1 }
            if first { return .success(RouteAnswer(pick: "e/a", probabilities: ["e/a": 0.4, "e/b": 0.3, "e/c": 0.3], seconds: 0)) }
            await secondAnchor.wait()
            return .success(RouteAnswer(pick: "e/c", probabilities: ["e/a": 0.12, "e/c": 0.88], seconds: 0))
        }
        lock.withLock { notes.append(s.windowTitle ?? "") }
        guard first else { return .success(RouteAnswer(pick: "e/c", probabilities: ["e/a": 0.1, "e/c": 0.9], seconds: 0)) }
        await oldNote.wait()
        return oldAnswer
    }
}

@MainActor private func until(_ what: String, _ done: () -> Bool) async {
    for _ in 0..<1000 where !done() { try? await Task.sleep(for: .milliseconds(5)) }
    #expect(done(), "timed out: \(what)")
}

private let text = "the export button overlaps the billing table header on narrow screens"

@MainActor private func session(_ model: TestModel, _ clock: TestClock = TestClock()) throws -> RouterSession {
    let chats = ["a", "b", "c"].map { RouteChat(key: "e/" + $0, title: "Chat " + $0) }
    return try #require(RouterSession(RouterSetup(lastOpened: "e/a", candidates: chats, model: model, clock: clock)))
}

/// Lets what is queued on the main actor run.
@MainActor private func settle() async { for _ in 0..<20 { try? await Task.sleep(for: .milliseconds(2)) } }

/// A new pick comes while the model reads the note with the pick before it. The answer for the old
/// pick must not move the route, and the same note is read with the new pick.
@MainActor @Test func noteAnswerForAnOldPickIsDropped() async throws {
    let model = TestModel()
    let s = try session(model)
    var results = 0
    s.onModelResult = { _ in results += 1 }
    s.capture(RouterCapture(app: "ZzTestApp", window: "one"))
    await s.earlyAnswer()
    s.noteChanged(text)
    await until("the note is read with the first pick") { model.noteWindows == ["one"] }
    results = 0

    s.capture(RouterCapture(app: "ZzTestApp", window: "two"))
    s.noteChanged(text) // the island gives the note back after a new pick
    await until("the second anchor is asked") { model.anchorCalls == 2 }
    await model.oldNote.release()
    await settle()
    #expect(s.state.target == nil)
    #expect(s.stages.isEmpty)
    #expect(results == 0)

    await model.secondAnchor.release()
    await until("the note is read with the second pick") { model.noteWindows == ["one", "two"] }
    #expect(await s.send(note: text).value == "e/c")
}

/// A refused read for the old pick must not stop the reads for the new one.
@MainActor @Test func refusalForAnOldPickDoesNotBlockTheNewOne() async throws {
    let model = TestModel()
    model.oldAnswer = .failure(.http(429, ""))
    let s = try session(model)
    s.capture(RouterCapture(app: "ZzTestApp", window: "one"))
    await s.earlyAnswer()
    s.noteChanged(text)
    await until("the note is read with the first pick") { model.noteWindows == ["one"] }
    s.capture(RouterCapture(app: "ZzTestApp", window: "two"))
    await until("the second anchor is asked") { model.anchorCalls == 2 }
    await model.oldNote.release()
    await settle()
    await model.secondAnchor.release()
    await until("the note is read with the second pick") { model.noteWindows == ["one", "two"] }
}

/// The wait between two reads ends as a new pick comes: the old note read must not start, nor
/// count as a read for the new pick.
@MainActor @Test func waitForAnOldPickStartsNoRead() async throws {
    let model = TestModel(), clock = TestClock(held: .seconds(3))
    model.oldAnswer = .success(RouteAnswer(pick: "e/a", probabilities: ["e/a": 0.6, "e/b": 0.4], seconds: 0))
    await model.oldNote.release()
    let s = try session(model, clock)
    s.capture(RouterCapture(app: "ZzTestApp", window: "one"))
    await s.earlyAnswer()
    s.noteChanged(text)
    await until("the note is read with the first pick") { s.stages.contains { $0.stage == "note" } }
    let longer = text + " and hides the total row"
    s.noteChanged(longer)
    await until("the next read waits") { clock.waits == 1 }
    s.capture(RouterCapture(app: "ZzTestApp", window: "two"))
    await clock.gate.release()
    await settle()
    #expect(model.noteWindows == ["one"])
    await model.secondAnchor.release()
    await until("the note is read with the second pick") { model.noteWindows == ["one", "two"] }
}
