import CoreGraphics
import Foundation

/// What the caller knows of one capture: where it was made, its picture, and the chat the window
/// in front shows when the caller can tell (a T3 Code window).
public struct RouterCapture: @unchecked Sendable {
    /// The picture; the module makes the small JPEG off the main thread. Or `jpeg`, when the
    /// caller has one (the phone).
    public var image: CGImage?
    public var jpeg: Data?
    public var app: String?
    public var window: String?
    public var host: String?
    public var path: String?
    public var element: String?
    /// How the selection was picked: `ax`, `dom`, `vision` or `region`.
    public var pickedBy: String?
    /// The text on the screen, by text recognition (the phone sends it).
    public var screenText: String?
    /// The chat the window in front shows: a hard match.
    public var shownChat: String?

    public init(image: CGImage? = nil, jpeg: Data? = nil, app: String? = nil, window: String? = nil, host: String? = nil,
                path: String? = nil, element: String? = nil, pickedBy: String? = nil, screenText: String? = nil,
                shownChat: String? = nil) {
        self.image = image; self.jpeg = jpeg; self.app = app; self.window = window; self.host = host; self.path = path
        self.element = element; self.pickedBy = pickedBy; self.screenText = screenText; self.shownChat = shownChat
    }
}

/// What a session needs: the chat the selection goes to without routing, the candidates, and
/// the transports.
public struct RouterSetup {
    /// The last opened chat: where the selection goes unless routing moves it.
    public var lastOpened: String
    /// The chats (`Router.candidates`, last opened first) and then the new chats
    /// (`NewChatOptions.make`).
    public var candidates: [RouteChat]
    public var model: any RouterModel
    /// The T3 servers, by environment id: for the messages and the searches.
    public var servers: [String: any RouterServer]
    /// The candidates' messages, kept across sessions by the caller. Nil: none are read.
    public var messages: RouteMessages?
    /// The user's rules, for the trace (the model has its own copy).
    public var rules: String
    public var clock: any RouterClock

    public init(lastOpened: String, candidates: [RouteChat], model: any RouterModel, servers: [String: any RouterServer] = [:],
                messages: RouteMessages? = nil, rules: String = "", clock: any RouterClock = SystemClock()) {
        self.lastOpened = lastOpened; self.candidates = candidates; self.model = model; self.servers = servers
        self.messages = messages; self.rules = rules; self.clock = clock
    }
}

/// What the card shows: the one observable state of a session.
public struct RouterState: Equatable, Sendable {
    public enum Kind: String, Sendable {
        /// Nothing to show: the selection stays on the last opened chat.
        case stay
        /// The card offers `target`; the selection stays unless the user takes it (⇥).
        case suggest
        /// The selection goes to `target`.
        case move
    }
    public enum Band: String, Sendable { case low, medium, high }

    /// The other chat the card shows; nil with `stay`.
    public var target: String?
    public var kind: Kind = .stay
    /// How sure: high when nothing would change it, medium for a move, low for a suggestion.
    public var band: Band = .low
    /// A chat was chosen by hand: routing changes nothing more.
    public var locked = false
    /// The model a new chat starts with, from the user's rules; nil for the project's default.
    public var model: NewChatModel?

    public init(target: String? = nil, kind: Kind = .stay, band: Band = .low, locked: Bool = false, model: NewChatModel? = nil) {
        self.target = target; self.kind = kind; self.band = band; self.locked = locked; self.model = model
    }
}

/// How a selection landed, for learning.
public struct RouterLanding: Sendable {
    public enum Kind: String, Sendable { case corrected, chosen, accepted }
    public var kind: Kind
    public var trace: RouteTrace
    /// The model the new chat starts with, when routing chose the new chat and its model.
    public var model: NewChatModel?
}

/// Routing for one selection: the early call when the element is clicked (or the drag ends),
/// and the verdict at ⏎. Made only when the caller routes (on, a key, a chat to stay on).
@MainActor
public final class RouterSession {
    typealias Outcome = Result<RouteAnswer, RouteFailure>

    public let lastOpened: String
    private let chats: [RouteChat]
    private let model: any RouterModel
    private let servers: [String: any RouterServer]
    private let messages: RouteMessages?
    private let rules: String
    private let clock: any RouterClock
    /// A chat was chosen by hand: no routing.
    public private(set) var manual = false
    /// The state as it changes, for the card. Not after a chat was chosen by hand.
    public var onState: ((RouterState) -> Void)?
    /// Each model call's result (nil: it answered), for the key's state in the settings.
    public var onModelResult: ((RouteFailure?) -> Void)?
    public private(set) var state = RouterState()
    private var selection: RouteSelection?
    private var early: Task<Outcome, Never>?
    private var earlyOutcome: Outcome?
    private var generation = 0
    /// The candidate chats' latest messages are in (`RouteMessages.refresh`).
    private var messagesReady: Task<Void, Never>?
    /// The chats with this selection's evidence (`RouteSignals`), for the call with the note.
    private var sentChats: [RouteChat]?
    /// What was found and answered for the selection, for learning and the send log.
    public private(set) var trace: RouteTrace?
    /// The note as it is now.
    private var note = ""
    /// Eval: the case's signals in place of the searches, and no answer without a call.
    private var evalSignals: (signals: RouteCaseSignals, names: Set<String>)?
    /// Eval: each call's outcome, in order.
    @_spi(Eval) public private(set) var stages: [(stage: String, outcome: Result<RouteAnswer, RouteFailure>)] = []

    public init?(_ setup: RouterSetup) {
        guard setup.candidates.count > 1 else { return nil }
        lastOpened = setup.lastOpened
        chats = setup.candidates
        model = setup.model
        servers = setup.servers
        messages = setup.messages
        rules = setup.rules
        clock = setup.clock
        // The chats' latest messages load while the keys are held (`RouteMessages`).
        messagesReady = messages?.refresh(chats, servers: servers)
        let real = (messages?.fill(chats) ?? chats).filter { !$0.isNew }
        let now = clock.now()
        func lastHour(_ d: Date?) -> Bool { d.map { now.timeIntervalSince($0) < 3600 } ?? false }
        Router.log.note("""
            session lastOpened=\(Router.short(lastOpened)) \
            listed=\(real.first?.key == lastOpened) candidates=\(real.count) \
            newChats=\(chats.count - real.count) \
            withMessage=\(real.filter { !($0.lastMessage ?? "").isEmpty }.count) \
            settled=\(real.filter { $0.status == "settled" }.count) \
            openedLastHour=\(real.filter { lastHour($0.openedAt) }.count) \
            activeLastHour=\(real.filter { lastHour($0.activityAt) }.count)
            """)
    }

    /// Select mode started: open the connection while the keys are held, so the call at the
    /// click does not wait for it. Sends no picture, no chat and no key.
    public func warmUp() {
        let model = self.model
        Task.detached(priority: .userInitiated) {
            let started = ContinuousClock.now
            let timing = await model.warmUp()
            let ms = Int(((ContinuousClock.now - started).seconds * 1000).rounded())
            let link = timing?.reused.map { $0 ? "reused" : "new" } ?? "failed"
            Router.log.note("warm-up \(ms) ms, \(link)")
        }
    }

    /// Select mode ended without ⏎: the call is of no use.
    public func cancel() {
        early?.cancel()
        early = nil
    }

    /// The chat was chosen by hand (the card's list, ⇥ or a cycle). The selection's picture and
    /// signals are still kept, to learn from the choice; no new call is made.
    public func choose(_ chat: String?, how: String) {
        if !manual || chat != chosenByHand {
            Router.log.note("""
                chosen by hand: \(how) chat=\(Router.short(chat)) \
                lastOpened=\(chat == self.lastOpened) \
                shown=\(Router.short(self.state.target))
                """)
        }
        manual = true
        chosenByHand = chat
        state.locked = true
    }
    private var chosenByHand: String?

    /// The note changed.
    public func noteChanged(_ text: String) {
        note = text
    }

    /// For the log: the pick, whether it is the last opened chat, the last opened chat's score
    /// and rank, and what the card makes of it.
    nonisolated static func verdictFacts(_ a: RouteAnswer, lastOpened: String) -> String {
        let p = a.probabilities[a.pick] ?? 0
        let lo = a.probabilities[lastOpened] ?? 0
        let rank = (a.ranked.firstIndex { $0.key == lastOpened }).map { String($0 + 1) } ?? "-"
        let card = a.destination(lastOpened: lastOpened) != nil ? "move"
            : a.suggestion(lastOpened: lastOpened) != nil ? "suggest" : a.pick == lastOpened ? "stay" : "below-suggest"
        return "pick=\(a.pick == lastOpened ? "lastOpened" : Router.short(a.pick)) p=\(String(format: "%.2f", p)) "
            + "lastOpenedP=\(String(format: "%.2f", lo)) lastOpenedRank=\(rank) options=\(a.probabilities.count) card=\(card)"
    }

    /// The picture of a new selection: ask now, so the answer is there before the note is
    /// done. A later selection replaces it.
    public func capture(_ c: RouterCapture) {
        generation += 1
        let mine = generation
        early?.cancel()
        earlyOutcome = nil
        sentChats = nil
        trace = nil
        shownGuess = nil
        held = nil
        stages = []
        // The latest messages read so far; the ones still loading may come before the call.
        let chats = messages?.fill(self.chats) ?? self.chats
        let (model, last, rules, ready, servers, clock) = (self.model, lastOpened, self.rules, messagesReady, self.servers, self.clock)
        let eval = evalSignals
        let hint = RouteSelection(jpeg: nil, appName: c.app, windowTitle: c.window, host: c.host, path: c.path, element: c.element,
                                  pickedBy: c.pickedBy, screenText: c.screenText)
        let picture = c
        early = Task.detached(priority: .userInitiated) {
            // What needs no search shows on the card at once. The answer after the searches (or
            // the model's) confirms or replaces it in place.
            let quick = RouteSignals.quick(hint, chats: chats, t3Chat: picture.shownChat)
            let guess = eval == nil ? quick.signals.localGuess().map(RouteAnswer.guess) : nil
            await MainActor.run { [weak self] in
                guard let self, self.generation == mine, let guess else { return }
                self.shownGuess = guess
                if !self.manual {
                    self.show(guess)
                    Router.log.note("local guess shown at once, sure=\(guess.isSure)")
                }
            }
            var s = hint
            let shrinking = ContinuousClock.now
            var found: RouteSignals.Found
            if let eval {
                s.jpeg = picture.jpeg
                found = RouteSignals.Found(signals: eval.signals, hard: nil)
            } else {
                async let signals = RouteSignals.find(hint, chats: chats, servers: servers, quick: quick)
                s.jpeg = picture.jpeg ?? picture.image.flatMap { DecisionClient.jpeg($0) }
                found = await signals
            }
            let jpeg = (ContinuousClock.now - shrinking).seconds
            await MainActor.run { [weak self] in if self?.generation == mine { self?.selection = s } }
            // Messages that came in meanwhile go to the call, and may link the page.
            var chats = chats
            if let ready, eval == nil {
                _ = await valueOf(ready, within: RouteMessages.wait)
                if let (filled, hosts) = await MainActor.run(body: { [weak self] in
                    self?.messages.map { ($0.fill(chats), $0.hosts(chats)) }
                }) {
                    chats = filled
                    found.signals.linked = RouteSignals.linked(hint, chats: chats, now: clock.now())
                    found.signals.host = RouteSignals.hosted(hint, hosts: hosts)
                }
            }
            Router.log.note("""
                messages \(chats.filter { !($0.lastMessage ?? "").isEmpty }.count) \
                of \(chats.filter { !$0.isNew }.count) linked=\(found.signals.linked?.count ?? 0) \
                host=\(found.signals.host?.count ?? 0)
                """)
            let names = eval?.names ?? RouteCaseSignals.inApp
            let sent = chats.map { c in var c = c; c.evidence = found.signals.evidence(for: c.key, using: names); return c }
            let trace = RouteTrace(selection: s, chats: chats, signals: found.signals, lastOpened: last,
                                   hard: found.hard != nil, rules: rules)
            let manual = await MainActor.run { [weak self] () -> Bool in
                guard let self, self.generation == mine else { return true }
                self.sentChats = sent
                self.trace = trace
                return self.manual
            }
            // A hard match or strong local evidence answers with no call. A chat chosen by hand
            // needs none.
            let outcome: Outcome
            let local = found.hard == nil && eval == nil ? found.signals.localGuess().flatMap { $0.sure ? $0 : nil } : nil
            if let hard = found.hard {
                outcome = .success(RouteAnswer(pick: hard, probabilities: [hard: 1], seconds: 0))
            } else if manual {
                return .failure(.notAnswered)
            } else if let local {
                outcome = .success(RouteAnswer.guess(local))
            } else {
                outcome = await model.outcome(s, chats: sent, lastOpened: last, now: clock.now())
            }
            await MainActor.run { [weak self] in
                guard let self, self.generation == mine else { return }
                self.earlyOutcome = outcome
                self.trace?.local = local != nil
                if case .success(let a) = outcome, found.hard == nil { self.trace?.answer = a }
                if found.hard == nil, local == nil { self.stages.append(("early", outcome)) }
                self.note(outcome, stage: "early", jpeg: jpeg, called: found.hard == nil && local == nil)
                if case .success(let a) = outcome, !self.manual { self.show(a) }
            }
            return outcome
        }
    }

    /// Eval: a capture with the case's picture and signals, in place of the searches, the
    /// messages and the answers with no call. The rest runs as in the app.
    @_spi(Eval) public func capture(_ c: RouterCapture, signals: RouteCaseSignals, evidence names: Set<String>) {
        evalSignals = (signals, names)
        capture(c)
    }

    /// Eval: waits for the answer before the note.
    @_spi(Eval) public func earlyAnswer() async {
        _ = await early?.value
    }

    /// At ⏎: the chat the selection goes to, or nil to leave it on the last opened chat. Takes
    /// at most `RouterRules.deadline` (on the session's clock). With a note, a call that was not
    /// sure asks once more.
    public func send(note: String) -> Task<String?, Never> {
        let comment = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let last = lastOpened
        guard !manual, let early else { return Task { nil } }
        let started = ContinuousClock.now
        let clock = self.clock
        let sure = earlyOutcome.flatMap { try? $0.get() }.map(\.isSure) ?? false
        // Ask again with the note when the early call was not sure (or is not back yet).
        var second: Task<Outcome, Never>?
        if !comment.isEmpty, !sure, var s = selection {
            s.comment = comment
            let (model, chats) = (self.model, sentChats ?? self.chats)
            second = Task.detached(priority: .userInitiated) { [weak self] in
                let outcome = await model.outcome(s, chats: chats, lastOpened: last, now: clock.now())
                await MainActor.run { [weak self] in
                    self?.stages.append(("comment", outcome))
                    self?.note(outcome, stage: "comment")
                    if case .success(let a) = outcome { self?.trace?.answer = a; self?.trace?.selection.comment = comment }
                    if case .success(let a) = outcome, self?.manual == false { self?.show(a) }
                }
                return outcome
            }
        }
        return Task { @MainActor in
            let deadline = ContinuousClock.now + RouterRules.deadline
            let left = { deadline - ContinuousClock.now }
            var answer: RouteAnswer?
            if let second, case .success(let a)? = await valueOf(second, within: left(), clock: clock) { answer = a }
            if answer == nil, case .success(let a)? = await valueOf(early, within: left(), clock: clock) { answer = a }
            // No answer in time: the guess the card shows, so the selection lands where it says.
            if answer == nil { answer = self.shownGuess }
            // Each answer went through `show`: the selection lands where the card says.
            answer = self.held ?? answer
            second?.cancel()
            early.cancel()
            let to = answer?.destination(lastOpened: last)
            if let answer, self.trace?.hard == false { self.trace?.answer = answer }
            self.trace?.selection.comment = comment
            let facts = answer.map { Self.verdictFacts($0, lastOpened: last) } ?? "no answer"
            Router.log.note("""
                verdict \(to == nil ? "stay" : "moved") \
                after \(Int((ContinuousClock.now - started).seconds * 1000)) ms \
                answered=\(answer != nil) to=\(Router.short(to ?? last)) \
                comment=\(!comment.isEmpty) \(facts)
                """)
            return to
        }
    }

    /// The selection landed in `destination`: the routing memory takes it, and the caller gets
    /// what to learn. A chat chosen by hand against a shown answer is a correction. Nil when
    /// nothing was captured or it already landed.
    public func landed(at destination: String, note: String? = nil) -> RouterLanding? {
        guard var t = trace, !learned else { return nil }
        learned = true
        if let note { t.selection.comment = note.trimmingCharacters(in: .whitespacesAndNewlines) }
        trace = t
        let routedTo = t.answer.map { $0.destination(lastOpened: lastOpened) ?? lastOpened }
        let kind: RouterLanding.Kind = !manual ? .accepted
            : (routedTo.map { $0 != destination } ?? false) ? .corrected : .chosen
        Router.log.note("""
            landed \(kind.rawValue) at=\(Router.short(destination)) \
            lastOpened=\(destination == self.lastOpened) \
            modelPick=\(Router.short(t.answer?.pick)) hard=\(t.hard) \
            local=\(t.local)
            """)
        RouteSignals.remember(t.selection, destination, corrected: kind == .corrected)
        // A new chat gets the model the answer chose with it, when the user did not choose by hand.
        let model = ChatKey.isNewChat(destination) && kind == .accepted && routedTo == destination
            ? t.answer.flatMap(model(for:)) : nil
        return RouterLanding(kind: kind, trace: t, model: model)
    }
    private var learned = false

    /// The model of the new chat an answer chose, from the user's rules; nil for the default.
    private func model(for answer: RouteAnswer) -> NewChatModel? {
        answer.model.flatMap { key in chats.first { $0.key == key }?.model }
    }

    /// The guess the card showed at once, before the searches and the call.
    private var shownGuess: RouteAnswer?
    /// The answer the card shows now (`RouterRules.hold`), and where the selection lands at ⏎.
    private var held: RouteAnswer?

    /// An answer came: it goes to the card unless the one there holds against it.
    private func show(_ a: RouteAnswer) {
        let next = RouterRules.hold(held, a, lastOpened: lastOpened)
        guard next == a else {
            Router.log.note("""
                card held pick=\(Router.short(next.pick)) \
                p=\(String(format: "%.2f", a.probabilities[next.pick] ?? 0)) \
                over pick=\(Router.short(a.pick)) \
                p=\(String(format: "%.2f", a.probabilities[a.pick] ?? 0))
                """)
            return
        }
        held = a
        state = Self.state(of: a, lastOpened: lastOpened, model: model(for: a), locked: manual)
        onState?(state)
    }

    /// What the card shows for an answer.
    nonisolated static func state(of a: RouteAnswer, lastOpened: String, model: NewChatModel?, locked: Bool) -> RouterState {
        if let to = a.destination(lastOpened: lastOpened) {
            return RouterState(target: to, kind: .move, band: a.isSure ? .high : .medium, locked: locked, model: model)
        }
        if let to = a.suggestion(lastOpened: lastOpened) {
            return RouterState(target: to, kind: .suggest, band: .low, locked: locked, model: model)
        }
        return RouterState(kind: .stay, band: a.isSure ? .high : .low, locked: locked)
    }

    /// How the destination was chosen, for the send log.
    public var how: String {
        if manual { return "chosen" }
        if trace?.hard == true { return "hard" }
        if trace?.local == true { return "local" }
        return trace?.answer == nil ? "stayed" : "model"
    }

    private func note(_ outcome: Outcome, stage: String, jpeg: Double? = nil, called: Bool = true) {
        switch outcome {
        case .success(let a):
            if called { onModelResult?(nil) }
            let top = a.ranked.prefix(3).map { String(format: "%.2f", $0.p) }.joined(separator: ",")
            let shrink = jpeg.map { "jpeg \(Int(($0 * 1000).rounded())) ms, " } ?? ""
            Router.log.note("""
                \(stage) \(Int(a.seconds * 1000)) ms top=\(top) \
                sure=\(a.isSure) tokens=\(a.inputTokens ?? -1) \
                (\(shrink)\(a.timing.summary))
                """)
            Router.log.note("\(stage) \(Self.verdictFacts(a, lastOpened: lastOpened))")
        case .failure(let f):
            onModelResult?(f)
            Router.log.note("\(stage) failed: \(f.description)")
        }
    }
}

/// Checks: the rule that keeps the card from changing for a weaker answer, as the card sees it.
@_spi(Checks) public enum RouterCheckRules {
    public static func hold(_ shown: RouteAnswer?, _ new: RouteAnswer, lastOpened: String) -> RouteAnswer {
        RouterRules.hold(shown, new, lastOpened: lastOpened)
    }
    public static func state(of a: RouteAnswer, lastOpened: String) -> RouterState {
        RouterSession.state(of: a, lastOpened: lastOpened, model: nil, locked: false)
    }
}
