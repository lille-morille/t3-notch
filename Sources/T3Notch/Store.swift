import AppKit
import ApplicationServices
import Foundation
import Observation

/// What the overlay knows about T3: the local server over one WebSocket, plus each
/// environment it links to (`LinkedEnvironment`) over that environment's own WebSocket.
///
/// Chats and projects from all of them share one list. Their keys are `ChatKey.make(env, id)`,
/// and every row carries `key`, `environmentId` and, for a linked environment,
/// `environmentLabel`.
@Observable
@MainActor
final class Store {
    enum Connection: Hashable {
        case t3NotRunning
        case connecting
        case connected
        case failed(String)
    }

    struct ProtocolBreak: Equatable {
        let reason: String
        let logFile: URL
        let serverVersion: String
    }

    struct PendingRequest: Equatable {
        let id: String
        let kind: String
        let blocking: Bool
        /// The `approval_request` or `user_input_request` turn item, when it has arrived.
        let item: JSON?
    }

    private(set) var connection: Connection = .t3NotRunning
    private(set) var protocolBreak: ProtocolBreak?
    private(set) var runtime: T3Runtime?
    private(set) var environmentId: String?
    private(set) var environmentLabel: String?

    /// Active (non-archived) thread shells of every environment, by `ChatKey.make(env, id)`. A reader
    /// depends on every change to any chat (`shellVersion`). Busy agents change their chats
    /// several times a second, so what shows only the focused chat reads `targetThread`, which
    /// changes only with that chat (`targetRevision`).
    var threads: [String: JSON] {
        access(keyPath: \.shellVersion)
        return rows
    }
    @ObservationIgnored private var rows: [String: JSON] = [:]
    /// Bumped when the focused chat's row changes.
    private var targetRevision = 0

    /// Every change to `rows` goes through here or `setRows`, and bumps `shellVersion` after.
    /// A child chat that asks for you marks its parent (`ChildWaits`).
    private func setRow(_ key: String, _ row: JSON?) {
        let old = rows[key]
        putRow(key, row.map { childWaits.decorate(key, $0) })
        if childWaits.note(key, old: old, new: row, in: rows) { applyChildWaits() }
    }

    /// Marks again the rows whose child waits changed.
    private func applyChildWaits() {
        for key in childWaits.rollUp(rows) { if let row = rows[key] { putRow(key, childWaits.decorate(key, row)) } }
    }

    private func putRow(_ key: String, _ row: JSON?) {
        if (rows[key] == nil) != (row == nil), let env = key.split(separator: "/").first {
            rowCounts[String(env), default: 0] += row == nil ? -1 : 1
        }
        rows[key] = row
        routeIndex.set(key, row)
        routeFootprintsSoon()
        if key == focusedThreadId { targetRevision &+= 1 }
        let now = Date().timeIntervalSince1970 * 1000
        updateWaiting(key, row, now: now)
        noteSnooze(key, row, now: now)
        if lastOpenedKnown {
            let at = row.flatMap(Self.openedAt)
            if let at, at > lastOpened?.at ?? .distantPast { lastOpened = (key, at) }
            // The newest one went back or away: look through all again when asked.
            else if lastOpened?.id == key, at != lastOpened?.at { lastOpenedKnown = false }
        }
    }

    private func setRows(_ new: [String: JSON]) {
        childWaits = ChildWaits(new)
        rows = new
        for key in childWaits.rollUp(new) { if let row = new[key] { rows[key] = childWaits.decorate(key, row) } }
        routeIndex.reset(rows)
        routeFootprintsSoon()
        rowCounts = [:]
        for key in new.keys { if let env = key.split(separator: "/").first { rowCounts[String(env), default: 0] += 1 } }
        targetRevision &+= 1
        let now = Date().timeIntervalSince1970 * 1000
        let waits = Set(rows.compactMap { Self.waits($0.value, now: now) ? $0.key : nil })
        if waits != waitingKeys {
            waitingKeys = waits
            waitingRevision &+= 1
        }
        snoozeEnds = rows.compactMapValues { $0["snoozedUntil"].epochMs.flatMap { $0 > now ? $0 : nil } }
        scheduleSnoozeTimer()
        lastOpenedKnown = false
    }

    /// The child chats that ask for you, rolled up to their parents, kept with each change to `rows`.
    @ObservationIgnored private var childWaits = ChildWaits([:])

    /// The chat to open for a row: for a chat that waits only because a child chat asks, that child.
    func chatToOpen(_ key: String) -> String {
        guard let row = rows[key], Self.waitsViaChild(row), let child = row[ChildWaits.childField].string,
              rows[child] != nil else { return key }
        return child
    }

    /// The chat's state comes from a child chat that asks, not from its own request.
    static func waitsViaChild(_ t: JSON) -> Bool {
        let state = chatState(t)
        guard t[ChildWaits.requestField].string != nil, state == .approval || state == .input else { return false }
        var own = t
        if case .object(var o) = t { o[ChildWaits.requestField] = nil; own = .object(o) }
        return chatState(own) != state
    }

    private func updateWaiting(_ key: String, _ row: JSON?, now: Double) {
        let waits = row.map { Self.waits($0, now: now) } ?? false
        if waits != waitingKeys.contains(key) {
            if waits { waitingKeys.insert(key) } else { waitingKeys.remove(key) }
            waitingRevision &+= 1
        }
    }

    // MARK: Snoozes that end

    /// When each chat's snooze ends, in ms, for the chats snoozed now, kept with each change to
    /// `rows`. A snooze ends with no change to the row, so one timer fires at the next end and
    /// takes the chat back into the ear's count, the counts and the list's active part
    /// (`snoozesEnded`), as T3's `useSnoozeWakeClock` does. No polling.
    @ObservationIgnored private var snoozeEnds: [String: Double] = [:]
    @ObservationIgnored private var snoozeTimer: Timer?
    @ObservationIgnored private var snoozeTimerAt: Double?
    /// When the snooze timer fires next, in ms; nil for none.
    var snoozeTimerAtForCheck: Double? { snoozeTimer?.isValid == true ? snoozeTimerAt : nil }

    private func noteSnooze(_ key: String, _ row: JSON?, now: Double) {
        let end = row?["snoozedUntil"].epochMs.flatMap { $0 > now ? $0 : nil }
        let old = snoozeEnds[key]
        guard old != end else { return }
        snoozeEnds[key] = end
        if let end, end < snoozeTimerAt ?? .infinity { scheduleSnoozeTimer() }
        else if old != nil, old == snoozeTimerAt { scheduleSnoozeTimer() }
    }

    private func scheduleSnoozeTimer() {
        snoozeTimer?.invalidate()
        snoozeTimer = nil
        snoozeTimerAt = snoozeEnds.values.min()
        guard let next = snoozeTimerAt else { return }
        let timer = Timer(fire: Date(timeIntervalSince1970: next / 1000 + 0.05), interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.snoozesEnded() }
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        snoozeTimer = timer
    }

    /// The snoozes that have ended: their chats count again. Also after sleep, when the timer
    /// may fire late.
    func snoozesEnded() {
        let now = Date().timeIntervalSince1970 * 1000
        let ended = snoozeEnds.filter { $0.value <= now }.map(\.key)
        for key in ended {
            snoozeEnds[key] = nil
            updateWaiting(key, rows[key], now: now)
        }
        if !ended.isEmpty { shellVersion &+= 1 }
        scheduleSnoozeTimer()
    }

    /// What routing reads of each chat, kept with each change to `rows`.
    @ObservationIgnored private(set) var routeIndex = RouteIndex()
    /// Routing's caches (`routeCandidates`, `routeNewChats`), each with what it was made from.
    @ObservationIgnored var routeLatestCache: (revision: Int, keys: [String])?
    @ObservationIgnored var routeChatsCache: (version: Int, lastOpened: String, until: Double, chats: [RouteChat])?
    /// Each candidate chat's latest message, which the shell rows no longer carry (`RouteMessages`).
    @ObservationIgnored let routeMessages = RouteMessages()
    /// Which chat works on which app (`RouteFootprintIndex`), kept on disk with mode 600.
    @ObservationIgnored let routeFootprints = RouteFootprintIndex(file: FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/T3Notch/route-footprints.json"))
    /// The next footprint refresh after a change of the chats (`routeFootprintsSoon`).
    @ObservationIgnored var footprintRefresh: Task<Void, Never>?
    @ObservationIgnored var projectActivityCache: (revision: Int, latest: [String: Double])?
    @ObservationIgnored var rulesNameCache: (rules: String, names: [String: Bool]) = ("", [:])
    /// The new-chat picker's rows, with what they were made from (`newChatPickerRows`).
    @ObservationIgnored var newChatPickerCache: (version: Int, query: String, ranking: NewChatRanking, rows: [JSON])?

    /// How many rows each environment has, kept with each change to `rows`.
    @ObservationIgnored private var rowCounts: [String: Int] = [:]

    /// The environment has chats loaded. Not observed: read it after reading `threads`.
    func hasRows(in environmentId: String) -> Bool { rowCounts[environmentId, default: 0] > 0 }

    /// The chats that wait for an approval or an answer, kept with each change to `rows`.
    @ObservationIgnored private var waitingKeys: Set<String> = []
    /// Bumped when `waitingKeys` changes, so its readers do not depend on every other chat.
    private var waitingRevision = 0

    /// A chat of the list that waits for a blocking approval or answer.
    /// It waits for your answer or approval, as T3's sidebar shows it, and shows in its lists.
    static func waits(_ t: JSON, now: Double = Date().timeIntervalSince1970 * 1000) -> Bool {
        let state = chatState(t)
        return (state == .approval || state == .input) && shown(t, now: now)
    }

    /// Projects of every environment, by `ChatKey.make(env, id)`.
    private(set) var projects: [String: JSON] = [:]

    /// The environments the local one links to, by environment id.
    private(set) var linked: [String: LinkedEnvironment] = [:]

    /// The key of the project a thread row belongs to.
    static func projectKey(for thread: JSON) -> String {
        ChatKey.make(thread["environmentId"].string ?? "", thread["projectId"].string ?? "")
    }

    /// The chat prompts go to (its `key`), picked in the ⌘K list. There is no default: with none
    /// (or once it is archived or deleted), opening the island shows the list. Kept across
    /// launches. A value without "/" is a thread id from before linked environments, on the
    /// local server; `loadEnvironmentId` turns it into a key.
    var focusedThreadId: String? = Store.demo ? nil : UserDefaults.standard.string(forKey: "focusedThreadId") {
        didSet {
            if !Store.demo, !Store.readOnly { UserDefaults.standard.set(focusedThreadId, forKey: "focusedThreadId") }
            setFocusedAt(Date())
            syncThreadSubscription()
            // A chat picked here is opened for T3 too. A chat that follows T3 is not sent back.
            if !followingT3, focusedThreadId != oldValue { reportOpenToT3() }
            if focusedThreadId != oldValue { onFocusChange?(focusedThreadId) }
            if let key = focusedThreadId { markShown(key) }
        }
    }
    /// When the focused chat was chosen, to compare with chats opened in T3 itself: now for a
    /// choice in the island, the T3 open time when `focusLastOpened` follows T3.
    private var focusedAt = UserDefaults.standard.object(forKey: "focusedAt") as? Date ?? .distantPast
    private func setFocusedAt(_ date: Date) {
        focusedAt = date
        if !Store.demo, !Store.readOnly { UserDefaults.standard.set(date, forKey: "focusedAt") }
    }

    /// The chat opened most recently in T3 (`opens.openedAt`, epoch ms), if T3 reports it.
    /// Kept with each change to `rows`, as T3 sends a shell for each change to any chat.
    private var lastOpenedInT3: (id: String, at: Date)? {
        if !lastOpenedKnown {
            lastOpened = nil
            for (id, t) in rows {
                guard let at = Self.openedAt(t) else { continue }
                if lastOpened.map({ at > $0.at }) ?? true { lastOpened = (id, at) }
            }
            lastOpenedKnown = true
        }
        return lastOpened
    }
    @ObservationIgnored private var lastOpened: (id: String, at: Date)?
    @ObservationIgnored private var lastOpenedKnown = false

    /// When T3 last opened this chat, for a chat that is not archived or deleted.
    private static func openedAt(_ t: JSON) -> Date? {
        guard t["archivedAt"].isNull, t["deletedAt"].isNull, case .number(let ms) = t["opens"]["openedAt"] else { return nil }
        return Date(timeIntervalSince1970: ms / 1000)
    }

    /// The focused chat and the chat opened last in T3 are one and the same. This is the T3
    /// side: the chat opened last in T3 becomes the focused chat, unless a chat was picked in
    /// the island after that. `reportOpenToT3` is the other side.
    ///
    /// Does nothing while the island holds work for the focused chat (`holdsTarget`), so a
    /// prompt in the making is not sent to another chat. The island calls this again when it
    /// shows and hides.
    ///
    /// T3 moves a chat's `openedAt` at most once in 10 minutes (`THREAD_OPEN_DEDUPE_MS`), and
    /// sends nothing for an open inside that time. So a switch back to a chat that was opened
    /// less than 10 minutes before is not seen here.
    func focusLastOpened() {
        guard holdsTarget?() != true else { return }
        // T3's window is the nearer sign: its title changes with every chat, while an open is
        // recorded once in 10 minutes.
        let newest = [lastOpenedInT3, shownInT3].compactMap { $0 }.max { $0.at < $1.at }
        // A new chat waiting to be made is a choice like a chat, also before T3 lists its project.
        guard let opened = newest, opened.at > focusedAt || (targetThreadId == nil && !ChatKey.isNewChat(focusedThreadId)),
              opened.id != focusedThreadId else { return }
        followingT3 = true
        focusedThreadId = opened.id
        followingT3 = false
        // Following T3 is not a choice made now: a chat opened in T3 later, or found in a
        // later part of the launch snapshot, must still win.
        setFocusedAt(opened.at)
    }

    // MARK: T3's window

    /// The chat that T3's window shows, read from its title, and when it came there.
    private var shownInT3: (id: String, at: Date)?
    /// The chat T3's window shows now, as far as its title says.
    var chatShownInT3: String? { shownInT3?.id }
    private var t3WindowTitle: String?
    /// The last title that named no chat, and the chats' version it was looked up in.
    @ObservationIgnored private var unmatchedT3Title: (title: String, version: Int)?
    private var t3WindowTimer: Timer?
    private var readingT3Window = false

    private var watchingT3Window = false
    /// T3's window app, looked up once for each server: the lookup asks Launch Services.
    @ObservationIgnored private var t3AppCache: (runtime: T3Runtime, app: NSRunningApplication)?

    /// T3's window app, if it runs.
    var t3App: NSRunningApplication? {
        guard let runtime else { return nil }
        if let c = t3AppCache, c.runtime == runtime, !c.app.isTerminated { return c.app }
        guard let app = runtime.app else { return nil }
        t3AppCache = (runtime, app)
        return app
    }

    /// Reads the title of T3's window twice a second while T3 is the app in front, and once
    /// when it leaves the front. T3 names the open chat there (`resolveWindowTitle` in
    /// `apps/web/src/branding.logic.ts`: "Project / Chat", or "Chat"), so the island follows
    /// every chat you open in T3, at once. Behind other apps the title does not change, so
    /// there is nothing to read. Needs Accessibility.
    func watchT3Window() {
        guard !watchingT3Window, !Store.demo else { return }
        watchingT3Window = true
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didDeactivateApplicationNotification,
                     NSWorkspace.screensDidWakeNotification, NSWorkspace.screensDidSleepNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                // The app that comes to the front, as `frontmostApplication` can lag behind.
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                let front = note.name == NSWorkspace.didActivateApplicationNotification ? app?.processIdentifier : nil
                let name = note.name
                MainActor.assumeIsolated {
                    if name == NSWorkspace.screensDidSleepNotification { self?.screensAsleep = true }
                    if name == NSWorkspace.screensDidWakeNotification { self?.screensAsleep = false }
                    self?.updateT3WindowTimer(front: front)
                }
            }
        }
        updateT3WindowTimer()
    }

    /// NSWorkspace cannot be asked whether the screens sleep: this keeps its last word.
    @ObservationIgnored private var screensAsleep = false

    private func updateT3WindowTimer(front activated: pid_t? = nil) {
        let front = activated ?? NSWorkspace.shared.frontmostApplication?.processIdentifier
        let t3 = t3App?.processIdentifier
        let wanted = t3 != nil && front == t3 && !screensAsleep
        if wanted, t3WindowTimer == nil {
            let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.readT3Window() }
            }
            timer.tolerance = 0.1
            RunLoop.main.add(timer, forMode: .common)
            t3WindowTimer = timer
        } else if !wanted, let timer = t3WindowTimer {
            timer.invalidate()
            t3WindowTimer = nil
        }
        // A chat opened just before T3 left the front.
        readT3Window()
    }

    private func readT3Window() {
        guard !readingT3Window, let pid = t3App?.processIdentifier, Permission.accessibility.isGranted
        else { return }
        readingT3Window = true
        // Off the main thread: an app that hangs must not hold the island.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.3)
            var window: CFTypeRef?, value: CFTypeRef?
            var title: String?
            if AXUIElementCopyAttributeValue(app, kAXMainWindowAttribute as CFString, &window) == .success,
               let window, CFGetTypeID(window) == AXUIElementGetTypeID(),
               AXUIElementCopyAttributeValue(window as! AXUIElement, kAXTitleAttribute as CFString, &value) == .success {
                title = value as? String
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.readingT3Window = false
                    if let title { self?.noticeT3Window(title) }
                }
            }
        }
    }

    /// T3's window has a new title: follow the chat it names. A title that stays is no news,
    /// so a chat picked in the island is not undone before T3 shows it.
    private func noticeT3Window(_ title: String) {
        guard title != t3WindowTitle else { return }
        // A title that names no chat yet is looked up again once the chats change: they may
        // still be loading.
        if let miss = unmatchedT3Title, miss.title == title, miss.version == shellVersion { return }
        guard let key = chat(named: title) else {
            unmatchedT3Title = (title, shellVersion)
            return
        }
        unmatchedT3Title = nil
        t3WindowTitle = title
        shownInT3 = (key, Date())
        focusLastOpened()
    }

    /// The chat a T3 window title names: the title is the chat's own, or ends in " / " and the
    /// chat's title after the project's. A match with the project beats one without. Two
    /// chats that match equally well name no chat: a guess could send to the wrong one.
    /// `chat(named:in:projectTitle:)` from the title index, with no pass through every chat.
    /// Reads the chats (observed).
    func chat(named title: String) -> String? {
        access(keyPath: \.shellVersion)
        return routeIndex.chat(named: title) { [self] key in projectTitle(for: rows[key]) }
    }

    static func chat(named title: String, in threads: [String: JSON], projectTitle: (JSON) -> String?) -> String? {
        var best: (key: String, score: Int)?
        var tied = false
        for (key, t) in threads {
            // Most chats fail this cheap test: the window title ends in the chat's title.
            guard let raw = t["title"].string, let last = raw.last(where: { !$0.unicodeScalars.allSatisfy(CharacterSet.whitespaces.contains) }), title.last == last,
                  t["archivedAt"].isNull, t["deletedAt"].isNull else { continue }
            let name = raw.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, title.hasSuffix(name) else { continue }
            let project = projectTitle(t)?.trimmingCharacters(in: .whitespaces) ?? ""
            let score: Int
            if !project.isEmpty, title == "\(project) / \(name)" { score = 2 }
            else if title == name || title.hasSuffix(" / \(name)") { score = 1 }
            else { continue }
            if let b = best, score <= b.score { tied = tied || score == b.score; continue }
            best = (key, score)
            tied = false
        }
        return tied ? nil : best?.key
    }

    /// Set by the island: true while it holds a draft, selections, a running select mode, or
    /// a message that is on its way to T3.
    var holdsTarget: (() -> Bool)?
    /// Another chat is the focused one: the island changes to that chat's draft.
    var onFocusChange: ((String?) -> Void)?

    /// A message can go to this chat now.
    func canReach(_ key: String) -> Bool {
        Store.demo || target(of: key) != nil
            || newChatProject(key).flatMap { rpc(for: $0["environmentId"].string)?.isOpen } == true
    }

    /// Select mode runs. T3 comes to the front when it shows a chat, so a chat chosen there (⇥ on
    /// routing's chip, the card's list) would take the keyboard from the comment card, and the
    /// card would close with the note. The chat is reported to T3 when select mode ends.
    var holdsT3Opens = false {
        didSet { if !holdsT3Opens, openWaits { openWaits = false; reportOpenToT3() } }
    }
    private var openWaits = false
    /// `--select-route-tab`: the chat reported to T3 as opened, also on fake chats.
    var onReportOpenForCheck: ((String) -> Void)?

    /// True while `focusLastOpened` sets the focused chat.
    private var followingT3 = false
    private var openReport: Task<Void, Never>?
    /// Chats this app reported to T3 as opened, each until shortly after T3 answered, with
    /// the time the report left.
    private var ownOpens: [String: Date] = [:]

    /// The island side: tells T3 that the focused chat was opened (`thread.visit` with
    /// `opened`, as T3 sends when a chat is opened there), so it is T3's last opened chat too.
    /// The read mark stays where it is. Waits a moment first: ⇥ through the chats in select
    /// mode reports only the chat it stops on. A failure is silent and is not sent again.
    private func reportOpenToT3() {
        openReport?.cancel()
        guard !Store.readOnly, let id = focusedThreadId else { return }
        openReport = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, let self, self.targetThreadId == id else { return }
            if self.holdsT3Opens { self.openWaits = true; return }
            self.onReportOpenForCheck?(id)
            // The chat's own server hears of it: a linked environment for a chat that lives there.
            guard !Store.demo, let thread = self.threads[id], let target = self.target else { return }
            // `visitedAt` is the read mark. Send back the one T3 has, so the chat stays unread
            // or read as it was. A chat with none gets the mark T3 itself sets on an open.
            let visitedAt = thread["lastVisitedAt"].string ?? thread["updatedAt"].string
                ?? Self.visitStamp.string(from: Date())
            let sent = Date()
            // T3 records nothing for a chat that it opened less than 10 minutes before, so
            // such a report brings no open to know as our own. The 30 seconds allow for the
            // time the report takes.
            if case .number(let ms) = thread["opens"]["openedAt"],
               sent.timeIntervalSince1970 * 1000 - ms < 9.5 * 60 * 1000 {
                self.ownOpens[id] = nil
            } else {
                self.ownOpens[id] = sent
            }
            // Not part of this task: a later pick cancels the wait above, not a sent report.
            Task { [weak self] in
                _ = try? await target.rpc.call("orchestration.dispatchCommand", [
                    "type": "thread.visit",
                    "commandId": .string(UUID().uuidString.lowercased()),
                    "threadId": .string(target.threadId),
                    "visitedAt": .string(visitedAt),
                    "opened": true,
                ])
                // T3's window shows the chat too, and stays where it is.
                // Only when this is still the island's chat: an old answer must not undo a newer pick.
                if self?.targetThreadId == id { self?.showInT3(id) }
                // T3's record of this open comes with the answer.
                try? await Task.sleep(for: .seconds(2))
                if self?.ownOpens[id] == sent { self?.ownOpens[id] = nil }
            }
        }
    }

    /// T3 recorded an open of a chat. For an open that this app reported, a chat picked in the
    /// island since then is still the newer choice. Every other open is followed.
    private func noticeOpen(id: String, at openedAt: JSON?) {
        if ownOpens.removeValue(forKey: id) != nil {
            if id != focusedThreadId, case .number(let ms)? = openedAt {
                setFocusedAt(max(focusedAt, Date(timeIntervalSince1970: ms / 1000)))
            }
            return
        }
        focusLastOpened()
    }

    /// T3's `IsoDateTime`, with milliseconds like JavaScript's `toISOString`.
    nonisolated(unsafe) private static let visitStamp: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    // MARK: - Demo mode (`T3Notch --demo`, see Demo.swift)

    /// Demo mode: no T3 connection; a script feeds fake chats in and receives sends.
    nonisolated(unsafe) static var demo = false
    /// The live check (`--composer-live`): connects with the saved tokens and changes nothing,
    /// in T3 or on disk. No token is minted, no pairing asked for, no file written.
    nonisolated(unsafe) static var readOnly = false
    var onDemoSend: ((String, Bool, Int) -> Void)?
    var onDemoRespond: ((String) -> Void)?
    /// Takes the answers in place of T3; false makes them fail to send.
    var onDemoAnswer: (([String: JSON]) -> Bool)?

    func demoConnect() { connection = .connected; environmentId = "demo" }
    func demoApply(_ item: JSON, environmentId: String = "demo", label: String? = nil) {
        applyShell(item, environmentId: environmentId, label: label)
    }
    func demoSetRequestItem(_ requestId: String, _ item: JSON) { requestItems[requestId] = item }

    // The subscribed thread's live detail. `subscribedThreadId` is a key.
    private(set) var subscribedThreadId: String?
    private var threadStreamId: String?
    private var threadStreamRpc: RPCClient?
    private var shellStreamId: String?
    private(set) var messages: [String: JSON] = [:] { didSet { transcriptVersion &+= 1 } }
    private(set) var runtimeRequests: [String: JSON] = [:]
    private(set) var requestItems: [String: JSON] = [:]

    /// Thread the user sent to from the overlay and is waiting on, for the re-show on completion.
    private(set) var awaitingThreadId: String?
    var lastSendError: String?
    /// A short line from a `/` command, shown for a moment (`showNotice`).
    var notice: String?
    /// Chats whose next message starts a fresh session (`/clear`), by key.
    var freshArms: Set<String> = []
    /// The records of the pull requests picked with `#`, by context id, for `contextRecords`.
    var pullRequestRecords: [String: JSON] = [:]
    /// A run started from the overlay finished and the overlay hasn't been opened since.
    private(set) var unseenReply = false
    /// The chat whose run ended unseen: the focus can move on before you look.
    private(set) var unseenReplyKey: String?
    func markReplySeen() {
        unseenReply = false; unseenReplyKey = nil; doneElsewhere = []
        if let key = focusedThreadId { markShown(key) }
    }

    /// When the island last showed each chat, in ms. The island leaves T3's read mark as it
    /// was (`reportOpenToT3`), so it keeps its own for the list's check mark (`finishedUnseen`).
    /// Not kept across launches.
    private(set) var shownInIsland: [String: Double] = [:]

    func markShown(_ key: String) { shownInIsland[key] = Date().timeIntervalSince1970 * 1000 }

    /// T3's `hasUnseenCompletion`, the sidebar's "Done": the latest run ended well after T3 last
    /// showed the chat (`lastVisitedAt`) and after the island did (`shownAt`). A chat T3 never
    /// showed is not unread. An older server sends no end time: T3 takes `updatedAt` then.
    static func finishedUnseen(_ t: JSON, shownAt: Double?) -> Bool {
        let status = t["status"].string ?? ""
        guard !["interrupted", "cancelled"].contains(status) else { return false }
        let ended: Double?
        if let o = t.object, let at = o["latestRunCompletedAt"] { ended = at.epochMs }
        else { ended = ["idle", "completed", "interrupted", "failed", "cancelled", "rolled_back"].contains(status) ? t["updatedAt"].epochMs : nil }
        guard let ended, t["lastVisitedAt"].string != nil else { return false }
        guard let seen = t["lastVisitedAt"].epochMs else { return true }
        return ended > max(seen, shownAt ?? 0)
    }

    /// The status shown by the dot next to the notch while the overlay is hidden. `needsYou`:
    /// a chat waits for your approval, or other chats wait for you. `broken`: T3 sent what this
    /// app cannot read (`protocolBreak`), a fault of the app, not a request.
    enum Indicator: Equatable { case hidden, idle, running, awaitingInput, needsYou, broken, failed, done }

    /// Kept, not computed on each read: views of it then redraw only when it changes, and not
    /// on every change to any chat (`trackIndicator`).
    private(set) var indicator: Indicator = .idle

    /// How many chats wait for your answer or approval, the focused one too. Kept as
    /// `indicator` is.
    private(set) var waitingCount = 0

    /// Works the indicator and the count out again after each change to what they read.
    private func trackIndicator() {
        let (now, count) = withObservationTracking { (computeIndicator(), waiting.count) } onChange: { [weak self] in
            Task { @MainActor in self?.trackIndicator() }
        }
        if now != indicator { indicator = now }
        if count != waitingCount { waitingCount = count }
    }

    /// A chat of the list finished a run (it ended or was stopped, not failed). Its key.
    var onChatFinished: ((String) -> Void)?

    private func computeIndicator() -> Indicator {
        // Always at least a grey dot, so the overlay can be opened with the mouse.
        guard connection == .connected, targetThread != nil else { return protocolBreak != nil ? .broken : .idle }
        let state = targetState
        if state == .input { return .awaitingInput }
        if state == .approval { return .needsYou }
        if protocolBreak != nil { return .broken }
        // Another chat waits for you: that weighs more than this chat's run.
        if !waitingElsewhere.isEmpty { return .needsYou }
        if let own = Self.indicator(for: state, targetThread) { return own }
        if unseenReply || !doneElsewhere.isEmpty { return .done }
        return .idle
    }

    /// The focused chat's own state, for the island's header: no other chat's wait and no
    /// protocol break, which the island shows on rows of their own.
    var targetIndicator: Indicator {
        guard connection == .connected, targetThread != nil else { return .idle }
        let state = targetState
        if state == .input { return .awaitingInput }
        if state == .approval { return .needsYou }
        if let own = Self.indicator(for: state, targetThread) { return own }
        if unseenReply, unseenReplyKey == nil || unseenReplyKey == targetThreadId { return .done }
        return .idle
    }

    /// The focused chat's state (`chatState`).
    var targetState: ChatState? { targetThread.flatMap(Self.chatState) }

    /// The dot for a chat's work or failure, from `chatState`: working and setting up run, as
    /// does waiting on another chat inside the turn (T3's window title says "Working" then); a
    /// failure is red. A usage limit or a guest's request has no colour of its own: the words
    /// say it (`dotCause`).
    static func indicator(for state: ChatState?, _ t: JSON?) -> Indicator? {
        switch state {
        case .preparing, .working: .running
        case .waiting: t?["blockedOnThreadWait"].bool == true ? .running : nil
        case .failed: .failed
        default: nil
        }
    }

    /// What the dot says, in words, and the chat it is about.
    struct DotCause: Equatable {
        let words: String
        /// The chat the words name, if one.
        var key: String?
    }

    /// The dot's state in words: one cause, the one that makes the dot what it is. Read only
    /// while the pointer is on the ear or the island shows it, so it may read every chat.
    func dotCause() -> DotCause {
        let target = targetThreadId
        switch indicator {
        case .hidden, .idle:
            switch connection {
            case .t3NotRunning: return DotCause(words: "T3 is not running")
            case .connecting: return DotCause(words: "Connecting to T3")
            case .failed: return DotCause(words: "Can't reach T3")
            case .connected:
                guard target != nil else { return DotCause(words: "No chat chosen") }
                switch targetState {
                case .limited: return DotCause(words: "Usage limit reached: \(title(target))", key: target)
                case .request: return DotCause(words: "Guest request: \(title(target))", key: target)
                default: return DotCause(words: "Idle: \(title(target))", key: target)
                }
            }
        case .broken:
            return DotCause(words: "T3 protocol changed")
        case .awaitingInput, .needsYou:
            // The count beside the dot is this number: the words say what it counts.
if waitingCount >= 2 { return DotCause(words: "\(waitingCount) chats wait for you") }
            if let target, let state = targetState, state == .input || state == .approval {
                return DotCause(words: "\(state == .input ? "Question" : "Approve"): \(title(target))", key: target)
            }
            return elsewhereCause() ?? DotCause(words: "A chat waits for you")
        case .running:
            return DotCause(words: "Working: \(title(target))", key: target)
        case .failed:
            return DotCause(words: "Failed: \(title(target))", key: target)
        case .done:
            if unseenReply { return DotCause(words: "Done: \(title(unseenReplyKey ?? target))", key: unseenReplyKey ?? target) }
if doneElsewhere.count >= 2 { return DotCause(words: "\(doneElsewhere.count) chats are done") }
            let key = doneElsewhere.first
            return DotCause(words: "Done: \(title(key))", key: key)
        }
    }

    /// The other chats that wait for you, in words, for the island's marked row: the one chat
    /// ("Approve: …"), or how many there are. Nil for none.
    func elsewhereCause() -> DotCause? {
        let others = waitingElsewhere
        guard let key = Self.newest(others, in: threads) else { return nil }
        if others.count >= 2 { return DotCause(words: "\(others.count) other chats wait for you") }
        return DotCause(words: "\(asks(key)): \(title(key))", key: key)
    }

    /// A chat's title for the dot's words.
    private func title(_ key: String?) -> String {
        let t = key.flatMap { threads[$0]?["title"].string }?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return t.isEmpty ? "Untitled chat" : t
    }

    /// What a waiting chat asks of you: an answer or an approval.
    func asks(_ key: String) -> String {
        threads[key].map(Self.chatState) == .input ? "Question" : "Approve"
    }

    /// The other chats of the list by state, for the island's top row (`HeaderCounts`): what
    /// `chatState` says, for chats `shown` in T3's lists. Questions and approvals are the chats
    /// of `waiting` (the ear's count), less the focused one and `leaving`, the chat the island's
    /// elsewhere row already names. Counted once per change of the chat list, only while the
    /// island shows it.
    struct ChatCounts: Equatable {
        var working = 0, question = 0, approve = 0, failed = 0
    }

    @ObservationIgnored private var countsCache: (version: Int, target: String?, leaving: String?, waiting: Int, counts: ChatCounts)?

    func otherCounts(leaving: String? = nil) -> ChatCounts {
        let target = targetThreadId, others = waitingElsewhere
        if let c = countsCache, c.version == shellVersion, c.target == target, c.leaving == leaving, c.waiting == waitingRevision { return c.counts }
        var counts = ChatCounts()
        let waits = Set(others)
        let now = Date().timeIntervalSince1970 * 1000
        for (key, t) in threads where key != target && key != leaving {
            if waits.contains(key) {
                if asks(key) == "Question" { counts.question += 1 } else { counts.approve += 1 }
                continue
            }
            guard Self.shown(t, now: now) else { continue }
            switch Self.chatState(t) {
            case .preparing, .working: counts.working += 1
            case .failed: counts.failed += 1
            default: break
            }
        }
        countsCache = (shellVersion, target, leaving, waitingRevision, counts)
        return counts
    }

    // MARK: - A chat's state: T3's one rule

    /// A chat's state as T3's sidebar row shows it. Every place in the app that shows a chat's
    /// state reads `chatState`: the rows of the list of chats, the top row's counts, the ear's
    /// count and dot, the elsewhere row and the hover words. So they can not differ.
    enum ChatState: Equatable {
        case approval, input, request, waiting, preparing, working, limited, failed
    }

    /// T3's `resolveSidebarRowStatus` on `presentThreadShell` (T3 `4f7c529`): nil is T3's
    /// "ready", a chat with no state to show. A usage limit is "limited", not a failure, also
    /// once seen; a failure shows until T3 has shown the chat after it (`hasUnseenRunFailure`).
    /// A child chat's approval or question counts as the parent's own (`ChildWaits`).
    static func chatState(_ t: JSON) -> ChatState? {
        let request = t["pendingRuntimeRequest"], child = t[ChildWaits.requestField].string
        let kind = request.object != nil ? request["kind"].string : nil
        // `hasPendingApprovals`: not a question and not a sign-in refresh.
        let approval = request.object != nil && kind != "user_input" && kind != "auth_refresh"
        if approval || child == "approval" { return .approval }
        // `hasPendingUserInput`: async questions too, and a wait only you can end.
        if kind == "user_input" || ChildWaits.waitsOnUser(t) || child == "user_input" { return .input }
        if (t["pendingGuestMessageCount"].double ?? 0) > 0 { return .request }
        let status = t["status"].string ?? ""
        // `shellRuntime`: background work the agent waits on parks the run at idle.
        let tasks = t["pendingBackgroundTasks"].array ?? []
        let parked = status != "failed" && tasks.contains {
            $0["awaited"].bool == true || ["subagent", "background_task"].contains($0["kind"].string ?? "")
        }
        // A chat that never ran has no runtime. (A row without the field, from a check, has run.)
        if case .null? = t.object?["latestRunId"], !parked { return nil }
        let runtime = parked ? "idle" : (t["activityRunStatus"].string ?? status)
        switch runtime {
        case "running" where t["blockedOnThreadWait"].bool == true: return .waiting
        case "preparing": return .preparing
        case "queued", "starting", "running", "waiting": return .working
        case "idle": return .waiting
        case "failed":
            if t["lastErrorClass"].string == "usage_limit" { return .limited }
            guard status == "failed" else { return .failed }
            return unseenFailure(t) ? .failed : nil
        default: return nil
        }
    }

    /// T3's `hasUnseenRunFailure`: the failed run ended after T3 last showed the chat. An older
    /// server sends no end time: T3 takes the row's `updatedAt` then (`presentThreadShell`).
    private static func unseenFailure(_ t: JSON) -> Bool {
        guard let seen = t["lastVisitedAt"].epochMs else { return true }
        let ended = t.object?["latestRunCompletedAt"] == nil ? t["updatedAt"].epochMs : t["latestRunCompletedAt"].epochMs
        let failedAt = ended ?? t["latestRunStartedAt"].epochMs ?? t["latestRunRequestedAt"].epochMs
        return failedAt.map { $0 > seen } ?? true
    }

    /// The chat shows in T3's pinned or active list: a top-level chat (`listed`), not settled
    /// and not snoozed (`resolveSidebarThreadSection`). The counts and the ear count only
    /// these; the list of chats shows the others too, below.
    static func shown(_ t: JSON, now: Double) -> Bool {
        listed(t) && isActiveRow(t, now: now)
    }

    /// Not settled or snoozed, as T3's sidebar: settled is `settledOverride` "settled" (the
    /// server's auto-settle sets it too); a snooze ends at its time, or early when the chat
    /// raises its hand (`effectiveSnoozed`).
    static func isActiveRow(_ t: JSON, now: Double) -> Bool {
        if t["settledOverride"].string == "settled" { return false }
        return !snoozed(t, now: now)
    }

    /// T3's `effectiveSnoozed` with `threadRaisedHandWhileSnoozed`: an approval, a guest, a
    /// question newer than the snooze, a child chat that asks, or a failure after it ends the
    /// snooze early.
    private static func snoozed(_ t: JSON, now: Double) -> Bool {
        guard let until = t["snoozedUntil"].epochMs, until > now else { return false }
        let request = t["pendingRuntimeRequest"], snoozedAt = t["snoozedAt"].epochMs
        let question = request.object != nil && request["kind"].string == "user_input"
        if request.object != nil, !question { return false }
        if question || ChildWaits.waitsOnUser(t) {
            // `pendingUserInputAt`: the newest of the question and each wait only you can end.
            let waits = (t["pendingBackgroundTasks"].array ?? []).filter { $0["needsUserAction"].bool == true }
            let asked = (waits.compactMap { $0["needsUserActionAt"].epochMs } + [question ? request["createdAt"].epochMs : nil].compactMap { $0 }).max()
            guard let snoozedAt, let asked, asked <= snoozedAt else { return false }
        }
        if t[ChildWaits.requestField].string != nil { return false }
        if (t["pendingGuestMessageCount"].double ?? 0) > 0 { return false }
        let runtime = t["activityRunStatus"].string ?? t["status"].string
        if runtime == "failed" {
            guard let snoozedAt else { return false }
            let failedAt = t["status"].string == "failed" ? t["latestRunCompletedAt"].epochMs : t["updatedAt"].epochMs
            if failedAt.map({ $0 > snoozedAt }) ?? false { return false }
        }
        return true
    }

    /// The chat of `keys` that changed last.
    static func newest(_ keys: [String], in rows: [String: JSON]) -> String? {
        keys.max { (rows[$0]?["updatedAt"].string ?? "", $0) < (rows[$1]?["updatedAt"].string ?? "", $1) }
    }

    /// Other chats that wait for an approval or an answer, in no set order.
    var waitingElsewhere: [String] {
        let target = targetThreadId
        return waiting.filter { $0 != target }
    }

    /// The chats of the chat list (`sidebarThreads`) that wait for an approval or an answer.
    /// It needs no sort, so it costs little on each change.
    var waiting: [String] {
        _ = waitingRevision
        return Array(waitingKeys)
    }

    /// Other chats that got a message from the island and have finished since.
    private(set) var doneElsewhere: Set<String> = []
    /// Chats that got a message from the island and still run.
    @ObservationIgnored private var sentTo: Set<String> = []
    /// Another chat waits for you. The island goes to it when it holds no work.
    var onAttentionElsewhere: ((String) -> Void)?

    /// Makes this chat the focused one because it asks for you, or the child chat that asks
    /// (`chatToOpen`). T3's window stays as it is.
    func focusForAttention(_ key: String) {
        followingT3 = true
        focusedThreadId = chatToOpen(key)
        followingT3 = false
    }

    /// Fired when the overlay should show itself without focus (run finished or needs you).
    var onAttentionNeeded: ((AttentionReason) -> Void)?
    enum AttentionReason { case finished, needsYou }

    let rpc = RPCClient()
    private var presenceTimer: Timer?
    private var reconnectTask: Task<Void, Never>?
    /// Counts connection attempts and their ends: a step of an older attempt changes nothing.
    @ObservationIgnored private var attempt = 0

    /// `runtime` is for tests; the app finds it in `checkPresence`.
    init(runtime: T3Runtime? = nil) {
        self.runtime = runtime
        rpc.onClose = { [weak self] reason in self?.socketClosed(reason) }
        rpc.onProtocolError = { [weak self] reason, raw in self?.reportProtocolBreak(reason, raw: raw) }
        trackIndicator()
    }

    // MARK: - Presence and connection

    /// Watches `server-runtime.json` and connects while T3 runs.
    func start() {
        guard !Store.demo else { return }
        ProjectIcons.shared.store = self
        checkPresence()
        // A socket to another machine is dead after sleep, and says so only 40 s later.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.linked.values.forEach { $0.reconnectNow(reason: "wake") }
                self?.snoozesEnded()
            }
        }
        presenceTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkPresence() }
        }
        presenceTimer?.tolerance = 1
    }

    private func checkPresence() {
        let now = T3Runtime.current()
        if now == nil {
            if runtime != nil { disconnect(); forgetEverything(); connection = .t3NotRunning }
            runtime = nil
            return
        }
        watchT3Window()
        if now != runtime || (connection != .connected && connection != .connecting && reconnectTask == nil) {
            // Another T3 (a different server) has other chats and other links.
            if runtime != nil, now != runtime { disconnect(); forgetEverything() }
            runtime = now
            if case .failed = connection, reconnectTask != nil { return }
            connect()
        }
    }

    func reconnectNow() {
        disconnect()
        connect()
    }

    /// The token for the local socket; `true` when T3 rejected the saved one. A test gives its own.
    @ObservationIgnored var localToken: (_ rejected: Bool) async throws -> String = { rejected in
        if rejected { Auth.clear(); return try await Auth.issueToken() }
        if let token = Auth.storedToken() { return token }
        do { return try await Auth.issueToken() } catch {
            // No CLI to mint a token with a new scope (T3's desktop app is gone, as on a server
            // running `t3 serve`): keep the old token, without it.
            guard let old = Auth.savedToken() else { throw error }
            return old
        }
    }

    private func connect() {
        guard let runtime else { return }
        // This is the reconnect: a waiting one would close the socket this one opens.
        reconnectTask?.cancel(); reconnectTask = nil
        disconnect()
        let mine = attempt
        connection = .connecting
        // After each wait: a later attempt, a disconnect or a lost socket ended this one.
        Task {
            do {
                var used = try await localToken(false)
                guard mine == attempt else { return }
                do {
                    try await rpc.connect(httpBase: runtime.httpBase, token: used)
                } catch AppError.auth where mine == attempt {
                    // Expired or revoked: mint a fresh token once.
                    used = try await localToken(true)
                    guard mine == attempt else { return }
                    try await rpc.connect(httpBase: runtime.httpBase, token: used)
                }
                guard mine == attempt else { return }
                connection = .connected
                Self.logScopes("this Mac", base: runtime.httpBase, token: used)
                await loadEnvironmentId(runtime)
                guard mine == attempt else { return }
                // The models a new chat can get from the routing rules, before the first selection.
                if let env = environmentId { loadRouteModels(env) }
                subscribeShell()
                await refreshLinkedEnvironments()
                guard mine == attempt else { return }
                watchLinks()
            } catch where mine != attempt {
                return
            } catch let error as AppError {
                if case .protocolMismatch(let s) = error { reportProtocolBreak(s, raw: s) }
                fail(error.description)
            } catch {
                fail(error.localizedDescription)
            }
        }
    }

    private func fail(_ reason: String) {
        connection = .failed(reason)
        scheduleReconnect()
    }

    private func scheduleReconnect() {
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, let self else { return }
            self.reconnectTask = nil
            if self.runtime != nil { self.connect() }
        }
    }

    private func disconnect() {
        attempt += 1
        linkWatchTask?.cancel(); linkWatchTask = nil
        rpc.close()
        shellStreamId = nil
        if threadStreamRpc === rpc { threadStreamId = nil; threadStreamRpc = nil; subscribedThreadId = nil }
        // A snapshot that was only partly in must not end by its timer.
        if let env = environmentId { snapshotEndTasks.removeValue(forKey: env)?.cancel() }
        // The chats stay in the list while the socket comes back: the next shell snapshot
        // replaces them (`markStale`). Linked environments keep their own sockets; they need
        // the local server only to pair.
    }

    /// Closes the linked environments and empties the list: T3 quit, or another T3 runs now.
    private func forgetEverything() {
        for env in linked.values { env.stop() }
        linked = [:]
        missedLinkPolls = [:]
        stale = [:]
        snapshotHasThreads = []
        setRows([:])
        projects = [:]
        shellVersion &+= 1
    }

    private func socketClosed(_ reason: String) {
        shellStreamId = nil
        if threadStreamRpc === rpc { threadStreamId = nil; threadStreamRpc = nil; subscribedThreadId = nil }
        guard runtime != nil, reason != "closed" else { return }
        attempt += 1
        fail(reason)
    }

    private func loadEnvironmentId(_ runtime: T3Runtime) async {
        let url = runtime.httpBase.appendingPathComponent(".well-known/t3/environment")
        let mine = attempt
        let answer = try? await URLSession.shared.data(from: url)
        guard mine == attempt else { return }
        if let (data, _) = answer, let json = try? JSON.parse(data) {
            environmentId = json["environmentId"].string ?? json["id"].string ?? json["environment"]["id"].string
            environmentLabel = json["label"].string.flatMap { $0.isEmpty ? nil : $0 }
        }
        // A chat picked before linked environments is a bare thread id on this server.
        if let env = environmentId, let old = focusedThreadId, !old.contains("/") {
            focusedThreadId = ChatKey.make(env, old)
        }
    }

    // MARK: - Linked environments

    private var linkWatchTask: Task<Void, Never>?
    /// Consecutive `peerLinks.names` polls that omitted a linked environment. A single transient
    /// miss (e.g. while the local T3 reloads links) must not wipe its chats and disk cache.
    @ObservationIgnored private var missedLinkPolls: [String: Int] = [:]

    /// T3 sends no event when a link is added or removed, so read the links again now and then.
    private func watchLinks() {
        linkWatchTask?.cancel()
        linkWatchTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled, let self, self.rpc.isOpen else { return }
                await self.refreshLinkedEnvironments()
            }
        }
    }

    /// Reads which environments the local one links to (`peerLinks.names`) and connects to each
    /// new one; closes those no longer linked. Older servers lack the method: then none.
    func refreshLinkedEnvironments() async {
        guard rpc.isOpen, !Store.demo else { return }
        let mine = attempt
        guard let result = try? await rpc.call("peerLinks.names", [:]), mine == attempt, let links = result["links"].array else { return }
        var seen = Set<String>()
        for link in links {
            guard let id = link["environmentId"].string, id != environmentId else { continue }
            seen.insert(id)
            missedLinkPolls[id] = nil
            let label = link["label"].string ?? id
            if let env = linked[id] { env.label = label; continue }
            let env = LinkedEnvironment(id: id, label: label)
            env.requestPairing = { [weak self] id in
                guard let self else { throw AppError.rpc("closed") }
                return try await self.requestPairing(id)
            }
            env.onConnected = { [weak self] env in
                self?.subscribeShell(of: env)
                self?.loadRouteModels(env.id)
                Store.logScopes(env.label, base: env.httpBase, token: env.token)
            }
            env.onDisconnected = { [weak self] env in self?.environmentClosed(env) }
            env.rpc.onProtocolError = { [weak self] reason, raw in self?.reportProtocolBreak("\(env.label): \(reason)", raw: raw) }
            linked[id] = env
            restoreShell(of: env)
            env.start()
        }
        for (id, env) in linked where !seen.contains(id) {
            let misses = (missedLinkPolls[id] ?? 0) + 1
            missedLinkPolls[id] = misses
            LinkedEnvironment.log.notice("\(env.label, privacy: .public): omitted from peerLinks.names (\(misses, privacy: .public)/3)")
            guard misses >= 3 else { continue }
            missedLinkPolls[id] = nil
            LinkedEnvironment.log.notice("\(env.label, privacy: .public): dropping unlinked environment")
            env.stop()
            linked[id] = nil
            dropEnvironment(id)
            ShellCache.set(id, nil)
        }
    }

    /// Asks the local server for a pairing with a linked environment. A token from before
    /// linked environments lacks `access:write`; mint one with it once, then ask again.
    func requestPairing(_ environmentId: String) async throws -> JSON {
        if Store.readOnly { throw AppError.auth("read-only check: no new pairing") }
        do {
            return try await rpc.call("peerLinks.pairClient", ["environmentId": .string(environmentId)])
        } catch let error as AppError where "\(error)".contains("missing required scope") && !reissuedForScopes {
            reissuedForScopes = true
            _ = try await Auth.issueToken()
            // Reconnects the local socket with the new token; linked environments start again.
            reconnectNow()
            throw AppError.auth("asked T3 for a token that may pair linked environments; trying again")
        }
    }
    @ObservationIgnored private var reissuedForScopes = false

    /// T3 refused a request for want of a scope: a new token for this Mac, or a new pairing for
    /// a linked machine. A pairing carries the scopes of this Mac's token.
    func pairAgain(_ environmentId: String) async {
        let local = environmentId == self.environmentId
        guard local || linked[environmentId] != nil else { return }
        // A pairing carries only the scopes this Mac's token holds: mint that one first.
        if local || !Set(LinkedEnvironment.scopes).isSubset(of: Auth.grantedScopes) {
            do { _ = try await Auth.issueToken() } catch {
                ComposerCandidates.note(error: true, "no new token: \(error)")
                return
            }
            // Linked environments pair again through the local socket once it is back.
            reconnectNow()
        }
        if !local, let env = linked[environmentId] {
            LinkedCredentials.set(environmentId, nil)
            env.reconnectNow()
        }
    }

    /// Logs the scopes T3 grants a token, names only: the `@` list needs `filesystem:read`.
    nonisolated static func logScopes(_ machine: String, base: URL?, token: String?) {
        guard let base, let token else { return }
        Task.detached {
            let scopes = await Auth.serverScopes(httpBase: base, token: token)
            ComposerCandidates.note("scopes on \(machine): \(scopes?.joined(separator: ", ") ?? "unknown")")
        }
    }

    private func environmentClosed(_ env: LinkedEnvironment) {
        if threadStreamRpc === env.rpc { threadStreamId = nil; threadStreamRpc = nil; subscribedThreadId = nil }
        env.shellStreamId = nil
        // Its chats stay in the list; the environment connects again by itself. A snapshot
        // that was only partly in must not end by its timer.
        snapshotEndTasks.removeValue(forKey: env.id)?.cancel()
    }

    /// Removes an environment's chats and projects from the list.
    private func dropEnvironment(_ environmentId: String) {
        let prefix = environmentId + "/"
        stale[environmentId] = nil
        setRows(rows.filter { !$0.key.hasPrefix(prefix) })
        projects = projects.filter { !$0.key.hasPrefix(prefix) }
        shellVersion &+= 1
    }

    /// Rows from before a shell subscription started, by environment. A new snapshot names
    /// the rows that still exist; `synchronized` ends it, and the rest are removed then.
    /// So a reconnect replaces the list in one step and the chats never leave the island.
    @ObservationIgnored private var stale: [String: Set<String>] = [:]
    /// Environments whose in-progress snapshot has delivered at least one thread (or had none
    /// before), so the legacy fallback timer never wipes an environment after a projects-only
    /// or stalled chunk.
    @ObservationIgnored private var snapshotHasThreads: Set<String> = []

    private func markStale(_ environmentId: String) {
        snapshotEndTasks.removeValue(forKey: environmentId)?.cancel()
        let prefix = environmentId + "/"
        let existingThreads = threads.keys.filter { $0.hasPrefix(prefix) }
        stale[environmentId] = Set(existingThreads)
            .union(projects.keys.filter { $0.hasPrefix(prefix) })
        if existingThreads.isEmpty { snapshotHasThreads.insert(environmentId) }
        else { snapshotHasThreads.remove(environmentId) }
    }

    private func removeStale(_ environmentId: String) {
        snapshotEndTasks.removeValue(forKey: environmentId)?.cancel()
        snapshotHasThreads.remove(environmentId)
        guard let keys = stale.removeValue(forKey: environmentId), !keys.isEmpty else { return }
        for key in keys { setRow(key, nil); projects[key] = nil }
    }

    @ObservationIgnored private var snapshotEndTasks: [String: Task<Void, Never>] = [:]

    /// A server from before the completion marker sends no `synchronized`: twenty seconds
    /// without a snapshot part end the snapshot too, once threads have arrived.
    private func endSnapshotSoon(_ environmentId: String, linked: Bool) {
        guard stale[environmentId] != nil else { return }
        snapshotEndTasks[environmentId]?.cancel()
        snapshotEndTasks[environmentId] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            guard !Task.isCancelled, let self, self.snapshotHasThreads.contains(environmentId) else { return }
            self.removeStale(environmentId)
            if linked { self.saveShellSoon(environmentId) }
            self.shellVersion &+= 1
        }
    }

    /// Shows a linked environment's chats from the last run until its socket opens. A linked
    /// environment can take seconds to answer (a relay, a Mac that just woke), or be out of reach.
    private func restoreShell(of env: LinkedEnvironment) {
        let prefix = env.id + "/"
        guard !rows.keys.contains(where: { $0.hasPrefix(prefix) }), let saved = ShellCache.get(env.id) else { return }
        for t in saved["threads"].array ?? [] { if let o = t.object, let id = o["id"]?.string { setRow(ChatKey.make(env.id, id), Self.scoped(o, environmentId: env.id, label: env.label)) } }
        for p in saved["projects"].array ?? [] { if let o = p.object, let id = o["id"]?.string { projects[ChatKey.make(env.id, id)] = Self.scoped(o, environmentId: env.id, label: env.label) } }
        shellVersion &+= 1
        focusLastOpened()
    }

    @ObservationIgnored private var shellSaveTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var savedShells = Set<String>()

    /// Writes a linked environment's rows to disk: soon after the first snapshot, then at
    /// most once in five minutes. The rows can be megabytes, and a busy environment changes
    /// often. The copy only shows the chats at launch until the link connects, so it may be old.
    private func saveShellSoon(_ environmentId: String) {
        guard shellSaveTasks[environmentId] == nil else { return }
        let first = !savedShells.contains(environmentId)
        shellSaveTasks[environmentId] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(first ? 3 : 300))
            guard let self else { return }
            self.shellSaveTasks[environmentId] = nil
            // Not while a snapshot is only partly in, and not after the link is gone.
            guard self.linked[environmentId] != nil, self.stale[environmentId] == nil else { return }
            let prefix = environmentId + "/"
            let threads = self.rows.filter { $0.key.hasPrefix(prefix) }.map { ChildWaits.plain($0.value) }
            let projects = self.projects.filter { $0.key.hasPrefix(prefix) }.map(\.value)
            self.savedShells.insert(environmentId)
            guard !Store.readOnly else { return }
            // The encoding takes tens of milliseconds for a big environment: not on the main thread.
            Task.detached(priority: .utility) {
                let data = JSON.object(["threads": .array(threads), "projects": .array(projects)]).encoded()
                ShellCache.write(environmentId, data)
            }
        }
    }

    /// The socket for an environment: the local one or a connected linked one.
    func rpc(for environmentId: String?) -> RPCClient? {
        guard let environmentId else { return nil }
        if environmentId == self.environmentId { return rpc }
        guard let env = linked[environmentId], env.state == .connected else { return nil }
        return env.rpc
    }

    /// The base address and token for an environment's HTTP routes, such as attachments.
    func http(for environmentId: String?) -> (URL, String?)? {
        guard let environmentId else { return nil }
        if environmentId == self.environmentId { return runtime.map { ($0.httpBase, Auth.storedToken()) } }
        guard let env = linked[environmentId], let base = env.httpBase else { return nil }
        return (base, env.token)
    }

    /// What a chat's environment is called, for chats on a linked environment only.
    func environmentLabel(for thread: JSON?) -> String? { thread?["environmentLabel"].string }

    // MARK: - Shell stream

    private func subscribeShell() {
        guard let env = environmentId else { return }
        if let old = shellStreamId { rpc.interrupt(old); shellStreamId = nil }
        markStale(env)
        var streamId: String?
        streamId = rpc.subscribe("orchestration.subscribeShell", ["requestCompletionMarker": .bool(true)], onValue: { [weak self] item in
            self?.applyShell(item, environmentId: env)
        }, onEnd: { [weak self] result in
            guard let self, self.shellStreamId == streamId else { return }
            self.shellStreamId = nil
            guard self.rpc.isOpen else { return }
            if case .failure(let e) = result { self.fail("shell stream ended: \(e)") }
            else { Task { try? await Task.sleep(for: .seconds(1)); if self.rpc.isOpen, self.shellStreamId == nil { self.subscribeShell() } } }
        })
        shellStreamId = streamId
    }

    private func subscribeShell(of env: LinkedEnvironment) {
        if let old = env.shellStreamId { env.rpc.interrupt(old); env.shellStreamId = nil }
        markStale(env.id)
        var streamId: String?
        streamId = env.rpc.subscribe("orchestration.subscribeShell", ["requestCompletionMarker": .bool(true)], onValue: { [weak self, weak env] item in
            guard let self, let env else { return }
            self.applyShell(item, environmentId: env.id, label: env.label)
        }, onEnd: { [weak self, weak env] result in
            guard let self, let env, env.shellStreamId == streamId else { return }
            env.shellStreamId = nil
            // The stream ended with the socket open: start over on that environment.
            guard env.rpc.isOpen else { return }
            switch result {
            case .failure(let e):
                LinkedEnvironment.log.notice("\(env.label, privacy: .public): shell stream failed (\(e.description, privacy: .public)), reconnecting")
                env.reconnectNow(reason: "shell stream failed")
            case .success:
                LinkedEnvironment.log.notice("\(env.label, privacy: .public): shell stream closed cleanly, resubscribing")
                Task { [weak self, weak env] in
                    try? await Task.sleep(for: .seconds(1))
                    guard let self, let env, env.rpc.isOpen, env.shellStreamId == nil else { return }
                    self.subscribeShell(of: env)
                }
            }
        })
        env.shellStreamId = streamId
    }

    /// Adds where a row lives, so the list can name its machine and commands find its socket.
    private static func scoped(_ row: [String: JSON], environmentId: String, label: String?) -> JSON {
        var row = row
        row["key"] = .string(ChatKey.make(environmentId, row["id"]?.string ?? ""))
        row["environmentId"] = .string(environmentId)
        if let label { row["environmentLabel"] = .string(label) }
        return .object(row)
    }

    /// `label` is set for a linked environment, nil for the local one.
    private func applyShell(_ item: JSON, environmentId env: String, label: String? = nil) {
        switch item["kind"].string {
        case "snapshot":
            let snap = item["snapshot"]
            guard let ts = snap["threads"].array, let ps = snap["projects"].array else {
                reportProtocolBreak("Shell snapshot has no threads/projects arrays", raw: String(decoding: item.encoded().prefix(20_000), as: UTF8.self))
                return
            }
            // A snapshot arrives in parts, and parts can carry different sequences (some
            // only projects). Merge every part. Rows from before this subscription that no
            // part names are removed at `synchronized`; later removals arrive as events.
            if !ts.isEmpty { snapshotHasThreads.insert(env) }
            for t in ts { if let o = t.object, let id = o["id"]?.string { let key = ChatKey.make(env, id); setRow(key, Self.scoped(o, environmentId: env, label: label)); stale[env]?.remove(key) } }
            for p in ps { if let o = p.object, let id = o["id"]?.string { let key = ChatKey.make(env, id); projects[key] = Self.scoped(o, environmentId: env, label: label); stale[env]?.remove(key) } }
            endSnapshotSoon(env, linked: label != nil)
            // Select mode can start before the chats load (just after launch).
            focusLastOpened()
        case "thread.updated":
            guard let t = item["thread"].object, let id = t["id"]?.string else { return }
            let key = ChatKey.make(env, id)
            stale[env]?.remove(key)
            let old = rows[key]
            setRow(key, item["location"].string == "active" ? Self.scoped(t, environmentId: env, label: label) : nil)
            noticeTransition(id: key, old: old, new: rows[key])
            let openedAt = rows[key]?["opens"]["openedAt"]
            if openedAt != old?["opens"]["openedAt"] { noticeOpen(id: key, at: openedAt) }
        case "thread.removed":
            if let id = item["threadId"].string { setRow(ChatKey.make(env, id), nil) }
        case "project.updated":
            if let p = item["project"].object, let id = p["id"]?.string { let key = ChatKey.make(env, id); stale[env]?.remove(key); projects[key] = Self.scoped(p, environmentId: env, label: label) }
        case "project.removed":
            if let id = item["projectId"].string { projects[ChatKey.make(env, id)] = nil }
        case "synchronized":
            removeStale(env)
        case "snapshot-required":
            // Server fell behind on shell events: resubscribe so we receive a fresh snapshot.
            if env == environmentId {
                subscribeShell()
            } else if let linkedEnv = linked[env] {
                LinkedEnvironment.log.notice("\(linkedEnv.label, privacy: .public): snapshot-required, resubscribing")
                subscribeShell(of: linkedEnv)
            }
            return
        default:
            break // a kind added later
        }
        if label != nil { saveShellSoon(env) }
        shellVersion &+= 1
        syncThreadSubscription()
    }

    // MARK: - Target thread

    /// The focused chat, if it still exists in the sidebar.
    var targetThreadId: String? {
        _ = targetRevision
        guard let id = focusedThreadId, let t = rows[id], t["archivedAt"].isNull, t["deletedAt"].isNull
        else { return nil }
        return id
    }

    /// Moves the focused chat one row down (+1) or up (−1) in the sidebar order, wrapping.
    /// Select mode's ⇥ uses it to pick where the selection goes.
    func cycleTarget(_ step: Int) {
        let ids = sidebarThreads.compactMap { $0["key"].string }
        guard !ids.isEmpty else { return }
        let now = targetThreadId.flatMap { ids.firstIndex(of: $0) } ?? (step > 0 ? -1 : 0)
        focusedThreadId = ids[((now + step) % ids.count + ids.count) % ids.count]
    }

    /// The focused chat's title, for select mode's destination label.
    var targetTitle: String? { targetThread?["title"].string }

    /// Mirrors T3's sidebar order (`packages/client-runtime/src/state/threadSort.ts`):
    /// pinned threads by `pinOrderKey` (unkeyed ones newest first, after keyed), then
    /// active threads by `activeOrderKey` (unkeyed ones first, newest first).
    /// Every top-level chat in T3's sidebar order: pinned, then active, then settled or
    /// snoozed ones by latest activity (as T3's settled list).
    var sidebarThreads: [JSON] {
        // Sorting ~hundreds of chats is costly; redo it only after the shell changed.
        if let cached = sidebarCache, cached.version == shellVersion { return cached.rows }
        let rows = computeSidebarThreads()
        sidebarCache = (shellVersion, rows)
        return rows
    }

    /// Bumped on every shell change; views that read the chat list depend on it.
    private(set) var shellVersion = 0
    @ObservationIgnored private var sidebarCache: (version: Int, rows: [JSON])?
    /// The ⌘K list's cache (`pickerRows(query:prior:)`), the search index and the picks.
    @ObservationIgnored var pickerCache: (version: Int, query: String, prior: Int, until: Double, rows: [JSON])?
    @ObservationIgnored var searchIndexCache: (version: Int, index: ChatSearch.Index)?
    @ObservationIgnored var searchPicksCache: [String: ChatSearch.Pick]?

    /// Matches T3's `isListedThreadLineage` (`packages/contracts/src/orchestrationV2.ts`):
    /// forks are listed; subagents, side chats and workflow steps live under their parent.
    static func isListedLineage(_ t: JSON) -> Bool {
        let lineage = t["lineage"]
        return lineage["relationshipToParent"].string != "subagent"
            && lineage["sideChat"].bool != true
            && lineage["workflowStep"].bool != true
    }

    /// A top-level chat (including forks) that is not deleted or archived: one the chat list
    /// shows. Not a subagent, side chat, workflow step, or task delegated from a chat in the
    /// list, which T3 shows under that chat.
    static func listed(_ t: JSON) -> Bool {
        isListedLineage(t) && t["deletedAt"].isNull && t["archivedAt"].isNull
            && t[ChildWaits.underParentField].bool != true
    }

    /// Each row's sort keys are read once, not in each comparison: they are dates in text.
    private func computeSidebarThreads() -> [JSON] {
        let now = Date().timeIntervalSince1970 * 1000
        var pinned: [(row: JSON, order: String?, key: String, created: Double)] = []
        var active: [(row: JSON, order: String?, key: String, anchor: Double)] = []
        var settled: [(row: JSON, activity: Double)] = []
        for t in threads.values where Self.listed(t) {
            if !t["pinnedAt"].isNull {
                pinned.append((t, t["pinOrderKey"].string, t["key"].string ?? "", t["createdAt"].epochMs ?? 0))
            } else if isActive(t, now: now) {
                active.append((t, t["activeOrderKey"].string, t["key"].string ?? "",
                               max(t["createdAt"].epochMs ?? 0, t["unsettledAt"].epochMs ?? 0)))
            } else {
                settled.append((t, Self.activityMs(t) ?? 0))
            }
        }
        // Pinned by `pinOrderKey` (unkeyed ones after, newest first).
        pinned.sort { a, b in
            switch (a.order, b.order) {
            case let (ka?, kb?): return ka != kb ? ka < kb : a.key < b.key
            case (.some, nil): return true
            case (nil, .some): return false
            case (nil, nil): return a.created > b.created
            }
        }
        // Active by `activeOrderKey` (unkeyed ones first, newest first).
        active.sort { a, b in
            switch (a.order, b.order) {
            case let (ka?, kb?): return ka != kb ? ka < kb : a.key < b.key
            case (nil, .some): return true
            case (.some, nil): return false
            case (nil, nil): return a.anchor > b.anchor
            }
        }
        settled.sort { $0.activity > $1.activity }
        return pinned.map(\.row) + active.map(\.row) + settled.map(\.row)
    }

    /// T3's `resolveThreadActivityTimestamp`: the latest of the last user message and the
    /// latest run's request, start and completion, else `updatedAt`.
    static func activityMs(_ t: JSON) -> Double? {
        let candidates = [t["latestUserMessageAt"], t["latestRunRequestedAt"], t["latestRunStartedAt"],
                          t["latestRunCompletedAt"]].compactMap(\.epochMs)
        return candidates.max() ?? t["updatedAt"].epochMs
    }

    private func isActive(_ t: JSON, now: Double) -> Bool { Self.isActiveRow(t, now: now) }

    var targetThread: JSON? { targetThreadId.flatMap { rows[$0] } }

    func project(for thread: JSON?) -> JSON? {
        thread.flatMap { projects[Self.projectKey(for: $0)] }
    }

    func projectTitle(for thread: JSON?) -> String? { project(for: thread)?["title"].string }

    /// The focused chat's environment and its id there.
    private var target: (environmentId: String, threadId: String, rpc: RPCClient)? {
        targetThreadId.flatMap(target(of:))
    }

    /// The same for the chat with this key.
    private func target(of key: String) -> (environmentId: String, threadId: String, rpc: RPCClient)? {
        guard let t = threads[key], let env = t["environmentId"].string, let id = t["id"].string,
              let rpc = rpc(for: env), rpc.isOpen else { return nil }
        return (env, id, rpc)
    }

    private func syncThreadSubscription() {
        guard let key = targetThreadId, key != subscribedThreadId, let target else { return }
        if let old = threadStreamId { threadStreamRpc?.interrupt(old) }
        subscribedThreadId = key
        threadStreamRpc = target.rpc
        messages = [:]; runtimeRequests = [:]; requestItems = [:]; shownItems = [:]
        threadStreamId = target.rpc.subscribe("orchestration.subscribeThread",
                                       ["threadId": .string(target.threadId), "acceptBoundedSnapshot": true],
                                       onValue: { [weak self] item in self?.applyThread(item, threadId: key) },
                                       onEnd: { [weak self] _ in
                                           guard let self, self.subscribedThreadId == key else { return }
                                           self.subscribedThreadId = nil
                                           self.threadStreamId = nil
                                           self.threadStreamRpc = nil
                                       })
    }

    private func applyThread(_ item: JSON, threadId: String) {
        guard threadId == subscribedThreadId else { return }
        switch item["kind"].string {
        case "snapshot":
            let p = item["projection"]
            guard p["messages"].array != nil else {
                reportProtocolBreak("Thread snapshot has no projection.messages", raw: String(decoding: item.encoded().prefix(20_000), as: UTF8.self))
                return
            }
            messages = index(p["messages"])
            runtimeRequests = index(p["runtimeRequests"])
            let items = (p["turnItems"].array ?? []) + (p["visibleTurnItems"].array ?? []).map { $0["item"] }
            requestItems = [:]
            activityItems = [:]
            shownItems = [:]
            for i in items { keepRequestItem(i); keepActivityItem(i); keepShownItem(i) }
        case "event":
            let e = item["event"]
            let payload = e["payload"]
            switch e["type"].string {
            case "message.updated": if let id = payload["id"].string { messages[id] = payload }
            case "runtime-request.updated": if let id = payload["id"].string { runtimeRequests[id] = payload }
            case "turn-item.updated": keepRequestItem(payload); keepActivityItem(payload); keepShownItem(payload)
            default: break
            }
        default:
            break
        }
    }

    private func index(_ arr: JSON) -> [String: JSON] {
        Dictionary((arr.array ?? []).compactMap { x in x["id"].string.map { ($0, x) } }, uniquingKeysWith: { _, b in b })
    }

    /// What the agent is doing in a run: its reasoning and tool steps.
    private(set) var activityItems: [String: JSON] = [:]
    private static let activityTypes: Set<String> = [
        "reasoning", "command_execution", "file_change", "file_search", "web_search", "dynamic_tool",
    ]

    private func keepActivityItem(_ item: JSON) {
        guard let type = item["type"].string, Self.activityTypes.contains(type), let id = item["id"].string else { return }
        activityItems[id] = item
        if activityItems.count > 400 {
            // Keep the newest; old runs' steps are never shown.
            let oldest = activityItems.values.sorted { Self.started($0) < Self.started($1) }.prefix(100)
            for o in oldest { if let id = o["id"].string { activityItems[id] = nil } }
        }
    }

    // MARK: - The chat's history

    /// One thing the chat shows: a message of yours, a reply, or a page the agent made.
    struct Entry: Identifiable, Equatable {
        enum Kind: Equatable {
            case user, assistant
            /// A page from T3's `html_render` tool: an attachment, with the heights T3 measured.
            case page(title: String, height: Double, heights: [[Double]])
        }
        let id: String
        let kind: Kind
        /// The message, or a page's attachment id.
        let text: String
        /// Image attachments, by id.
        let images: [String]
        let at: Double
    }

    /// Tool results that T3 shows as part of the chat: a page (`html_render`) and words to you
    /// (`send_to_user`). Other tool steps are not history.
    private(set) var shownItems: [String: Entry] = [:] { didSet { transcriptVersion &+= 1 } }
    @ObservationIgnored private var transcriptVersion = 0
    @ObservationIgnored private var transcriptCache: (version: Int, entries: [Entry])?

    /// What a tool gave back, under the envelopes that providers put around it
    /// (`packages/shared/src/toolOutput.ts`, `readResult`).
    private static func toolData(_ value: JSON, depth: Int = 0) -> (data: JSON?, failed: Bool) {
        guard depth < 8 else { return (nil, false) }
        switch value {
        case .string(let s):
            guard s.count < 400_000, let parsed = try? JSON.parse(Data(s.utf8)) else { return (nil, false) }
            if case .string = parsed { return (nil, false) }
            return toolData(parsed, depth: depth + 1)
        case .array(let blocks):
            var data: JSON?, failed = false
            for block in blocks.prefix(64) {
                let text = block["text"]
                let r = toolData(text.object == nil ? text : (text["text"].isNull ? text : text["text"]), depth: depth + 1)
                if data == nil { data = r.data }
                failed = failed || r.failed
            }
            return (data, failed)
        case .object:
            let failed = value["isError"].bool == true || value["is_error"].bool == true
                || value["_tag"].string == "OrchestratorMcpFailure" || !value["error"].isNull
            let content = value["structuredContent"].isNull ? value["content"] : value["structuredContent"]
            if !content.isNull {
                let nested = toolData(content, depth: depth + 1)
                return (nested.data, failed || nested.failed)
            }
            return (value, failed)
        default:
            return (nil, false)
        }
    }

    private func keepShownItem(_ item: JSON) {
        guard item["type"].string == "dynamic_tool", let id = item["id"].string, !item["output"].isNull else { return }
        let result = Self.toolData(item["output"])
        guard !result.failed, let data = result.data else { return }
        let at = Self.started(item)
        let page = data["htmlRender"]
        if let attachment = page["attachmentId"].string, !attachment.isEmpty, let height = page["height"].double {
            let heights = (page["heights"].array ?? []).compactMap { pair -> [Double]? in
                guard let p = pair.array, p.count == 2, let w = p[0].double, let h = p[1].double else { return nil }
                return [w, h]
            }
            let title = (page["title"].string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            shownItems[id] = Entry(id: id, kind: .page(title: title.isEmpty ? "HTML" : title, height: height, heights: heights),
                                   text: attachment, images: [], at: at)
        } else if (item["toolName"].string ?? "").hasSuffix("send_to_user"),
                  let words = data["sentMessage"].string, !words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            shownItems[id] = Entry(id: id, kind: .assistant, text: words, images: [], at: at)
        }
    }

    /// The chat in order, oldest first: your messages, the replies, and the pages.
    var transcript: [Entry] {
        // Read both, so a view that shows the history follows them.
        let messages = messages, shown = shownItems
        guard subscribedThreadId == targetThreadId else { return [] }
        if let cached = transcriptCache, cached.version == transcriptVersion { return cached.entries }
        var entries = Array(shown.values)
        for m in messages.values where m["notification"].isNull {
            guard let id = m["id"].string, let role = m["role"].string, role == "user" || role == "assistant" else { continue }
            let images = (m["attachments"].array ?? []).filter { $0["type"].string == "image" }.compactMap { $0["id"].string }
            let text = m["text"].string ?? ""
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !images.isEmpty else { continue }
            entries.append(Entry(id: id, kind: role == "user" ? .user : .assistant, text: text, images: images, at: Self.started(m)))
        }
        entries.sort { ($0.at, $0.id) < ($1.at, $1.id) }
        transcriptCache = (transcriptVersion, entries)
        return entries
    }

    /// A request for an attachment that T3 serves as a page, with the token it needs.
    func pageRequest(_ attachmentId: String) async -> URLRequest? {
        let env = targetThread?["environmentId"].string
        guard !Store.demo, let rpc = rpc(for: env), let (base, token) = http(for: env) else { return nil }
        guard let result = try? await rpc.call("assets.createUrl", [
            "resource": ["_tag": "attachment", "attachmentId": .string(attachmentId), "fileName": "page.html",
                         "mimeType": "text/html", "disposition": "inline"],
        ]), let relative = result["relativeUrl"].string, let url = URL(string: relative, relativeTo: base) else { return nil }
        var request = URLRequest(url: url.absoluteURL)
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return request
    }

    private func keepRequestItem(_ item: JSON) {
        let type = item["type"].string
        guard type == "approval_request" || type == "user_input_request", let rid = item["requestId"].string else { return }
        requestItems[rid] = item
    }

    // MARK: - Derived view state

    /// What the reply area shows.
    struct Reply: Equatable {
        let id: String
        let text: String
        let streaming: Bool
        /// The agent is working and this is its reasoning or current step, not a reply.
        let thinking: Bool
        /// Image attachments of the reply.
        let images: [JSON]
    }

    /// While a run works: its newest step (reasoning text, or the tool step) or its reply as it
    /// streams, never the previous run's reply. Otherwise the latest reply. `id` changes when
    /// a different message or step takes over, which the view animates.
    var latestReply: Reply? {
        if subscribedThreadId == targetThreadId {
            if isTargetActive, let run = targetThread?["activeRunId"].string ?? targetThread?["latestRunId"].string {
                let reply = assistantMessages.filter { $0["runId"].string == run }.max { Self.started($0) < Self.started($1) }
                // The setting puts the thinking and the steps in the reply's place. Without it,
                // the reply area keeps the agent's last words to you, and `nowLine` names the step.
                if Settings.showThinking {
                    let step = activityItems.values.filter { $0["runId"].string == run }
                        .max { Self.started($0) < Self.started($1) }
                    if let reply, step.map({ Self.started(reply) >= Self.started($0) }) ?? true {
                        return makeReply(reply)
                    }
                    if let step {
                        return Reply(id: step["id"].string ?? run, text: Self.describe(step),
                                     streaming: step["streaming"].bool ?? true, thinking: true, images: [])
                    }
                    return Reply(id: "starting-\(run)", text: "", streaming: true, thinking: true, images: [])
                }
                if let reply { return makeReply(reply) }
            }
            if let m = assistantMessages.max(by: { Self.started($0) < Self.started($1) }) {
                return makeReply(m)
            }
        }
        // Before the thread stream arrives, the shell's summary is enough.
        let lvm = targetThread?["latestVisibleMessage"]
        if let text = lvm?["text"].string, lvm?["role"].string == "assistant" {
            return Reply(id: lvm?["id"].string ?? "", text: text, streaming: false, thinking: false, images: [])
        }
        return nil
    }

    /// What the agent does now, in a few words, and when the run started. Nil while it rests.
    struct NowLine: Equatable {
        let text: String
        let since: Double?
    }

    var nowLine: NowLine? {
        guard isTargetActive, let thread = targetThread else { return nil }
        let since = thread["latestRunStartedAt"].epochMs ?? thread["latestRunRequestedAt"].epochMs
        var text = ["preparing", "starting"].contains(targetStatus) ? "Setting up" : "Working"
        if subscribedThreadId == targetThreadId, let run = thread["activeRunId"].string ?? thread["latestRunId"].string {
            let reply = assistantMessages.filter { $0["runId"].string == run }.max { Self.started($0) < Self.started($1) }
            let step = activityItems.values.filter { $0["runId"].string == run }
                .max { Self.started($0) < Self.started($1) }
            if let step, reply.map({ Self.started(step) > Self.started($0) }) ?? true {
                let words = step["type"].string == "reasoning" ? "Thinking" : Self.describe(step)
                if !words.trimmingCharacters(in: .whitespaces).isEmpty, words != "$ " { text = words }
            } else if reply?["streaming"].bool == true {
                text = "Writing"
            }
        }
        return NowLine(text: text, since: since)
    }

    /// A run works and has said nothing yet, so `latestReply` is still the reply before it.
    var replyIsStale: Bool {
        guard !Settings.showThinking, isTargetActive, subscribedThreadId == targetThreadId,
              let run = targetThread?["activeRunId"].string ?? targetThread?["latestRunId"].string else { return false }
        return !assistantMessages.contains { $0["runId"].string == run }
    }

    private var assistantMessages: [JSON] {
        messages.values.filter {
            $0["role"].string == "assistant" && $0["notification"].isNull && !($0["text"].string ?? "").isEmpty
        }
    }

    /// Images the agent attached to its reply (images it embeds in the text show inline).
    private func makeReply(_ m: JSON) -> Reply {
        let images = (m["attachments"].array ?? [])
            .filter { $0["type"].string == "image" && $0["id"].string != nil }
        return Reply(id: m["id"].string ?? "", text: m["text"].string ?? "", streaming: m["streaming"].bool ?? false,
                     thinking: false, images: images)
    }

    private static func started(_ x: JSON) -> Double {
        x["startedAt"].epochMs ?? x["createdAt"].epochMs ?? x["updatedAt"].epochMs ?? 0
    }

    /// One line for a step: the reasoning itself, or what the tool is doing.
    private static func describe(_ step: JSON) -> String {
        let text = { (k: String) in (step[k].string ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        switch step["type"].string {
        case "reasoning": return text("text")
        case "command_execution": return "$ " + (text("input").split(separator: "\n").first.map(String.init) ?? "")
        case "file_change": return "Editing " + text("fileName")
        case "file_search": return "Searching " + text("pattern")
        case "web_search": return "Searching the web"
        default: return text("title")
        }
    }

    // MARK: - Images

    /// Attachment images by id, loaded through T3's `assets.createUrl`.
    private(set) var attachmentImages: [String: NSImage] = [:]
    @ObservationIgnored private var loadingImages = Set<String>()

    func loadImage(_ attachmentId: String) async {
        let env = targetThread?["environmentId"].string
        guard !Store.demo, attachmentImages[attachmentId] == nil, !loadingImages.contains(attachmentId),
              let rpc = rpc(for: env), let (base, token) = http(for: env) else { return }
        loadingImages.insert(attachmentId)
        defer { loadingImages.remove(attachmentId) }
        guard let result = try? await rpc.call("assets.createUrl", [
            "resource": ["_tag": "attachment", "attachmentId": .string(attachmentId), "disposition": "inline"],
        ]), let relative = result["relativeUrl"].string,
              let url = URL(string: relative, relativeTo: base) else { return }
        var request = URLRequest(url: url)
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        guard let (data, _) = try? await URLSession.shared.data(for: request), let image = NSImage(data: data) else { return }
        attachmentImages[attachmentId] = image
    }

    /// The target thread's status, e.g. "running", "waiting", "completed", "idle".
    var targetStatus: String {
        guard let t = targetThread else { return "idle" }
        return t["activityRunStatus"].string ?? t["status"].string ?? "idle"
    }

    var isTargetActive: Bool {
        ["preparing", "queued", "starting", "running", "waiting"].contains(targetStatus)
    }

    var pendingRequest: PendingRequest? {
        guard let summary = targetThread?["pendingRuntimeRequest"], let id = summary["id"].string else { return nil }
        return PendingRequest(id: id, kind: summary["kind"].string ?? "approval",
                              blocking: summary["blocking"].bool ?? true,
                              item: requestItems[id])
    }

    private func noticeTransition(id: String, old: JSON?, new: JSON?) {
        guard let new else { return }
        // A run ended well. A failed one is no news to show with a check.
        let runs: Set<String> = ["preparing", "queued", "starting", "running", "waiting"]
        let ended = new["activityRunStatus"].string ?? new["status"].string ?? ""
        if runs.contains(old?["activityRunStatus"].string ?? old?["status"].string ?? ""), !runs.contains(ended),
           ended != "failed", Self.listed(new) {
            onChatFinished?(id)
        }
        let wasRequest = old?["pendingRuntimeRequest"]["id"].string
        let request = new["pendingRuntimeRequest"]
        // A child chat that asks marks a chat of the list (`ChildWaits`): that one asks for you.
        if let rid = request["id"].string, rid != wasRequest, request["blocking"].bool ?? true, !Self.listed(new),
           let parent = childWaits.marks.first(where: { $0.value.child == id && rows[$0.key].map { Self.waits($0) } == true })?.key {
            onAttentionElsewhere?(parent)
        }
        guard id == targetThreadId else {
            // Only a chat the ear counts (`waits`): not a settled one T3 hides.
            if let rid = request["id"].string, rid != wasRequest, request["blocking"].bool ?? true, Self.waits(new) {
                onAttentionElsewhere?(id)
            }
            let active: Set<String> = ["preparing", "queued", "starting", "running", "waiting"]
            let was = old?["activityRunStatus"].string ?? old?["status"].string ?? ""
            let now = new["activityRunStatus"].string ?? new["status"].string ?? ""
            if active.contains(was), !active.contains(now), sentTo.remove(id) != nil { doneElsewhere.insert(id) }
            return
        }
        sentTo.remove(id)
        if let rid = request["id"].string, rid != wasRequest, request["blocking"].bool ?? true {
            onAttentionNeeded?(.needsYou)
            return
        }
        let active: Set<String> = ["preparing", "queued", "starting", "running", "waiting"]
        let oldStatus = old?["activityRunStatus"].string ?? old?["status"].string ?? ""
        let newStatus = new["activityRunStatus"].string ?? new["status"].string ?? ""
        // The focused chat's run ended (finished, failed or stopped), whoever started it.
        if active.contains(oldStatus), !active.contains(newStatus) {
            awaitingThreadId = nil
            unseenReply = true
            unseenReplyKey = id
            if Settings.showWhenChatFinishes { onAttentionNeeded?(.finished) }
        }
    }

    // MARK: - Commands

    /// Sends a prompt. ⏎ queues it after the running turn; ⌘⏎ steers the running turn.
    /// Steer mirrors T3's own UI (`packages/client-runtime/src/operations/commands.ts`):
    /// `start_immediately` with `deliveryIntent: "steer"`, which starts normally when idle.
    /// Goes to the chat `to`, or to the island's chat without one. Returns false when this
    /// message did not go out; `lastSendError` then says why.
    @discardableResult
    func send(_ text: String, steer: Bool = false, clips: [Clip] = [], to: String? = nil) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !clips.isEmpty else { return true }
        guard let key = to ?? targetThreadId else {
            lastSendError = threads.isEmpty
                ? "No threads loaded from T3 yet. Reconnecting…"
                : "No thread to send to. Pin one in T3 or pick one with ⌘K."
            if threads.isEmpty { reconnectNow() }
            return false
        }
        // `/side` and `/btw` ask in a new side chat, as in T3.
        if !ChatKey.isNewChat(key), let prompt = ComposerSyntax.sideChatCommand(trimmed) {
            return await sendSideChat(prompt, from: key, clips: clips)
        }
        if Store.demo {
            onDemoSend?(trimmed, steer, clips.count)
            return true
        }
        // A new chat: T3 makes it with this message as its first.
        if ChatKey.isNewChat(key) {
            guard let made = await launchChat(trimmed, clips: clips, in: key) else { return false }
            awaitingThreadId = made
            sentTo.insert(made)
            syncThreadSubscription()
            return true
        }
        guard let target = target(of: key) else {
            lastSendError = "\(environmentLabel(for: threads[key]) ?? "T3") is not connected. Trying again…"
            linked[threads[key]?["environmentId"].string ?? ""]?.reconnectNow()
            return false
        }
        let threadId = target.threadId
        let id = UUID().uuidString.lowercased()
        lastSendError = nil
        var sent = false
        // After `/clear`, a fresh session. T3 never steers one: it queues.
        let fresh = freshArms.contains(key)
        var command = messageCommand(trimmed, steer: steer, threadId: threadId, id: id, fresh: fresh)
        do {
            if !clips.isEmpty {
                let parts = try await messageParts(text, clips: clips, threadId: threadId, messageId: id, rpc: target.rpc)
                command["text"] = .string(parts.text)
                command["attachments"] = parts.attachments
                command["context"] = Self.mergedContext(command["context"], parts.context)
            }
            _ = try await target.rpc.call("orchestration.dispatchCommand", .object(command))
            lastSentMessageId = id
            awaitingThreadId = key
            sentTo.insert(key)
            if fresh { freshArms.remove(key) }
            sent = true
        } catch {
            handleCommandError(error)
        }
        syncThreadSubscription()
        return sent
    }

    /// A message with selections, as T3 writes its own: the pictures stored with T3 for this
    /// chat and message, the text with each selection's chips, and the records that bind them.
    /// `send` and a new chat's first message (`launchChat`) use it.
    func messageParts(_ text: String, clips: [Clip], threadId: String, messageId: String, rpc: RPCClient)
        async throws -> (text: String, attachments: JSON, context: JSON?) {
        let upload = Self.clipUploads(clips)
        let attachments = try await uploadImages(upload.images, threadId: threadId, messageId: messageId, rpc: rpc)
        // Each image is a chip in the message, as T3 writes its own: a reference in the
        // text (`![label](t3-context://v1/image/<id>)`) and a record that binds it to
        // the attachment (`packages/contracts/src/composerContext.ts`).
        // The chips of each clip, by the clip's index: its picture, then what the app knows.
        var chips: [Int: [String]] = [:], records: [JSON] = upload.elements
        for (i, (attachment, label)) in zip(attachments.array ?? [], upload.labels).enumerated() {
            guard let id = attachment["id"].string, let name = attachment["name"].string else { continue }
            let contextId = "image_" + String(id.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "-" }.prefix(120))
            let clean = label.map { "[]\\\r\n".contains($0) ? " " : $0 }
            let text = String(String(clean).split(separator: " ").joined(separator: " ").prefix(60))
            let shown = text.isEmpty ? "Selection" : text
            var record: [String: JSON] = [
                "version": .number(1), "kind": "image", "contextId": .string(contextId), "label": .string(shown),
                "attachmentId": .string(id), "name": .string(name),
                "mimeType": attachment["mimeType"], "sizeBytes": attachment["sizeBytes"],
            ]
            if !attachment["source"].isNull { record["source"] = attachment["source"] }
            records.append(.object(record))
            chips[i, default: []].append("![\(shown)](t3-context://v1/image/\(contextId))")
        }
        // What the app knows about each selection is a chip too. T3 keeps it out of the
        // message the user reads and gives it to the agent.
        for (e, i) in zip(upload.elements, upload.elementClips) {
            guard let id = e["contextId"].string, let label = e["label"].string else { continue }
            chips[i, default: []].append("[\(label)](t3-context://v1/element/\(id))")
        }
        // What you wrote about a selection is your own words: it stands in the message,
        // whole, after the selection's chips. No field of the record is for it.
        for (i, clip) in clips.enumerated() {
            let words = clip.comment.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if !words.isEmpty, chips[i] != nil { chips[i]?.append("\u{201C}\(words)\u{201D}") }
        }
        // A fixed line for the agent (`agentNote`), with the first selection's record: T3 gives
        // the record to the agent and keeps it out of the message the user reads.
        if let note = agentNote, let i = records.firstIndex(where: { $0["kind"].string == "element" }),
           case .object(var record) = records[i] {
            record["styles"] = .string((record["styles"]?.string ?? "") + "\n" + note)
            records[i] = .object(record)
        }
        agentNote = nil
        return (Self.textWithChips(text, clips: clips, chips: chips), attachments,
                records.isEmpty ? nil : ["version": .number(1), "records": .array(records)])
    }

    /// The `message.dispatch` command for a text, before any picture is uploaded: what T3's
    /// composer sends. A chat or machine named in the text has its record in `context`.
    func messageCommand(_ text: String, steer: Bool, threadId: String, id: String, fresh: Bool = false) -> [String: JSON] {
        var command: [String: JSON] = [
            "type": "message.dispatch",
            "commandId": .string(id),
            "threadId": .string(threadId),
            "messageId": .string(id),
            "text": .string(text),
            "attachments": [],
            "dispatchMode": ["type": "queue_after_active"],
            "createdBy": "user",
            "creationSource": "web",
        ]
        if steer && !fresh {
            command["dispatchMode"] = ["type": "start_immediately"]
            command["deliveryIntent"] = "steer"
        }
        if fresh { command["freshContext"] = true }
        let records = contextRecords(in: text)
        if !records.isEmpty { command["context"] = ["version": .number(1), "records": .array(records)] }
        return command
    }

    /// The records T3 sends with each chat and machine reference in a text
    /// (`threadContextRecord` and `environmentContextRecord` in T3). They are found from the
    /// text alone, so a reference that came from T3's field has its record too. A reference
    /// to a chat or machine this island does not know stays a plain link.
    func contextRecords(in text: String) -> [JSON] {
        var records: [JSON] = [], seen = Set<String>()
        for token in ComposerSyntax.tokens(in: text, vocabulary: .init()) {
            guard case .context(let kind, let contextId) = token.kind, seen.insert(contextId).inserted else { continue }
            let label = ComposerSyntax.contextLabel(token.label, kind: kind)
            switch kind {
            case "thread":
                guard let t = threads.values.first(where: {
                    ComposerSyntax.contextId(kind: "thread", id: $0["id"].string ?? "") == contextId
                }), let env = t["environmentId"].string, let threadId = t["id"].string else { continue }
                records.append(["version": .number(1), "kind": "thread", "contextId": .string(contextId), "label": .string(label),
                                "environmentId": .string(env), "threadId": .string(threadId), "title": .string(label)])
            case "environment":
                let envs = [environmentId].compactMap { $0 } + Array(linked.keys)
                guard let env = envs.first(where: { ComposerSyntax.contextId(kind: "environment", id: $0) == contextId }) else { continue }
                records.append(["version": .number(1), "kind": "environment", "contextId": .string(contextId),
                                "label": .string(label), "environmentId": .string(env)])
            case "review-comment":
                // A pull request picked with `#`: T3's review-comment record, kept at the pick.
                guard let record = pullRequestRecords[contextId] else { continue }
                records.append(record)
            default: continue
            }
        }
        return records
    }

    /// One context from two: the records of the text's references, then those of its selections.
    static func mergedContext(_ a: JSON?, _ b: JSON?) -> JSON? {
        let records = (a?["records"].array ?? []) + (b?["records"].array ?? [])
        return records.isEmpty ? nil : ["version": .number(1), "records": .array(records)]
    }

    /// Stores PNGs with T3 (`assets.persistChatAttachments`, base64 data URLs) and returns
    /// the attachment records `message.dispatch` takes.
    /// Each clip as one image plus a T3 `element` record with what the app knows about it.
    /// The image is the selection with its surroundings, outlined, or the close-up alone
    /// when the app gave no context or T3's limits would be passed.
    static func clipUploads(_ clips: [Clip]) -> (images: [JSON], labels: [String], elements: [JSON], elementClips: [Int]) {
        var images: [JSON] = []
        // What T3 writes on each image's chip, in the order of `images`.
        var labels: [String] = []
        var elements: [JSON] = []
        // The clip each element record is for, in the order of `elements`.
        var elementClips: [Int] = []
        let batch = UUID().uuidString.lowercased().prefix(8)
        func image(_ name: String, _ png: Data, source: JSON? = nil) -> JSON {
            var o: [String: JSON] = ["type": "image", "name": .string(name), "mimeType": "image/png",
                                     "sizeBytes": .number(Double(png.count)),
                                     "dataUrl": .string("data:image/png;base64," + png.base64EncodedString())]
            if let source { o["source"] = source }
            return .object(o)
        }
        guard let plan = clipPlan(clips) else { return ([], [], [], []) }
        for (i, (clip, p)) in zip(clips, plan).enumerated() {
            let n = i + 1
            guard let ctx = clip.context else {
                images.append(image("selection-\(n).png", clip.png))
                labels.append("Selection \(n)")
                continue
            }
            // One picture: the selection with what is around it. The whole window costs the
            // agent many tokens and seldom says more.
            let name = "selection-\(n).png"
            images.append(image(name, p.window ? ctx.surroundPNG() ?? clip.png : clip.png))
            labels.append(ctx.page.flatMap { $0.name ?? $0.hint ?? $0.text } ?? ctx.element.flatMap { $0.name ?? $0.description }
                          ?? ctx.elementText ?? "Selection \(n)")
            elements.append(ctx.elementRecord(id: "element_\(batch)_\(n)", index: n, image: name))
            elementClips.append(i)
        }
        return (images, labels, elements, elementClips)
    }

    /// The message with each clip's chips at the clip's place in the text, as the island's
    /// field showed it. A clip with no place goes to the end.
    static func textWithChips(_ text: String, clips: [Clip], chips: [Int: [String]]) -> String {
        let whole = text as NSString
        let placed = clips.indices
            .compactMap { i in chips[i].map { (at: min(max(clips[i].offset ?? whole.length, 0), whole.length), text: $0.joined(separator: " ")) } }
        var out = "", at = 0
        func space(before next: String) {
            if let last = out.last, !last.isWhitespace, let first = next.first, !first.isWhitespace { out += " " }
        }
        // `clips` is in the order of the text; the sort keeps that order for equal places.
        for chip in placed.enumerated().sorted(by: { ($0.element.at, $0.offset) < ($1.element.at, $1.offset) }).map(\.element) {
            out += whole.substring(with: NSRange(location: at, length: chip.at - at))
            at = chip.at
            space(before: chip.text)
            out += chip.text
        }
        let rest = whole.substring(from: at)
        space(before: rest)
        out += rest
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// T3's limits for one message: 100 images and 80 MiB.
    static let maxClipBytes = 80 * 1024 * 1024, maxClipImages = 100

    /// Which images each clip sends within T3's limits: first one image per clip (the
    /// window, or the close-up when that is all there is or the window does not fit), then
    /// close-ups while they fit. Nil when even one image per clip is too much.
    static func clipPlan(_ clips: [Clip]) -> [(window: Bool, detail: Bool)]? {
        guard clips.count <= maxClipImages else { return nil }
        var plan = clips.map { c in (window: c.context?.windowPNG != nil, detail: c.context?.windowPNG == nil) }
        func size(_ i: Int) -> Int { plan[i].window ? clips[i].context!.windowPNG!.count : clips[i].png.count }
        var bytes = clips.indices.reduce(0) { $0 + size($1) }
        // Over budget: send the smaller image for the clips with the biggest windows.
        for i in clips.indices.sorted(by: { size($0) > size($1) }) where bytes > maxClipBytes && plan[i].window {
            let window = clips[i].context!.windowPNG!.count, detail = clips[i].png.count
            if detail < window { plan[i] = (false, true); bytes -= window - detail }
        }
        guard bytes <= maxClipBytes else { return nil }
        var count = clips.count
        for i in clips.indices where plan[i].window && !plan[i].detail && !clips[i].context!.detailIsRedundant {
            guard count < maxClipImages, bytes + clips[i].png.count <= maxClipBytes else { continue }
            plan[i].detail = true
            bytes += clips[i].png.count
            count += 1
        }
        return plan
    }

    private func uploadImages(_ uploads: [JSON], threadId: String, messageId: String, rpc: RPCClient) async throws -> JSON {
        let result = try await rpc.call("assets.persistChatAttachments", [
            "threadId": .string(threadId), "messageId": .string(messageId), "attachments": .array(uploads),
        ])
        guard let attachments = result["attachments"].array else {
            throw AppError.protocolMismatch("persistChatAttachments returned no attachments")
        }
        return .array(attachments)
    }

    /// `request` is the request the card showed: an answer never goes to a newer one.
    func respond(decision: String, request: String? = nil) async {
        guard let req = pendingRequest, request == nil || request == req.id else { return }
        if Store.demo { onDemoRespond?(decision); return }
        guard let threadId = target?.threadId else { return }
        await dispatch(["type": "runtime-request.respond", "commandId": .string(UUID().uuidString.lowercased()),
                        "threadId": .string(threadId), "requestId": .string(req.id), "decision": .string(decision)])
    }

    /// Sends the answers to the question the card showed. False when they did not go out.
    func answer(_ answers: [String: JSON], request: String) async -> Bool {
        guard let req = pendingRequest, req.id == request else { return false }
        if Store.demo { return onDemoAnswer?(answers) ?? false }
        guard let threadId = target?.threadId else { return false }
        return await dispatch(["type": "runtime-request.respond", "commandId": .string(UUID().uuidString.lowercased()),
                               "threadId": .string(threadId), "requestId": .string(req.id), "answers": .object(answers)])
    }

    // No view reads these: a change wakes nothing.
    /// A fixed line for the agent that goes with the next message's first selection only.
    @ObservationIgnored var agentNote: String?
    /// The model routing chose for a new chat (by its new-chat key), used when it is made.
    @ObservationIgnored var newChatModels: [String: NewChatModel] = [:]
    /// Each environment's providers from `server.getConfig` (`providers(of:)`).
    @ObservationIgnored var providerCache: [String: (providers: [JSON], at: Date)] = [:]
    /// The models the routing rules name, by environment, with the rules they came from.
    @ObservationIgnored var ruleModelCache: [String: (rules: String, models: [NewChatModel])] = [:]

    /// The id of the last message `send` dispatched to an existing chat.
    @ObservationIgnored private(set) var lastSentMessageId: String?

    /// A command on the chat `key`, which need not be the island's: `commandId` and
    /// `threadId` are added.
    func command(_ fields: [String: JSON], on key: String) async -> Bool {
        guard let target = target(of: key) else { return false }
        var command = fields
        command["commandId"] = .string(UUID().uuidString.lowercased())
        command["threadId"] = .string(target.threadId)
        do { _ = try await target.rpc.call("orchestration.dispatchCommand", .object(command)); return true }
        catch { handleCommandError(error); return false }
    }

    /// The runs of the chat `key` (`orchestration.getThreadProjection`), each with its
    /// `userMessageId` and `status`.
    func runs(of key: String) async -> [JSON]? {
        guard let target = target(of: key),
              let p = try? await target.rpc.call("orchestration.getThreadProjection", ["threadId": .string(target.threadId)])
        else { return nil }
        return p["runs"].array
    }

    func interruptRun() async {
        guard let threadId = target?.threadId, let runId = targetThread?["activeRunId"].string else { return }
        await dispatch(["type": "run.interrupt", "commandId": .string(UUID().uuidString.lowercased()),
                        "threadId": .string(threadId), "runId": .string(runId)])
    }

    @discardableResult
    private func dispatch(_ command: JSON) async -> Bool {
        lastSendError = nil
        guard let rpc = target?.rpc else { lastSendError = "Not connected to the chat's environment"; return false }
        do { _ = try await rpc.call("orchestration.dispatchCommand", command); return true }
        catch { handleCommandError(error); return false }
    }

    private func handleCommandError(_ error: Error) {
        let text = "\(error)"
        lastSendError = String(text.prefix(300))
        // Schema failures mean T3 no longer accepts what this client sends.
        if text.contains("SchemaError") || text.contains("ParseError") || text.contains("Expected") {
            reportProtocolBreak("dispatchCommand rejected the command shape: \(text.prefix(400))", raw: text)
        }
    }

    // MARK: - Protocol break

    func reportProtocolBreak(_ reason: String, raw: String) {
        guard protocolBreak == nil else { return }
        let file = rpc.log.dump(reason: reason, failingFrame: raw)
        protocolBreak = ProtocolBreak(reason: reason, logFile: file, serverVersion: runtime?.serverVersion ?? "unknown")
        onAttentionNeeded?(.needsYou)
    }

    func dismissProtocolBreak() { protocolBreak = nil }

    /// A protocol break with no log, for `--ear-check` and `--render-notch` on the fake store.
    func demoProtocolBreak(_ on: Bool) {
        guard Store.demo else { return }
        protocolBreak = on ? ProtocolBreak(reason: "check", logFile: URL(fileURLWithPath: "/dev/null"), serverVersion: "check") : nil
    }

    /// Opens a T3 draft (never sent) in this app's repo with everything an agent needs to fix the client.
    func openFixDraft() {
        guard let b = protocolBreak else { return }
        let prompt = """
        The T3 Notch overlay (this repo) can no longer talk to T3 Code: its WebSocket protocol changed.

        - Built against T3 server version: \(BuildInfo.builtAgainstServerVersion) (commit \(BuildInfo.builtAgainstT3Commit))
        - Running T3 server version: \(b.serverVersion)
        - Failure: \(b.reason)
        - Raw frame log: \(b.logFile.path)

        Update the Swift client (Sources/T3Notch/RPCClient.swift and Store.swift) to the current \
        `packages/contracts` of github.com/pingdotgg/t3code at the running version. Diff \
        `packages/contracts/src/orchestrationV2.ts` and `rpc.ts` between commit \(BuildInfo.builtAgainstT3Commit) \
        and the running version, fix the client, update BuildInfo.swift, then run `make install` and check it connects.
        """
        var comps = URLComponents(string: "\(Self.appScheme)://new")!
        comps.queryItems = [URLQueryItem(name: "prompt", value: String(prompt.prefix(7900))),
                            URLQueryItem(name: "repo", value: BuildInfo.repo)]
        if let url = comps.url { NSWorkspace.shared.open(url) }
    }

    /// The desktop app's own URL scheme. Links with it go straight to the app instead of
    /// through app.t3.codes in the browser. T3 parses them in `promptLinkAppPath`
    /// (`packages/shared/src/promptLinks.ts`): `t3code://new?prompt=…&repo=…` and
    /// `t3code://threads/<environmentId>/<threadId>`.
    static let appScheme = "t3code"

    /// T3's link to a chat, under the environment's id that T3 shows it with.
    private func link(to thread: JSON?) -> URLComponents? {
        guard let t = thread, let id = t["id"].string, let env = t["environmentId"].string else { return nil }
        // Thread ids can contain ":" (e.g. "mcp:…"), so encode each path segment.
        let segment = { (s: String) in s.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/:"))) ?? s }
        return URLComponents(string: "\(Self.appScheme)://threads/\(segment(env))/\(segment(id))")
    }

    /// Makes T3's window show the chat with this key. A chat picked in the island is then the
    /// chat in T3 as well. T3 comes to the front when it takes a link, so the app that was in
    /// front gets its place back.
    /// Until then, apps change place because the island asked T3 to show a chat, not because
    /// you went somewhere else.
    private(set) var showingInT3Until = Date.distantPast

    private func showInT3(_ key: String) {
        guard !Store.demo, let url = link(to: threads[key])?.url, let t3 = t3App,
              let app = t3.bundleURL else { return }
        let front = NSWorkspace.shared.frontmostApplication
        showingInT3Until = Date().addingTimeInterval(2.5)
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        NSWorkspace.shared.open([url], withApplicationAt: app, configuration: configuration)
        guard let front, front.processIdentifier != t3.processIdentifier else { return }
        Task {
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(100))
                let now = NSWorkspace.shared.frontmostApplication?.processIdentifier
                if now == t3.processIdentifier { front.activate(); return }
                if now != front.processIdentifier { return } // the user went somewhere else
            }
        }
    }

    /// Opens the focused chat in T3. With `prompt`, T3 fills its chat box with it (its own
    /// prompt-link format; T3 asks first if that chat already has a draft).
    func openTargetInT3(prompt: String? = nil) {
        // A linked environment's chat opens under that environment's id, as T3 shows it.
        guard var comps = link(to: targetThread) else {
            t3App?.activate()
            return
        }
        if let prompt, !prompt.isEmpty {
            comps.queryItems = [URLQueryItem(name: "prompt", value: String(prompt.prefix(7900)))]
        }
        if let url = comps.url { NSWorkspace.shared.open(url) }
    }
}

/// User settings, kept in UserDefaults.
enum Settings {
    /// Global shortcut that shows or hides the island. ⌥Space by default.
    static var showIslandKey: KeyBinding {
        get { binding("showIslandKey") ?? .showIsland }
        set { setBinding(newValue, "showIslandKey") }
    }

    /// Global shortcut that hides or shows the status dot. ⌥⇧Space by default; nil when
    /// unbound (the Status dot switch in settings does the same).
    static var toggleDotKey: KeyBinding? {
        get { optionalBinding("toggleDotKey", default: .toggleDot) }
        set { setOptionalBinding(newValue, "toggleDotKey") }
    }

    /// Global shortcut that marks the last sent selection as sent to the wrong chat. ⌥⇧W by
    /// default; nil when unbound (the control in the sent notice does the same).
    static var wrongRouteKey: KeyBinding? {
        get { optionalBinding("wrongRouteKey", default: .wrongRoute) }
        set { setOptionalBinding(newValue, "wrongRouteKey") }
    }


    /// The island's shortcut for the chat list. ⌘K by default.
    static var showChatsKey: KeyBinding {
        get { binding("showChatsKey") ?? .showChats }
        set { setBinding(newValue, "showChatsKey") }
    }

    /// The island's shortcut for opening the chat in T3. ⌘O by default; nil when unbound
    /// (the arrow in the island's header does the same).
    static var openInT3Key: KeyBinding? {
        get { optionalBinding("openInT3Key", default: .openInT3) }
        set { setOptionalBinding(newValue, "openInT3Key") }
    }

    /// Stored for a shortcut that was unbound, so it is not the default again.
    private static let unbound = "none"

    private static func optionalBinding(_ key: String, default fallback: KeyBinding) -> KeyBinding? {
        UserDefaults.standard.string(forKey: key) == unbound ? nil : binding(key) ?? fallback
    }

    private static func setOptionalBinding(_ b: KeyBinding?, _ key: String) {
        if let b { setBinding(b, key) } else { UserDefaults.standard.set(unbound, forKey: key) }
    }

    private static func binding(_ key: String) -> KeyBinding? {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(KeyBinding.self, from: $0) }
    }

    private static func setBinding(_ b: KeyBinding, _ key: String) {
        UserDefaults.standard.set(try? JSONEncoder().encode(b), forKey: key)
    }

    /// While the agent works, also show its commands and tool steps, not only its thinking.
    /// Off by default: commands can be long.
    /// Show the agent's thinking and steps in the reply's place while it works. Off: the reply
    /// stays, and one line names the step.
    static var showThinking: Bool {
        get { UserDefaults.standard.bool(forKey: "showThinking") }
        set { UserDefaults.standard.set(newValue, forKey: "showThinking") }
    }

    /// Peek at the focused chat when the pointer moves onto the notch. On by default.
    /// ⏎ steers the running turn and ⌘⏎ queues after it. Off: the other way round. On by
    /// default. When no turn runs, both start one.
    static var enterSteers: Bool {
        get { UserDefaults.standard.object(forKey: "enterSteers") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "enterSteers") }
    }

    /// The island's message and T3's message field are one draft while both show the same
    /// chat. On by default.
    static var syncDraft: Bool {
        get { UserDefaults.standard.object(forKey: "syncDraft") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "syncDraft") }
    }

    static var expandOnHover: Bool {
        get { UserDefaults.standard.object(forKey: "expandOnHover") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "expandOnHover") }
    }

    /// The modifiers to hold for select mode (`SelectTrigger.keys`): two or more of ⌃⌥⇧⌘.
    /// ⌃⌥ by default.
    static var selectHoldKeys: NSEvent.ModifierFlags {
        get {
            let raw = UserDefaults.standard.object(forKey: "selectHoldKeys") as? UInt
            let keys = NSEvent.ModifierFlags(rawValue: raw ?? 0).intersection(SelectTrigger.candidates)
            return SelectTrigger.usable(keys) ? keys : [.control, .option]
        }
        set { UserDefaults.standard.set(newValue.intersection(SelectTrigger.candidates).rawValue, forKey: "selectHoldKeys") }
    }

    /// Select mode freezes the screens as it starts, so what you pick holds still (a menu, a
    /// tooltip, a video). Off by default: the screen stays live.
    static var selectFreeze: Bool {
        get { UserDefaults.standard.bool(forKey: "selectFreeze") }
        set { UserDefaults.standard.set(newValue, forKey: "selectFreeze") }
    }

    /// A pick opens a comment field before it goes anywhere. On by default. Off: the click
    /// does the default action at once.
    static var selectComment: Bool {
        get { UserDefaults.standard.object(forKey: "selectComment") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "selectComment") }
    }

    /// ⏎ on a pick sends it to the chat at once; ⌘⏎ adds it to the island's next message.
    /// Off (the default): the other way round.
    static var selectSends: Bool {
        get { UserDefaults.standard.bool(forKey: "selectSends") }
        set { UserDefaults.standard.set(newValue, forKey: "selectSends") }
    }

    /// Holding the select keys (⌃⌥ by default) in any app shows select mode. On by default.
    static var controlOptionSelect: Bool {
        get { UserDefaults.standard.object(forKey: "controlOptionSelect") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "controlOptionSelect") }
    }

    /// The ear beside the notch shows a chat's title for a moment when its run ends. On by default.
    static var showFinishedChats: Bool {
        get { UserDefaults.standard.object(forKey: "showFinishedChats") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "showFinishedChats") }
    }

    /// Pop the island open when the focused chat's run ends. On by default.
    static var showWhenChatFinishes: Bool {
        get { Store.demo || (UserDefaults.standard.object(forKey: "showWhenChatFinishes") as? Bool ?? true) }
        set { UserDefaults.standard.set(newValue, forKey: "showWhenChatFinishes") }
    }
}
