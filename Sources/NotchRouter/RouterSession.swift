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
    /// The bundle id of the app in front, and the page's URL scheme when it is not http(s):
    /// matched against the chats' footprints (`RouteFootprints.match`).
    public var bundleID: String?
    public var scheme: String?
    /// The T3 chat the capture shows, when the caller can tell: a T3 Code window on the Mac, or a
    /// T3 chat on another client's screen. Any client sets it here (or in `init`). A hard match:
    /// the route goes to that chat with no call, when it is a candidate.
    public var shownChat: String?
    /// What a dev-instrumented app says about itself: a hard match when it names one chat.
    public var devContext: DevContext?
    public var sourceFile: String?
    /// The selected text, read on this device: matched against the chats' recent messages
    /// (`RouteOrigin`), never sent.
    public var pickedText: String?

    public init(image: CGImage? = nil, jpeg: Data? = nil, app: String? = nil, window: String? = nil, host: String? = nil,
                path: String? = nil, element: String? = nil, pickedBy: String? = nil, screenText: String? = nil,
                shownChat: String? = nil, devContext: DevContext? = nil, sourceFile: String? = nil,
                bundleID: String? = nil, scheme: String? = nil, pickedText: String? = nil) {
        self.image = image; self.jpeg = jpeg; self.app = app; self.window = window; self.host = host; self.path = path
        self.element = element; self.pickedBy = pickedBy; self.screenText = screenText; self.shownChat = shownChat
        self.devContext = devContext; self.sourceFile = sourceFile
        self.bundleID = bundleID; self.scheme = scheme; self.pickedText = pickedText
    }
}

/// What a session needs: the chat the selection goes to without routing, the candidates, and
/// the transports.
public struct RouterSetup {
    /// The last opened chat: where the selection goes unless routing moves it.
    public var lastOpened: String
    /// The chats (`Router.candidates`, last opened first, with their `projectKey`) and then the
    /// new chats (`NewChatOptions.make`).
    public var candidates: [RouteChat]
    /// The projects a note can name (`RouterIntent`), for "in <project>" and "new chat".
    public var projects: [RouterProject]
    public var model: any RouterModel
    /// The T3 servers, by environment id: for the messages and the searches.
    public var servers: [String: any RouterServer]
    /// The candidates' messages, kept across sessions by the caller. Nil: none are read.
    public var messages: RouteMessages?
    /// The user's rules, for the trace (the model has its own copy).
    public var rules: String
    public var clock: any RouterClock
    /// Which chat works on which app (`RouteFootprintIndex`), kept by the caller. Nil: no match.
    public var footprints: RouteFootprintIndex?

    public init(lastOpened: String, candidates: [RouteChat], projects: [RouterProject] = [], model: any RouterModel,
                servers: [String: any RouterServer] = [:], messages: RouteMessages? = nil, rules: String = "",
                clock: any RouterClock = SystemClock(), footprints: RouteFootprintIndex? = nil) {
        self.lastOpened = lastOpened; self.candidates = candidates; self.projects = projects; self.model = model
        self.servers = servers; self.messages = messages; self.rules = rules; self.clock = clock
        self.footprints = footprints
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
    /// Why the route, in short: `window` (the T3 Code window), `address` (its agent runs the
    /// page's server), `app` (it builds the app in front), `named` (its changes are on screen),
    /// `recent` (the latest of several chats on this app), `linked`, `last`, `corrected`, `port`,
    /// `project`, `cue` (the note said so), `note` or `model`. Nil with no route. Not shown.
    public var reason: String?

    public init(target: String? = nil, kind: Kind = .stay, band: Band = .low, locked: Bool = false, model: NewChatModel? = nil,
                reason: String? = nil) {
        self.target = target; self.kind = kind; self.band = band; self.locked = locked; self.model = model; self.reason = reason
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

/// The numbers of the rule that keeps the card still while the note is typed. Tuned on the
/// typing replay's tune half (scripts/route-eval/README.md, "Typing" and "Moves").
@_spi(Eval) public struct RouterTuning: Sendable {
    /// How long the note must rest before a local cue counts (`RouterIntent`).
    public var cuePause: Duration = .milliseconds(450)
    /// How long the note must rest before the model reads it.
    public var pause: Duration = .milliseconds(1200)
    /// Without a cue in the note, its answer changes the route only when it gives its place at
    /// least `noteBar`: the move level plus `noteLead` when it names the anchor's own pick or
    /// the anchor gave nothing, and more as the anchor was surer of another place, up to 1 at a
    /// sure anchor (which stays).
    public var noteLead = 0.1
    /// On this many answers in a row.
    public var noteReads = 1
    /// The most changes with no cue in the note, after the anchor.
    public var maxChanges = 1
    /// A note of fewer words changes nothing without a cue: it says too little.
    public var minWords = 4
    /// New or changed words needed before the model reads the note again in the same session.
    public var minWordDelta = 4
    /// The most model reads of the note in one session.
    public var maxNoteCalls = 3
    /// Minimum wait between consecutive model reads of the note.
    public var minNoteInterval: Duration = .seconds(4)
    public init() {}

    /// The note's bar against an anchor that gave `anchor` to another place than the note's:
    /// from the move level plus `noteLead` (no anchor) up to 1 at `sureAt`, in a straight line.
    public func noteBar(anchor: Double) -> Double {
        let base = min(RouterRules.threshold + noteLead, 1)
        return base + (1 - base) * min(max(anchor, 0) / RouterRules.sureAt, 1)
    }
}

/// Routing for one selection, from the click to ⏎.
///
/// The anchor: the route from the capture alone (app, window, page, picked element, picture, the
/// candidates' messages), asked at the click, before the first key of the note. It stays while
/// the note is typed. The note changes it only:
/// - when it says so in words (`RouterIntent`: a new chat, a chat by its title, a project by its
///   name, "this chat"), read at each pause, so a cue can change the route again;
/// - with no such words and at least `minWords` words, when the note's answer gives its place
///   at least `RouterTuning.noteBar`: above the anchor's move level, and more the surer the
///   anchor was of another place; at most `maxChanges` times.
/// The model reads the note only after a pause, and an answer for a note that has changed since
/// is dropped. A chat chosen by hand locks the route. ⏎ takes the route the card shows; it waits
/// only for the anchor when that is not back yet (a click with no card), never for the note.
@MainActor
public final class RouterSession {
    typealias Outcome = Result<RouteAnswer, RouteFailure>

    public let lastOpened: String
    private let chats: [RouteChat]
    private let projects: [RouterProject]
    private let model: any RouterModel
    private let servers: [String: any RouterServer]
    private let messages: RouteMessages?
    private let rules: String
    private let clock: any RouterClock
    private let footprints: RouteFootprintIndex?
    /// A chat was chosen by hand: no routing.
    public private(set) var manual = false
    /// The scores of the latest anchor and of the latest read of the note, for the prior.
    private var anchorScores: [String: Double] = [:]
    private var noteScores: [String: Double] = [:]
    /// The state as it changes, for the card. Not after a chat was chosen by hand.
    public var onState: ((RouterState) -> Void)?
    /// Each model call's result (nil: it answered), for the key's state in the settings.
    public var onModelResult: ((RouteFailure?) -> Void)?
    public private(set) var state = RouterState()
    /// What the router knows of each place for this selection, for the ⌘K list's order. Empty
    /// until the selection is captured; the scores come with the anchor and with each read of the
    /// note (`RouterPrior.merged`). It never changes the route the card shows.
    public private(set) var prior = RouterPrior()
    /// The prior as it changes.
    public var onPrior: ((RouterPrior) -> Void)?
    private var selection: RouteSelection?
    private var early: Task<Outcome, Never>?
    private var earlyOutcome: Outcome?
    private var generation = 0
    /// The candidate chats' latest messages are in (`RouteMessages.refresh`).
    private var messagesReady: Task<Void, Never>?
    /// The chats with this selection's evidence (`RouteSignals`), for the calls with the note.
    private var sentChats: [RouteChat]?
    /// What was found and answered for the selection, for learning and the send log.
    public private(set) var trace: RouteTrace?
    /// Eval: the case's signals in place of the searches, and no answer without a call.
    private var evalSignals: (signals: RouteCaseSignals, names: Set<String>)?
    /// Eval: each call's outcome, in order.
    @_spi(Eval) public private(set) var stages: [(stage: String, outcome: Result<RouteAnswer, RouteFailure>)] = []
    @_spi(Eval) public var tuning = RouterTuning()

    /// The answer the card shows now: the anchor, or what the note changed it to.
    private var shown: RouteAnswer?
    /// The guess the card showed at once, before the searches and the call.
    private var shownGuess: RouteAnswer?
    /// The note as it is now, and a count of its changes (an answer for an older one is dropped).
    private var note = ""
    private var noteVersion = 0
    /// The pause before the model reads the note.
    private var pending: Task<Void, Never>?
    /// The note's last answers that cleared the bar for another place: that place and how many in a row.
    private var streak: (land: String, count: Int)?
    /// Changes the note made with no cue.
    private var changes = 0
    /// Throttling for note model calls: last note sent to the model, how many note calls ran,
    /// when the last one ran, and whether rate limit / auth refusal stopped further calls.
    private var lastReadWords: [String] = []
    private var noteCalls = 0
    private var lastNoteCallAt: Date?
    private var modelBlocked = false
    /// The note's cue and the answer it shows; what the card showed before the cue.
    private var intent: RouterIntent.Found?
    private var beforeIntent: RouteAnswer??
    /// The note when the cue was found: while the note only grows past it, the cue stays.
    private var cueText = ""
    /// ⏎ was pressed: nothing changes after.
    private var sent = false

    public init?(_ setup: RouterSetup) {
        guard setup.candidates.count > 1 else { return nil }
        lastOpened = setup.lastOpened
        chats = setup.candidates
        projects = setup.projects
        model = setup.model
        servers = setup.servers
        messages = setup.messages
        rules = setup.rules
        clock = setup.clock
        footprints = setup.footprints
        // The chats' latest messages load while the keys are held (`RouteMessages`).
        messagesReady = messages?.refresh(chats, servers: servers)
        let real = (messages?.fill(chats) ?? chats).filter { !$0.isNew }
        let now = clock.now()
        func lastHour(_ d: Date?) -> Bool { d.map { now.timeIntervalSince($0) < 3600 } ?? false }
        Router.log.note("""
            session lastOpened=\(Router.short(lastOpened)) \
            listed=\(real.first?.key == lastOpened) candidates=\(real.count) \
            newChats=\(chats.count - real.count) projects=\(projects.count) \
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

    /// Select mode ended without ⏎: the calls are of no use.
    public func cancel() {
        early?.cancel()
        early = nil
        pending?.cancel()
        pending = nil
    }

    /// The chat was chosen by hand (the card's list, ⇥ or a cycle). It locks the route: the note
    /// changes nothing more. The selection's picture and signals are still kept, to learn from
    /// the choice; no new call is made.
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
        pending?.cancel()
        state.locked = true
    }
    private var chosenByHand: String?

    // MARK: - The capture

    /// For the log: the pick, whether it is the last opened chat, the last opened chat's score
    /// and rank, and what the card makes of it.
    /// Content origin (`RouteOrigin.match`), nil when no chat holds a token. The log gets counts
    /// and the best chat's id only.
    nonisolated static func origin(_ picked: RouteOrigin.Text, _ chats: [String: RouteOrigin.Text], log: Bool) -> [String: RouteOrigin.Hit]? {
        let t = ContinuousClock.now
        let hits = RouteOrigin.match(picked: picked, chats: chats)
        if log {
            let us = Int(((ContinuousClock.now - t) / .microseconds(1)).rounded())
            let best = hits.max { ($0.value.level, $0.value.runs, $0.value.score) < ($1.value.level, $1.value.runs, $1.value.score) }
            Router.log.note("""
                origin match \(us) us, tokens=\(picked.tokens.count) runs=\(picked.runs.count) indexed=\(chats.count) \
                holders=\(hits.count) best=\(Router.short(best?.key)) count=\(best?.value.count ?? 0) of=\(best?.value.of ?? 0) \
                shared=\(best?.value.runs ?? 0) level=\(best.map { "\($0.value.level)" } ?? "none")
                """)
        }
        return hits.isEmpty ? nil : hits
    }

    nonisolated static func verdictFacts(_ a: RouteAnswer, lastOpened: String) -> String {
        let p = a.probabilities[a.pick] ?? 0
        let lo = a.probabilities[lastOpened] ?? 0
        let rank = (a.ranked.firstIndex { $0.key == lastOpened }).map { String($0 + 1) } ?? "-"
        let card = a.destination(lastOpened: lastOpened) != nil ? "move"
            : a.suggestion(lastOpened: lastOpened) != nil ? "suggest" : a.pick == lastOpened ? "stay" : "below-suggest"
        return "pick=\(a.pick == lastOpened ? "lastOpened" : Router.short(a.pick)) p=\(String(format: "%.2f", p)) "
            + "lastOpenedP=\(String(format: "%.2f", lo)) lastOpenedRank=\(rank) options=\(a.probabilities.count) card=\(card)"
    }

    /// The picture of a new selection: ask now, so the anchor is there before the note. A later
    /// selection replaces it, and the note starts over.
    public func capture(_ c: RouterCapture) {
        generation += 1
        let mine = generation
        early?.cancel()
        pending?.cancel()
        earlyOutcome = nil
        sentChats = nil
        trace = nil
        shownGuess = nil
        shown = nil
        streak = nil
        changes = 0
        lastReadWords = []
        noteCalls = 0
        lastNoteCallAt = nil
        modelBlocked = false
        intent = nil
        beforeIntent = nil
        stages = []
        // The latest messages read so far; the ones still loading may come before the call.
        let chats = messages?.fill(self.chats) ?? self.chats
        let (model, last, rules, ready, servers, clock) = (self.model, lastOpened, self.rules, messagesReady, self.servers, self.clock)
        let eval = evalSignals
        // The candidates' footprints as they are now: the match runs off the main thread.
        let marks = footprints.map { index in chats.reduce(into: [String: RouteFootprint]()) { $0[$1.key] = index.footprints[$1.key] } }
        let hint = RouteSelection(jpeg: nil, appName: c.app, windowTitle: c.window, host: c.host, path: c.path, element: c.element,
                                  pickedBy: c.pickedBy, screenText: c.screenText, devContext: c.devContext,
                                  sourceFile: c.sourceFile, pickedText: c.pickedText)
        let picture = c
        // The candidates' message tokens and runs read so far, for content origin; read again
        // after the loads still going.
        let originNow = messages?.origin(chats)
        anchorScores = [:]
        noteScores = [:]
        setPrior(RouterPrior())
        early = Task.detached(priority: .userInitiated) {
            // The routing memory is read here, off the main thread.
            let chosen = RouterPrior.chosen(for: hint)
            // What needs no search shows on the card at once. The answer after the searches (or
            // the model's) confirms or replaces it in place.
            var quick = RouteSignals.quick(hint, chats: chats, t3Chat: picture.shownChat)
            if let marks, eval == nil {
                let t = ContinuousClock.now
                let hits = RouteFootprints.match(hint, bundle: picture.bundleID, scheme: picture.scheme, footprints: marks, now: clock.now())
                quick.signals.footprint = hits.isEmpty ? nil : hits
                let us = Int(((ContinuousClock.now - t) / .microseconds(1)).rounded())
                Router.log.note("""
                    footprint match \(us) us, footprints=\(marks.count) \
                    strong=\(hits.values.filter { $0.level == .strong }.count) \
                    medium=\(hits.values.filter { $0.level == .medium }.count)
                    """)
            }
            let picked = RouteOrigin.Text(hint.pickedText ?? "")
            if eval == nil, let originNow { quick.signals.origin = Self.origin(picked, originNow, log: false) }
            let guess = eval == nil ? quick.signals.localGuess().map(RouteAnswer.guess) : nil
            await MainActor.run { [weak self] in
                guard let self, self.generation == mine else { return }
                self.setPrior(RouterPrior(scores: self.prior.scores, chosen: chosen))
                guard let guess else { return }
                self.shownGuess = guess
                if self.showAnchor(guess) { Router.log.note("local guess shown at once, sure=\(guess.isSure)") }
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
                if let (filled, hosts, origin) = await MainActor.run(body: { [weak self] in
                    self?.messages.map { ($0.fill(chats), $0.hosts(chats), $0.origin(chats)) }
                }) {
                    chats = filled
                    found.signals.linked = RouteSignals.linked(hint, chats: chats, now: clock.now())
                    found.signals.host = RouteSignals.hosted(hint, hosts: hosts)
                    found.signals.origin = Self.origin(picked, origin, log: true)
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
                if case .success(var a) = outcome {
                    a.reason = a.reason ?? (found.hard != nil ? "window" : found.signals.reason(for: a.pick))
                    self.showAnchor(a)
                }
                // A note typed before the anchor came is read now.
                if !self.note.isEmpty { self.noteChanged(self.note, force: true) }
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

    /// Eval: waits for the anchor.
    @_spi(Eval) public func earlyAnswer() async {
        _ = await early?.value
    }

    /// The anchor (the local guess, then the answer to the capture) goes to the card unless the
    /// one there holds against it (`RouterRules.hold`), and only until the note changed the
    /// route. True when the card took it.
    @discardableResult
    private func showAnchor(_ a: RouteAnswer) -> Bool {
        guard !manual, !sent, changes == 0 else { return false }
        // The list's prior is the anchor's chances, also when the card holds an earlier pick.
        anchorScores = RouterPrior.scores(of: a)
        setPrior(RouterPrior(scores: RouterPrior.merged(anchorScores, noteScores), chosen: prior.chosen))
        // While a cue shows its chat, the anchor waits behind it, for when the cue goes.
        let base = intent == nil ? shown : (beforeIntent ?? nil)
        let next = RouterRules.hold(base, a, lastOpened: lastOpened)
        guard next == a else {
            Router.log.note("""
                card held pick=\(Router.short(next.pick)) \
                p=\(String(format: "%.2f", a.probabilities[next.pick] ?? 0)) \
                over pick=\(Router.short(a.pick)) \
                p=\(String(format: "%.2f", a.probabilities[a.pick] ?? 0))
                """)
            return false
        }
        if intent != nil { beforeIntent = .some(a); return false }
        show(a)
        return true
    }

    // MARK: - The note

    /// The note changed. After a pause its cue ("new chat", "the … thread", "in <project>") counts,
    /// and the model reads it. Read on the whole text at a pause, a cue does not come and go as
    /// the words after it are typed.
    public func noteChanged(_ text: String) { noteChanged(text, force: false) }

    private func noteChanged(_ text: String, force: Bool) {
        guard !manual, !sent, force || text != note else { return }
        note = text
        noteVersion += 1
        pending?.cancel()
        pending = nil
        // Deleted: a cue goes at once. Else the cue runs after `cuePause` and the model after `pause`.
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { readCue(text); return }
        let version = noteVersion, pick = generation, clock = self.clock
        let cuePause = min(tuning.cuePause, tuning.pause)
        let extraPause = tuning.pause - cuePause
        pending = Task { [weak self] in
            do { try await clock.sleep(for: cuePause) } catch { return }
            guard let self, self.applyCueIfCurrent(text, version: version, pick: pick) else { return }
            if extraPause > .zero {
                do { try await clock.sleep(for: extraPause) } catch { return }
            }
            await self.paused(text, version: version, pick: pick)
        }
    }

    private func applyCueIfCurrent(_ text: String, version: Int, pick: Int) -> Bool {
        guard pick == generation, version == noteVersion, !manual, !sent else { return false }
        readCue(text)
        return true
    }

    /// Eval: waits for the read of the note after its pause.
    @_spi(Eval) public func settle() async {
        while let task = pending {
            await task.value
            if pending == task { pending = nil }
        }
    }

    /// The note rested: the model reads it when its answer may still change the route and enough
    /// new words arrived since the last read. `pick` is the capture the note was typed for: after
    /// a new one, this read says nothing, and the new anchor has the same note read again.
    private func paused(_ text: String, version: Int, pick: Int) async {
        guard pick == generation, version == noteVersion, !manual, !sent else { return }
        // The note is weighed against the anchor: before it is back, only a cue counts. It is
        // read again when the anchor comes.
        guard intent == nil, earlyOutcome != nil, mayChange, !modelBlocked,
              noteCalls < tuning.maxNoteCalls, let s = selection else { return }
        let words = Self.normalizedWords(text)
        guard words.count >= tuning.minWords, enoughNoteChange(words) else { return }
        // "Should I send this?" says nothing about where it goes: no read, the anchor stays.
        guard RouterIntent.carriesRoute(text) else {
            Router.log.note("note not read: no word that names a place, words=\(words.count)")
            return
        }
        if let lastAt = lastNoteCallAt {
            let elapsed = clock.now().timeIntervalSince(lastAt)
            let interval = tuning.minNoteInterval.seconds
            if elapsed < interval {
                let wait = interval - max(elapsed, 0)
                do { try await clock.sleep(for: .milliseconds(Int((wait * 1000).rounded()))) } catch { return }
                guard pick == generation, version == noteVersion, !manual, !sent, intent == nil, mayChange, !modelBlocked,
                      noteCalls < tuning.maxNoteCalls else { return }
            }
        }
        noteCalls += 1
        lastReadWords = words
        lastNoteCallAt = clock.now()
        var with = s
        with.comment = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let (model, chats, last, now) = (self.model, sentChats ?? self.chats, lastOpened, clock.now())
        let outcome = await Task.detached(priority: .userInitiated) {
            await model.outcome(with, chats: chats, lastOpened: last, now: now)
        }.value
        // The answer was about a pick that is gone, and so are its counts.
        guard pick == generation else { return }
        stages.append(("note", outcome))
        note(outcome, stage: "note")
        // An answer for an older note, or after ⏎, is dropped: a newer one replaces it.
        guard version == noteVersion, !manual, !sent, intent == nil, case .success(let a) = outcome else { return }
        // The list's prior takes the note's chances too, also when they do not clear the bar: with
        // no capture they are all the list has. The card's route is `weigh`'s alone.
        noteScores = RouterPrior.scores(of: a)
        setPrior(RouterPrior(scores: RouterPrior.merged(anchorScores, noteScores), chosen: prior.chosen))
        weigh(a)
    }

    private func enoughNoteChange(_ words: [String]) -> Bool {
        guard !lastReadWords.isEmpty else { return true }
        let common = zip(lastReadWords, words).prefix { $0 == $1 }.count
        let delta = (lastReadWords.count - common) + (words.count - common)
        return delta >= tuning.minWordDelta
    }

    private static func normalizedWords(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map { $0.lowercased() }
    }

    /// Whether an answer to the note may still change the route with no cue.
    private var mayChange: Bool {
        guard changes < tuning.maxChanges else { return false }
        // A sure anchor (a hard match, strong local evidence, or the model at 0.9 or more) stays.
        if let a = anchor, a.isSure { return false }
        return true
    }

    /// The answer that set the card before the note changed it: the anchor.
    private var anchor: RouteAnswer? { changes == 0 ? (beforeIntent ?? shown) : anchorAnswer }
    private var anchorAnswer: RouteAnswer?

    /// Where an answer sends the selection.
    private func land(_ a: RouteAnswer?) -> String { a?.destination(lastOpened: lastOpened) ?? lastOpened }

    /// An answer to the note with no cue in it: it replaces the card's route only when it gives
    /// its place at least the bar (`RouterTuning.noteBar`) on `noteReads` answers in a row.
    private func weigh(_ a: RouteAnswer) {
        let now = land(shown), next = land(a)
        guard next != now else { streak = nil; return }
        let bar = noteBar(to: next), p = a.probabilities[next] ?? 0
        streak = p >= bar ? (next, streak?.land == next ? (streak?.count ?? 0) + 1 : 1) : nil
        guard (streak?.count ?? 0) >= tuning.noteReads else { return }
        if changes == 0 { anchorAnswer = shown }
        changes += 1
        streak = nil
        Router.log.note("note moved bar=\(String(format: "%.2f", bar)) to=\(Router.short(next)) \(Self.verdictFacts(a, lastOpened: lastOpened))")
        var a = a
        a.reason = "note"
        show(a)
    }

    /// The bar for a note's answer that sends the selection to `next`: the anchor's confidence
    /// counts against it only when the anchor picked another place.
    private func noteBar(to next: String) -> Double {
        guard let a = anchor, a.pick != next else { return tuning.noteBar(anchor: 0) }
        return tuning.noteBar(anchor: a.probabilities[a.pick] ?? 0)
    }

    /// The cue in the note, if any: it shows its chat at once. When the cue goes again (the words
    /// were deleted), the card goes back to what it showed before.
    private func readCue(_ text: String) {
        let current = land(beforeIntent ?? shown)
        let found = RouterIntent.find(text, chats: sentChats ?? chats, projects: projects, current: current, lastOpened: lastOpened)
        // "start a new thread" then "… for this": the words after a cue do not take it back; only
        // deleting them does, or another cue.
        if found == nil, intent != nil, text.hasPrefix(cueText) { return }
        if found != nil { cueText = text.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard found != intent else { return }
        if intent == nil { beforeIntent = .some(shown) }
        intent = found
        guard let found else {
            let back = beforeIntent ?? nil
            beforeIntent = nil
            Router.log.note("note cue gone, back to=\(Router.short(land(back)))")
            if let back { show(back) } else { show(nil) }
            return
        }
        let key: String
        switch found {
        case .chat(let k): key = k
        case .newChat(let p): key = ChatKey.newChat(project: p)
        }
        Router.log.note("note cue \(found.kind) to=\(Router.short(key)) lastOpened=\(key == lastOpened)")
        var cue = RouteAnswer(pick: key, probabilities: [key: 1], seconds: 0)
        cue.reason = "cue"
        show(cue)
    }

    // MARK: - ⏎

    /// At ⏎: the chat the selection goes to, or nil to leave it on the last opened chat: the
    /// route the card shows. It waits (at most `RouterRules.deadline`, on the session's clock)
    /// only for the anchor when it is not back yet and the note set nothing; a note's answer
    /// that comes after is dropped.
    public func send(note: String) -> Task<String?, Never> {
        let comment = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let last = lastOpened
        guard !manual, let early else { sent = true; return Task { nil } }
        sent = true
        pending?.cancel()
        pending = nil
        let started = ContinuousClock.now
        let clock = self.clock
        let waits = earlyOutcome == nil && intent == nil && changes == 0
        return Task { @MainActor in
            var answer = self.shown
            if waits {
                if case .success(let a)? = await valueOf(early, within: RouterRules.deadline, clock: clock) {
                    answer = RouterRules.hold(self.shown, a, lastOpened: last)
                } else {
                    answer = self.shown ?? self.shownGuess
                }
                early.cancel()
            }
            let to = answer?.destination(lastOpened: last)
            if let answer, self.trace?.hard == false { self.trace?.answer = answer }
            self.trace?.selection.comment = comment
            let facts = answer.map { Self.verdictFacts($0, lastOpened: last) } ?? "no answer"
            Router.log.note("""
                verdict \(to == nil ? "stay" : "moved") \
                after \(Int((ContinuousClock.now - started).seconds * 1000)) ms \
                waited=\(waits) answered=\(answer != nil) to=\(Router.short(to ?? last)) \
                comment=\(!comment.isEmpty) noteChanges=\(self.changes) cue=\(self.intent != nil) \(facts)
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
            routed=\(Router.short(routedTo)) lastOpened=\(destination == self.lastOpened) \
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

    private func setPrior(_ p: RouterPrior) {
        guard p != prior else { return }
        prior = p
        onPrior?(p)
    }

    /// The card shows `a` (nil: nothing).
    private func show(_ a: RouteAnswer?) {
        shown = a
        let next = a.map { Self.state(of: $0, lastOpened: lastOpened, model: model(for: $0), locked: manual) } ?? RouterState(locked: manual)
        guard next != state else { return }
        state = next
        onState?(state)
    }

    /// What the card shows for an answer.
    nonisolated static func state(of a: RouteAnswer, lastOpened: String, model: NewChatModel?, locked: Bool) -> RouterState {
        if let to = a.destination(lastOpened: lastOpened) {
            return RouterState(target: to, kind: .move, band: a.isSure ? .high : .medium, locked: locked, model: model, reason: a.reason)
        }
        if let to = a.suggestion(lastOpened: lastOpened) {
            return RouterState(target: to, kind: .suggest, band: .low, locked: locked, model: model, reason: a.reason)
        }
        return RouterState(kind: .stay, band: a.isSure ? .high : .low, locked: locked, reason: a.reason)
    }

    /// How the destination was chosen, for the send log.
    public var how: String {
        if manual { return "chosen" }
        if intent != nil { return "cue" }
        if changes > 0 { return "note" }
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
            switch f {
            case .http(429, _), .refused:
                modelBlocked = true
            default:
                break
            }
            onModelResult?(f)
            Router.log.note("\(stage) failed: \(f.description)")
        }
    }

    // MARK: - Eval

    /// Eval: the model's answer to the capture with this note, as a pause makes it, with no
    /// change to the card. The typing replay collects them once per note prefix.
    @_spi(Eval) public func answer(note text: String) async -> Result<RouteAnswer, RouteFailure>? {
        guard var s = selection else { return nil }
        s.comment = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let (model, chats, last, now) = (self.model, sentChats ?? self.chats, lastOpened, clock.now())
        return await Task.detached { await model.outcome(s, chats: chats, lastOpened: last, now: now) }.value
    }
}

extension RouterIntent.Found {
    var kind: String {
        switch self {
        case .chat: return "chat"
        case .newChat: return "new-chat"
        }
    }
}

/// Checks: the rule that keeps the card from changing for a weaker anchor answer, as the card sees it.
@_spi(Checks) public enum RouterCheckRules {
    public static func hold(_ shown: RouteAnswer?, _ new: RouteAnswer, lastOpened: String) -> RouteAnswer {
        RouterRules.hold(shown, new, lastOpened: lastOpened)
    }
    public static var sureAt: Double { RouterRules.sureAt }
    public static func state(of a: RouteAnswer, lastOpened: String) -> RouterState {
        RouterSession.state(of: a, lastOpened: lastOpened, model: nil, locked: false)
    }
}

/// The router's view of the candidates for one selection, for a list to choose from: the chances
/// per place (a chat, or a new chat in a project, its models folded into one), and the chats
/// chosen by hand before for the same place.
public struct RouterPrior: Equatable, Sendable {
    /// Per place, the higher of the anchor's chance and the latest note read's (`RouterSession`).
    /// No capture: the note's alone.
    public var scores: [String: Double] = [:]
    public var chosen: Set<String> = []

    public init(scores: [String: Double] = [:], chosen: Set<String> = []) {
        self.scores = scores
        self.chosen = chosen
    }

    /// An answer's chances per place, with a new chat's models folded into one.
    static func scores(of a: RouteAnswer) -> [String: Double] { scores(a.probabilities) }

    /// Chances per place: chats and new chats (`new:<project>`), a new chat's models
    /// (`new:<project>~<n>`) added into one.
    public static func scores(_ probabilities: [String: Double]) -> [String: Double] {
        var out: [String: Double] = [:]
        for (k, p) in probabilities { out[ChatKey.withoutModel(k), default: 0] += p }
        return out
    }

    /// The anchor's and the note's chances, the higher one per place: a place either read gave
    /// a good chance stays near the top of the list while the note is typed.
    static func merged(_ anchor: [String: Double], _ note: [String: Double]) -> [String: Double] {
        anchor.merging(note) { max($0, $1) }
    }

    /// The chat the user moved a selection to by hand from this place, and the chat the last
    /// selection from it went to (`RouteSignals`).
    public static func chosen(for s: RouteSelection) -> Set<String> {
        guard let place = RouteSignals.place(of: s) else { return [] }
        return Set([RouteSignals.corrections()[place], RouteSignals.lastPicks()[place]].compactMap { $0 }
            .filter { !ChatKey.isNewChat($0) })
    }
}
