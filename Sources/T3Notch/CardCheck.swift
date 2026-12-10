import AppKit
@_spi(Checks) @_spi(Eval) import NotchRouter
import Carbon.HIToolbox
import SwiftUI

/// Checks of the comment card's routing states, with no API key and no T3.
///
/// - `T3Notch --render-card <dir>` draws the card in each state to PNG files in `<dir>` and quits.
///   It needs no screen and no permission.
/// - `T3Notch --select --select-dry --select-route routed|suggested [--select-route-delay s]`
///   runs select mode on fake chats, and after the click a forced answer comes to the card
///   (after 0.8 s by default, so the update shows). ⏎ with the routed chat chosen by the model
///   shows the landing mark in the island.
/// - `T3Notch --sent-notice [routed]` shows the closed notch's notice of a sent selection on
///   the fake chats, 1.5 s after launch. It sends nothing.
@MainActor
enum SelectRouteCheck {
    enum Kind: String { case routed, suggested }

    nonisolated(unsafe) static var kind: Kind?
    /// `--sent-notice [routed]`: shows the notice of a sent selection on the fake chats.
    nonisolated(unsafe) static var notice: Bool?
    /// `--select-route-typing`: the card keeps its parts' frames (`measuredForCheck`).
    nonisolated(unsafe) static var measuring = false
    private static let stayId = "card-stay"
    private static let modelId = "card-model"
    /// The answer the card shows now, and whether the user swapped it.
    private static var shown: CardRoute?

    /// Reads `--select-route`. The check runs on fake chats, as the demo does.
    static func parseArguments() {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--sent-notice") {
            notice = args.indices.contains(i + 1) && args[i + 1] == "routed"
            Store.demo = true
        }
        guard let i = args.firstIndex(of: "--select-route") else { return }
        kind = args.indices.contains(i + 1) ? Kind(rawValue: args[i + 1]) ?? .routed : .routed
        measuring = args.contains("--select-route-typing")
        Store.demo = true
    }

    /// Three fake chats; the first is the last opened one.
    static func setUp(_ store: Store) {
        let now = ISO8601DateFormatter().string(from: Date())
        let chats: [JSON] = [(stayId, "Fix checkout total rounding"), (modelId, "Dark mode for settings"),
                             ("card-other", "Flaky login test in CI")].map { id, title in
            .object(["id": .string(id), "title": .string(title), "projectId": "p-card", "providerInstanceId": "claudeAgent",
                     "lineage": ["parentThreadId": .null], "createdAt": .string(now), "updatedAt": .string(now),
                     "status": "idle", "activityRunStatus": "idle", "deletedAt": .null, "archivedAt": .null,
                     "settledAt": .null, "pinnedAt": .null, "branch": .null, "pendingRuntimeRequest": .null])
        }
        store.demoConnect()
        store.demoApply(["kind": "snapshot", "snapshot": [
            "snapshotSequence": .number(1), "threads": .array(chats),
            "projects": .array([["id": "p-card", "title": "shop-web", "workspaceRoot": "/tmp/shop-web"]]
                + (CommandLine.arguments.contains("--select-new-chat")
                    ? [["id": "p-docs", "title": "docs-site", "workspaceRoot": "/tmp/docs-site",
                        "projectIcon": ["kind": "lucide", "name": "book-open", "color": "sky"]]] : [])),
        ]])
        store.focusedThreadId = ChatKey.make("demo", stayId)
        print("select-route-check: \(kind?.rawValue ?? (notice != nil ? "sent notice" : "?")) on fake chats")
        fflush(stdout)
    }

    /// The forced answer comes to the card a moment after the capture, as a real one would.
    static func arm(_ kind: Kind, select: inout ClipController.Select, panel: PanelController,
                    show: @escaping (CardRoute?) -> Void) {
        let args = CommandLine.arguments
        let delay = args.firstIndex(of: "--select-route-delay").flatMap {
            args.indices.contains($0 + 1) ? Double(args[$0 + 1]) : nil
        } ?? 0.8
        let stay = CardRoute.Chat(key: ChatKey.make("demo", stayId), title: "Fix checkout total rounding")
        let model = CardRoute.Chat(key: ChatKey.make("demo", modelId), title: "Dark mode for settings")
        let route = CardRoute(stay: stay, model: model, toModel: kind == .routed)
        shown = nil
        let capture = select.onCapture
        select.onCapture = { image, app, window, host, path, element, pickedBy, devContext, sourceFile, pickedText in
            capture(image, app, window, host, path, element, pickedBy, devContext, sourceFile, pickedText)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard shown == nil, !measuring else { return }
                shown = route
                show(route)
            }
        }
        let choose = select.chooseRoute
        select.chooseRoute = { id in
            shown?.toModel = id == model.key
            shown?.chosen = true
            choose(id)
        }
        if args.contains("--select-route-tab") { tabCheck(panel: panel, stay: stay, model: model) }
        if args.contains("--select-new-chat") { newChatCheck(panel: panel) }
        if args.contains("--select-esc-note"), !escNoteStarted { escNoteStarted = true; escNoteCheck(panel: panel) }
        if measuring { typingCheck(panel: panel, select: &select, stay: stay, show: { shown = $0; show($0) }) }
        // The model's choice (not the user's) lands: the island marks where it went.
        let pick = select.onPick
        select.onPick = { [weak panel] image, rect, comment, now in
            if let r = shown, r.toModel, !r.chosen, let panel {
                panel.store.focusedThreadId = r.model.key
                panel.showRouted(r.model.key)
            }
            pick(image, rect, comment, now)
        }
    }

    /// `--select-new-chat [--select-shot <folder>]` (with `--select --select-dry --select-route
    /// suggested`): ⌘N in select mode, through the card's key tap (its callback, which gets no
    /// keys on a locked screen). A click on a made-up selection opens the card and a note is
    /// written. ⌘N on the card opens the projects; Esc closes them. The chat list opens, ⌘N there
    /// opens the projects, ⌫ in the empty search goes back to the chats, and ⌘N again. A forced
    /// routing answer puts docs-site first. ⌃N and ⌃P move, ⏎ picks docs-site. The card must be
    /// open with the same note and selection, going to a new chat in docs-site, and T3 not asked
    /// to show anything. Then ⏎ (sends nothing with `--select-dry`): the note lands in the island
    /// on that new chat. Exits 0 on a pass, 1 on a fail.
    private static func newChatCheck(panel: PanelController) {
        @Sendable func log(_ s: String) { print("select-new-chat: " + s); fflush(stdout) }
        @Sendable func done(_ ok: Bool, _ why: String) {
            log((ok ? "PASS" : "FAIL") + " " + why)
            exit(ok ? 0 : 1)
        }
        let args = CommandLine.arguments
        let shots = args.firstIndex(of: "--select-shot").flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
        let docs = ChatKey.newChat(project: ChatKey.make("demo", "p-docs"))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { @MainActor [weak panel] in
            guard let panel, let clipper = panel.clipperForCheck else { return done(false, "select mode did not start") }
            var reports: [String] = []
            panel.store.onReportOpenForCheck = { id in reports.append(id) }
            let state = clipper.stateForCheck
            @MainActor func card() -> NSWindow? { clipper.cardWindowForCheck }
            @MainActor func post(_ code: Int, _ chars: String, _ mods: NSEvent.ModifierFlags = []) {
                guard let window = card(), let e = NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, characters: chars, charactersIgnoringModifiers: chars,
                    isARepeat: false, keyCode: UInt16(code)) else { return done(false, "no card window") }
                NSApp.postEvent(e, atStart: false)
            }
            /// A key into the card's key tap. True: the tap kept it from the app in front.
            @MainActor func tap(_ code: Int, _ flags: CGEventFlags) -> Bool {
                guard let e = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: true) else { return false }
                e.flags = flags
                guard let kept = clipper.feedKeyForCheck(e) else { done(false, "the card's key tap is off"); return false }
                return kept
            }
            @MainActor func list() -> String {
                let rows = panel.store.pickerRows(state.picker)
                return "list \(state.chatsOpen ? state.picker.projects ? "projects" : "chats" : "closed"), row \(state.picker.index) of \(rows.count)"
                    + (state.picker.projects ? ": " + rows.map { r in panel.store.newChatProject(r["key"].string)?["title"].string ?? "?" }.joined(separator: ", ") : "")
            }
            @MainActor func shot(_ name: String) {
                guard let shots else { return }
                saveCard(name, in: shots, clipper: clipper, log: log)
            }
            let screen = NSScreen.screens.first.map { ScreenSpace.rect(of: $0) } ?? .zero
            clipper.annotateForCheck(CGRect(x: screen.minX + 200, y: screen.minY + 150, width: 300, height: 120))
            // The forced answer: docs-site is where a new chat belongs.
            clipper.newChatRoutingForCheck.answerForCheck = (0.4, [docs: 0.9])
            let note = "Fix the padding here"
            var selection: CGRect?
            let steps: [(Double, @MainActor () -> Void)] = [
                (0.6, {
                    guard let window = card() else { return done(false, "no card window") }
                    if !(window.firstResponder is NSTextView), let field = window.contentView?.firstEditableText {
                        window.makeFirstResponder(field) // a locked screen gives no window the keyboard
                    }
                    guard let editor = window.firstResponder as? NSTextView else { return done(false, "the note field has no focus") }
                    editor.insertText(note, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
                    selection = state.selection
                    log("note \"\(state.comment)\", chat \(panel.store.focusedThreadId ?? "none")")
                }),
                (1.2, {
                    let a = tap(kVK_ANSI_A, []), copy = tap(kVK_ANSI_C, .maskCommand), down = tap(kVK_ANSI_N, .maskControl)
                    let n = tap(kVK_ANSI_N, .maskCommand)
                    log("card: tap kept a \(a), ⌘C \(copy), ⌃N \(down), ⌘N \(n); route \(state.route.map { $0.destination.title } ?? "none"); \(list())")
                    guard !a, !copy, !down else { return done(false, "the tap kept a key that is not ⌘N") }
                    guard n, state.chatsOpen, state.picker.projects, !state.picker.projectsFromList else {
                        return done(false, "⌘N on the card did not open the projects")
                    }
                }),
                (0.8, {
                    log("⌘N list: \(list())")
                    guard panel.store.pickerRows(state.picker).first?["key"].string == docs else {
                        return done(false, "the forced answer did not put docs-site first")
                    }
                    shot("select-new-chat-picker.png")
                    post(kVK_Escape, "\u{1b}")
                }),
                (0.5, {
                    log("after Esc: \(list()), note \"\(state.comment)\"")
                    guard !state.chatsOpen else { return done(false, "Esc did not close the projects") }
                    state.onChats?(true)
                }),
                (0.5, {
                    guard state.chatsOpen, !state.picker.projects else { return done(false, "the chat list did not open") }
                    let n = tap(kVK_ANSI_N, .maskCommand)
                    log("chat list: ⌘N kept \(n); \(list())")
                    guard n, state.picker.projects, state.picker.projectsFromList else {
                        return done(false, "⌘N in the chat list did not open the projects")
                    }
                    post(kVK_Delete, "\u{7f}")
                }),
                (0.5, {
                    log("after ⌫: \(list())")
                    guard state.chatsOpen, !state.picker.projects else { return done(false, "⌫ did not go back to the chats") }
                    _ = tap(kVK_ANSI_N, .maskCommand)
                }),
                (0.9, {
                    log("⌘N again: \(list())")
                    guard state.picker.projects else { return done(false, "⌘N did not open the projects again") }
                    post(kVK_ANSI_N, "\u{0e}", .control)
                }),
                (0.3, {
                    log("after ⌃N: \(list())")
                    guard state.picker.index == 1 else { return done(false, "⌃N did not move down") }
                    post(kVK_ANSI_P, "\u{10}", .control)
                }),
                (0.3, {
                    log("after ⌃P: \(list())")
                    guard state.picker.index == 0 else { return done(false, "⌃P did not move up") }
                    post(kVK_Return, "\r")
                }),
                (0.6, {
                    let open = !clipper.finishedForCheck && panel.clipperForCheck === clipper && state.phase == .annotate
                    log("after ⏎: card open \(open), \(list()), goes to \(panel.store.focusedThreadId ?? "none"), "
                        + "card says \(state.destinationProject != nil ? "New chat in " : "")\(state.destination), "
                        + "note \"\(state.comment)\", selection same \(state.selection == selection && selection != nil)")
                    guard open else { return done(false, "the card closed") }
                    guard !state.chatsOpen else { return done(false, "the list stayed open") }
                    guard panel.store.focusedThreadId == docs, state.destinationIsNew,
                          state.destinationProject?["title"].string == "docs-site", state.route == nil else {
                        return done(false, "the card does not go to a new chat in docs-site")
                    }
                    guard state.comment == note else { return done(false, "the note changed") }
                    guard state.selection == selection, selection != nil else { return done(false, "the selection changed") }
                    guard reports.isEmpty else { return done(false, "T3 was asked to show \(reports) while the card was open") }
                    if let window = card(), !(window.firstResponder is NSTextView), let field = window.contentView?.firstEditableText {
                        window.makeFirstResponder(field)
                    }
                    shot("select-new-chat-card.png")
                    post(kVK_Return, "\r")
                }),
                (1.5, {
                    let clip = panel.ui.clips.last
                    log("after ⏎: card open \(panel.clipperForCheck != nil), chat \(panel.store.focusedThreadId ?? "none"), "
                        + "clips \(panel.ui.clips.count), comment \"\(clip?.comment ?? "")\"")
                    guard panel.clipperForCheck == nil else { return done(false, "⏎ did not end the card") }
                    guard clip?.comment == note, panel.store.focusedThreadId == docs else {
                        return done(false, "the note did not land on the new chat in docs-site")
                    }
                    done(true, "⌘N opened the projects on the card and in its list, the keys worked, and the pick kept the note")
                }),
            ]
            @MainActor func run(_ i: Int) {
                guard i < steps.count else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + steps[i].0) { @MainActor in steps[i].1(); run(i + 1) }
            }
            run(0)
        }
    }

    private static var escNoteStarted = false

    /// `--select-esc-note [--select-shot <folder>]` (with `--select --select-dry --select-route
    /// suggested`): Esc on the card keeps its note for the next card (`ClipController.LeftNote`).
    /// A note is written on a pick and Esc closes the card: nothing goes to the island. The next
    /// card on the same pick starts with the note. Two minutes on (the clock set back), a card on
    /// the same pick still does, and one on another pick does not. A note written and closed with
    /// Esc comes back on another pick at once; ⏎ sends it, and the card after that is empty. Exits
    /// 0 on a pass, 1 on a fail.
    private static func escNoteCheck(panel: PanelController) {
        @Sendable func log(_ s: String) { print("select-esc-note: " + s); fflush(stdout) }
        @Sendable func done(_ ok: Bool, _ why: String) {
            log((ok ? "PASS" : "FAIL") + " " + why)
            exit(ok ? 0 : 1)
        }
        let args = CommandLine.arguments
        let shots = args.firstIndex(of: "--select-shot").flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
        let screen = NSScreen.screens.first.map { ScreenSpace.rect(of: $0) } ?? .zero
        let here = CGRect(x: screen.minX + 200, y: screen.minY + 150, width: 300, height: 120)
        let there = CGRect(x: screen.minX + 620, y: screen.minY + 300, width: 240, height: 90)
        let note = "Fix the padding here"
        @MainActor func clipper() -> ClipController? { panel.clipperForCheck }
        @MainActor func key(_ code: Int, _ chars: String) {
            guard let window = clipper()?.cardWindowForCheck, let e = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: chars, charactersIgnoringModifiers: chars,
                isARepeat: false, keyCode: UInt16(code)) else { return done(false, "no card window") }
            NSApp.postEvent(e, atStart: false)
        }
        /// Opens select mode if it is not open, and a card on `rect`.
        @MainActor func open(_ rect: CGRect) {
            if clipper() == nil { panel.selectHold(true) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { @MainActor in
                guard let c = clipper() else { return done(false, "select mode did not start") }
                c.annotateForCheck(rect)
            }
        }
        @MainActor func comment() -> String { clipper()?.stateForCheck.comment ?? "(no card)" }
        @MainActor func write() {
            guard let window = clipper()?.cardWindowForCheck else { return done(false, "no card window") }
            if !(window.firstResponder is NSTextView), let field = window.contentView?.firstEditableText {
                window.makeFirstResponder(field) // a locked screen gives no window the keyboard
            }
            guard let editor = window.firstResponder as? NSTextView else { return done(false, "the note field has no focus") }
            editor.insertText(note, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        }
        @MainActor func age(_ seconds: TimeInterval) { ClipController.leftNote?.at = Date().addingTimeInterval(-seconds) }
        let clipsBefore = panel.ui.clips.count
        let steps: [(Double, @MainActor () -> Void)] = [
            (0.3, { ClipController.leftNote = nil; open(here) }),
            (1.0, { write(); log("card 1 on a pick: note \"\(comment())\"; Esc") }),
            (0.2, { key(kVK_Escape, "\u{1b}") }),
            (0.8, {
                log("after Esc: card open \(clipper() != nil), clips \(panel.ui.clips.count), left note \(ClipController.leftNote?.text ?? "none")")
                guard clipper() == nil else { return done(false, "Esc did not close the card") }
                guard panel.ui.clips.count == clipsBefore else { return done(false, "Esc put the pick in the island") }
                guard ClipController.leftNote?.text == note else { return done(false, "Esc did not keep the note") }
                open(here)
            }),
            (1.0, {
                log("card 2 on the same pick: note \"\(comment())\"")
                guard comment() == note else { return done(false, "the next card on the same pick did not start with the note") }
                if let shots, let c = clipper() { saveCard("select-esc-note-back.png", in: shots, clipper: c, log: log) }
                key(kVK_Escape, "\u{1b}")
            }),
            (0.8, { age(ClipController.anyPickWindow + 60); open(here) }),
            (1.0, {
                log("card 3 on the same pick, 3 minutes on: note \"\(comment())\"")
                guard comment() == note else { return done(false, "a card on the same pick 3 minutes on did not start with the note") }
                key(kVK_Escape, "\u{1b}")
            }),
            (0.8, { age(ClipController.anyPickWindow + 60); open(there) }),
            (1.0, {
                log("card 4 on another pick, 3 minutes on: note \"\(comment())\"")
                guard comment().isEmpty else { return done(false, "a card on another pick 3 minutes on brought the note back") }
                write()
                key(kVK_Escape, "\u{1b}")
            }),
            (0.8, { open(here) }),
            (1.0, {
                log("card 5 on another pick at once: note \"\(comment())\"; ⏎")
                guard comment() == note else { return done(false, "a card on another pick at once did not start with the note") }
                key(kVK_Return, "\r")
            }),
            (1.5, {
                let clip = panel.ui.clips.last
                log("after ⏎: card open \(clipper() != nil), clips \(panel.ui.clips.count), comment \"\(clip?.comment ?? "")\", "
                    + "left note \(ClipController.leftNote?.text ?? "none")")
                guard clipper() == nil, clip?.comment == note else { return done(false, "⏎ did not send the note") }
                guard ClipController.leftNote == nil else { return done(false, "a sent note is kept to come back") }
                open(here)
            }),
            (1.0, {
                log("card 6 after the send: note \"\(comment())\"")
                guard comment().isEmpty else { return done(false, "a sent note came back") }
                key(kVK_Escape, "\u{1b}")
                done(true, "Esc kept the note for the same pick and for any pick within two minutes, and a sent note did not come back")
            }),
        ]
        @MainActor func run(_ i: Int) {
            guard i < steps.count else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + steps[i].0) { @MainActor in steps[i].1(); run(i + 1) }
        }
        run(0)
    }

    /// `--select-route-tab` (with `--select --select-dry --select-route suggested`): a click on
    /// a made-up selection opens the card, a note is written with the caret inside it, and ⇥
    /// goes through the app's event queue once the suggestion shows. A moment later the card must
    /// still be open with the same note, caret and selection, on the suggested chat, and T3 must
    /// not have been asked to show the chat: T3 comes to the front then and takes the card's
    /// keyboard. Then ⏎ (sends nothing with `--select-dry`): the note must land in the island on
    /// the suggested chat, and T3 hear of that chat. Exits 0 on a pass, 1 on a fail.
    private static func tabCheck(panel: PanelController, stay: CardRoute.Chat, model: CardRoute.Chat) {
        func log(_ s: String) { print("select-route-tab: " + s); fflush(stdout) }
        func done(_ ok: Bool, _ why: String) {
            log((ok ? "PASS" : "FAIL") + " " + why)
            exit(ok ? 0 : 1)
        }
        func key(_ code: Int, _ chars: String, to window: NSWindow?) {
            guard let window, let e = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: chars, charactersIgnoringModifiers: chars,
                isARepeat: false, keyCode: UInt16(code)) else { return done(false, "no card window") }
            NSApp.postEvent(e, atStart: false)
        }
        // Each chat reported to T3 as opened, and whether the card was open then.
        var reports: [(chat: String, cardOpen: Bool)] = []
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak panel] in
            guard let panel, let clipper = panel.clipperForCheck else { return done(false, "select mode did not start") }
            panel.store.onReportOpenForCheck = { [weak panel] id in
                reports.append((id, panel?.clipperForCheck != nil))
                log("T3 asked to show \(id), card open \(panel?.clipperForCheck != nil)")
            }
            let screen = NSScreen.screens.first.map { ScreenSpace.rect(of: $0) } ?? .zero
            clipper.annotateForCheck(CGRect(x: screen.minX + 200, y: screen.minY + 200, width: 300, height: 160))
            let note = "Fix the padding here"
            var selection: CGRect?
            // The suggestion comes 0.8 s after the capture: write the note before it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                let state = clipper.stateForCheck
                guard let window = clipper.cardWindowForCheck else { return done(false, "no card window") }
                // A locked screen gives no window the keyboard: focus the field as the card would.
                if !(window.firstResponder is NSTextView), let field = window.contentView?.firstEditableText {
                    window.makeFirstResponder(field)
                    log("card window key \(window.isKeyWindow); field focused by the check")
                }
                guard let editor = window.firstResponder as? NSTextView else { return done(false, "the comment field has no focus") }
                editor.insertText(note, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
                editor.selectedRange = NSRange(location: 3, length: 0)
                selection = state.selection
                log("note \"\(state.comment)\", caret 3, chat \(panel.store.focusedThreadId ?? "none")")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                let state = clipper.stateForCheck
                guard state.route == CardRoute(stay: stay, model: model, toModel: false) else {
                    return done(false, "no suggestion on the card")
                }
                log("suggestion shows; ⇥")
                key(kVK_Tab, "\t", to: clipper.cardWindowForCheck)
                // T3 hears of a chosen chat 0.6 s after the choice: look after that.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                    let editor = clipper.cardWindowForCheck?.firstResponder as? NSTextView
                    let open = !clipper.finishedForCheck && panel.clipperForCheck === clipper && state.phase == .annotate
                    let caret = editor?.selectedRange.location
                    let chat = panel.store.focusedThreadId
                    log("card open \(open), note \"\(state.comment)\", caret \(caret.map(String.init) ?? "none"), "
                        + "selection same \(state.selection == selection && selection != nil), "
                        + "goes to \(state.route?.destination.key ?? "none"), chat \(chat ?? "none"), island \(panel.mode)")
                    guard open else { return done(false, "the card closed") }
                    guard state.comment == note else { return done(false, "the note changed") }
                    guard caret == 3 else { return done(false, "the caret moved") }
                    guard state.selection == selection, selection != nil else { return done(false, "the selection changed") }
                    guard state.route?.toModel == true, chat == model.key else { return done(false, "the chat did not change") }
                    guard !reports.contains(where: \.cardOpen) else {
                        return done(false, "T3 was asked to show the chat while the card was open: T3 comes to the front and the card closes")
                    }
                    log("⏎")
                    key(kVK_Return, "\r", to: clipper.cardWindowForCheck)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        let clip = panel.ui.clips.last
                        log("after ⏎: card open \(panel.clipperForCheck != nil), island \(panel.mode), "
                            + "chat \(panel.store.focusedThreadId ?? "none"), clips \(panel.ui.clips.count), "
                            + "comment \"\(clip?.comment ?? "")\"")
                        guard panel.clipperForCheck == nil else { return done(false, "⏎ did not end the card") }
                        guard clip?.comment == note, panel.store.focusedThreadId == model.key else {
                            return done(false, "the note did not land on the suggested chat")
                        }
                        guard reports.last?.chat == model.key else { return done(false, "T3 did not hear of the chat after the card") }
                        done(true, "⇥ took the suggestion, kept the note, and T3 heard of the chat after the card")
                    }
                }
            }
        }
    }

    /// `--select-route-typing` (with `--select --select-dry --select-route suggested`): a click
    /// on a made-up selection opens the card, and a 60-character note is typed one key at a
    /// time, about 9 keys a second, with a rest after the comma. Routing runs as in the app: the
    /// router module's session, with a fake model. The anchor (before the note) moves the
    /// selection to one chat; each read of the note answers another chat, more strongly as it
    /// goes, which the phone's old rule would show at once. The card must change once (the
    /// anchor) and no more. After the note, ⇥ takes the other chat and a sure answer comes: the
    /// card must not change. On each frame of the display it reads where the card's parts are
    /// laid out (`measuredForCheck`) and the card window's frame. Nothing but the typed text may
    /// move: the card's and the field's top-left corners, the row's height and width, the hint,
    /// the name's start and the chip's end stay put; the row moves down only as the field grows
    /// a line; and the name keeps its width while its text stays the same. The card's chat list
    /// keeps its order. Prints the largest move of each part, and exits 0 on a pass, 1 on a fail.
    private static func typingCheck(panel: PanelController, select: inout ClipController.Select, stay: CardRoute.Chat,
                                    show: @escaping (CardRoute?) -> Void) {
        @Sendable func log(_ s: String) { print("select-route-typing: " + s); fflush(stdout) }
        @Sendable func done(_ ok: Bool, _ why: String) {
            log((ok ? "PASS" : "FAIL") + " " + why)
            exit(ok ? 0 : 1)
        }
        let model = ChatKey.make("demo", modelId), other = ChatKey.make("demo", "card-other")
        let titles = [stay.key: stay.title, model: "Dark mode for settings", other: "Flaky login test in CI"]
        let chats = titles.map { RouteChat(key: $0.key, title: $0.value, project: "shop-web", projectKey: "demo/p-card") }
            .sorted { $0.key == stay.key || ($1.key != stay.key && $0.key < $1.key) }
        guard let session = RouterSession(RouterSetup(lastOpened: stay.key, candidates: chats,
                                                      projects: [RouterProject(key: "demo/p-card", title: "shop-web")],
                                                      model: TypingModel(stay: stay.key, model: model, other: other)))
        else { return done(false, "no routing session") }
        typingSession = session
        var changes = 0
        var state: ClipState?
        session.onState = { s in
            let route = CardRoute.from(s, lastOpened: stay, title: { titles[$0] ?? "Chat" })
            if route != state?.route { changes += 1 }
            log("card \(route.map { ($0.toModel ? "moved to " : "suggests ") + Router.short($0.model.key) } ?? "nothing")")
            show(route)
        }
        let capture = select.onCapture
        select.onCapture = { image, app, window, host, path, element, pickedBy, devContext, sourceFile, pickedText in
            capture(image, app, window, host, path, element, pickedBy, devContext, sourceFile, pickedText)
            session.capture(RouterCapture(app: "Safari", window: "Made-up page"), signals: RouteCaseSignals(), evidence: [])
        }
        select.noteChanged = { session.noteChanged($0) }
        let choose = select.chooseRoute
        select.chooseRoute = { id in
            session.choose(id, how: "tab")
            choose(id)
        }
        let expected = 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { @MainActor [weak panel] in
            guard let panel, let clipper = panel.clipperForCheck else { return done(false, "select mode did not start") }
            state = clipper.stateForCheck
            let state = clipper.stateForCheck
            let screen = NSScreen.screens.first.map { ScreenSpace.rect(of: $0) } ?? .zero
            clipper.annotateForCheck(CGRect(x: screen.minX + 200, y: screen.minY + 150, width: 300, height: 120))
            let note = "Move the save button under the form, and make it full width."
            precondition(note.count == 60)
            let comma = note.firstIndex(of: ",").map { note.distance(from: note.startIndex, to: $0) } ?? 0
            var editor: NSTextView?
            var samples: [(t: Double, f: [String: CGRect], window: CGRect, name: String, chip: String?)] = []
            let start = ContinuousClock.now
            let probe = FrameProbe { [weak clipper] in
                guard let clipper, let window = clipper.cardWindowForCheck else { return }
                let t = (ContinuousClock.now - start).seconds
                samples.append((t, state.framesForCheck, window.frame,
                                state.route?.destination.title ?? state.destination, state.route?.other.title))
            }
            var listBefore: [String] = []
            // `--select-shot <folder>`: the card at each step, as PNG files.
            let args = CommandLine.arguments
            let shots = args.firstIndex(of: "--select-shot").flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
            if let shots {
                // The anchor shown; mid-note, before and after the read at the comma; the note's end and its read; after ⇥.
                for (at, name) in [(1.3, "1-anchor"), (4.6, "2-typing"), (5.9, "3-read-at-comma"), (9.3, "4-note-read"),
                                   (10.4, "5-after-tab")] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + at) { saveCard(name + ".png", in: shots, clipper: clipper, log: log) }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                guard let window = clipper.cardWindowForCheck else { return done(false, "no card window") }
                if !(window.firstResponder is NSTextView), let field = window.contentView?.firstEditableText {
                    window.makeFirstResponder(field) // a locked screen gives no window the keyboard
                }
                guard let e = window.firstResponder as? NSTextView else { return done(false, "the note field has no focus") }
                editor = e
                listBefore = panel.store.pickerRows(state.picker).compactMap { $0["key"].string }
                probe.start(on: window)
                for (i, ch) in note.enumerated() {
                    // A rest after the comma, as a typist makes: routing reads the note there.
                    let rest = i > comma ? 0.7 : 0
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1 + Double(i) * 0.11 + rest) {
                        editor?.insertText(String(ch), replacementRange: editor?.selectedRange ?? NSRange(location: 0, length: 0))
                    }
                }
                // After the note and its read: ⇥ takes the other chat, then a sure answer must change nothing.
                DispatchQueue.main.asyncAfter(deadline: .now() + 9.2) {
                    log("note \(state.comment.count) characters; ⇥")
                    guard let w = clipper.cardWindowForCheck, let e = NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: w.windowNumber, context: nil, characters: "\t", charactersIgnoringModifiers: "\t",
                        isARepeat: false, keyCode: UInt16(kVK_Tab)) else { return done(false, "no card window") }
                    NSApp.postEvent(e, atStart: false)
                }
                var afterTab: CardRoute?
                // The sure answer comes once ⇥ has landed. A fixed delay raced the key: on a host
                // with no screen in use, macOS fires timers in batches about 0.6 s apart, and the
                // read could run before the posted ⇥ was handled.
                @MainActor func lateAnswer(tries: Int) {
                    guard state.route?.chosen != true, tries > 0 else {
                        afterTab = state.route
                        show(CardRoute.from(RouterCheckRules.state(of: RouteAnswer(pick: model, probabilities: [model: 0.97, stay.key: 0.02, other: 0.01], seconds: 0), lastOpened: stay.key), lastOpened: stay, title: { titles[$0] }))
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { finish() }
                        return
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { lateAnswer(tries: tries - 1) }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 9.3) { lateAnswer(tries: 60) }
                @MainActor func finish() {
                    probe.stop()
                    let listAfter = panel.store.pickerRows(state.picker).compactMap { $0["key"].string }
                    let reads = session.stages.filter { $0.stage == "note" }.count
                    log("the note was read \(reads) times; the chat list \(listBefore == listAfter ? "kept" : "changed") its order (\(listAfter.count) rows)")
                    guard reads > 0 else { return done(false, "routing never read the note") }
                    guard listBefore == listAfter, !listAfter.isEmpty else { return done(false, "the chat list changed its order") }
                    judge(samples: samples, afterTab: afterTab, state: state, note: note)
                }
            }
        }
        @MainActor func judge(samples: [(t: Double, f: [String: CGRect], window: CGRect, name: String, chip: String?)],
                              afterTab: CardRoute?, state: ClipState, note: String) {
            let full = samples.filter { s in ["card", "field", "row", "name", "hint"].allSatisfy { s.f[$0] != nil } }
            guard let first = full.first, full.count > 100 else { return done(false, "only \(full.count) frames measured") }
            var worst: [String: Double] = [:]
            func moved(_ part: String, _ d: Double) { worst[part] = max(worst[part] ?? 0, abs(d)) }
            var chipEnd: Double?
            // The text changes in the state a frame before its layout: count a name's width from
            // the third frame with the same text.
            var sameText = 0
            for (s, prev) in zip(full, [first] + full.dropLast()) {
                sameText = s.name == prev.name ? sameText + 1 : 0
                let card = s.f["card"]!, field = s.f["field"]!, row = s.f["row"]!, name = s.f["name"]!, hint = s.f["hint"]!
                moved("window", hypot(s.window.minX - first.window.minX, s.window.maxY - first.window.maxY))
                moved("card top-left", hypot(card.minX - first.f["card"]!.minX, card.minY - first.f["card"]!.minY))
                moved("card width", card.width - first.f["card"]!.width)
                moved("field top-left", hypot(field.minX - first.f["field"]!.minX, field.minY - first.f["field"]!.minY))
                moved("row height", row.height - CommentCard.rowHeight)
                moved("row width", row.width - first.f["row"]!.width)
                moved("row below field", (row.minY - field.maxY) - (first.f["row"]!.minY - first.f["field"]!.maxY))
                moved("card height beyond field", (card.height - field.height) - (first.f["card"]!.height - first.f["field"]!.height))
                moved("hint", hypot(hint.minX - first.f["hint"]!.minX, hint.width - first.f["hint"]!.width))
                moved("name start", name.minX - first.f["name"]!.minX)
                if sameText >= 2, let p = prev.f["name"] { moved("name width, same text", name.width - p.width) }
                if let chip = s.f["chip"] {
                    if let end = chipEnd { moved("chip end", chip.maxX - end) } else { chipEnd = chip.maxX }
                }
            }
            let fps = Double(full.count) / max(full.last!.t - first.t, 0.001)
            log(String(format: "%d frames, %.0f a second; field %.0f -> %.0f pt high", full.count, fps,
                       first.f["field"]!.height, full.last!.f["field"]!.height))
            for (part, d) in worst.sorted(by: { $0.key < $1.key }) { log(String(format: "  %-26@ largest move %5.1f pt", part as NSString, d)) }
            log("card changed \(changes) times (expected \(expected): the anchor only); after ⇥ \(afterTab.map { Router.short($0.destination.key) } ?? "none"), now \(state.route.map { Router.short($0.destination.key) } ?? "none")")
            let bad = worst.filter { $0.value > 0.5 }.map(\.key).sorted()
            guard state.comment == note else { return done(false, "the note is \"\(state.comment)\"") }
            guard bad.isEmpty else { return done(false, "moved while typing: " + bad.joined(separator: ", ")) }
            guard changes == expected else { return done(false, "the card changed \(changes) times, not \(expected): the note's answers replaced the anchor") }
            guard afterTab?.chosen == true, state.route == afterTab else { return done(false, "an answer after ⇥ changed the card") }
            done(true, "typing moved nothing, the note's answers left the anchor, the list kept its order, and ⇥ was final")
        }
    }

    /// Saves the part of the screen around the selection and the card as a PNG file.
    static func saveCard(_ name: String, in shots: String, clipper: ClipController, log: (String) -> Void) {
        guard let window = clipper.cardWindowForCheck, let selection = clipper.stateForCheck.selection else { return }
        try? FileManager.default.createDirectory(atPath: shots, withIntermediateDirectories: true)
        let full = (shots as NSString).appendingPathComponent(name)
        let capture = Process()
        capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        capture.arguments = ["-x", "-o", "-l", String(window.windowNumber), full]
        guard (try? capture.run()) != nil else { return log("could not save \(name)") }
        capture.waitUntilExit()
        // The overlay covers the screen: keep the part around the selection and the card.
        let screen = window.frame
        guard let image = NSImage(contentsOfFile: full), let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return log("could not save \(name)")
        }
        let scale = CGFloat(cg.width) / screen.width
        let origin = CGPoint(x: selection.minX - ScreenSpace.rect(of: NSScreen.screens[0]).minX, y: selection.minY)
        let area = CGRect(x: (origin.x - 40) * scale, y: (origin.y - 40) * scale, width: 420 * scale, height: 660 * scale)
        guard let part = cg.cropping(to: area),
              let png = NSBitmapImageRep(cgImage: part).representation(using: .png, properties: [:]) else { return }
        try? png.write(to: URL(fileURLWithPath: full))
        log("saved \(full)")
    }

    /// `--select-route-typing`: the routing session of the card.
    private static var typingSession: RouterSession?

    /// The model of `--select-route-typing`: the anchor moves to the model's chat (above the move
    /// level); each read of the note answers another chat, below the note's bar, so the card stays.
    struct TypingModel: RouterModel {
        let stay: String, model: String, other: String
        func outcome(_ s: RouteSelection, chats: [RouteChat], lastOpened: String, now: Date) async
            -> Result<RouteAnswer, RouteFailure> {
            let words = s.comment.split(whereSeparator: \.isWhitespace).count
            try? await Task.sleep(for: .milliseconds(words == 0 ? 500 : 300))
            let p = words == 0 ? [model: 0.88, stay: 0.08, other: 0.04]
                : words <= 8 ? [other: 0.62, model: 0.3, stay: 0.08] : [other: 0.65, model: 0.2, stay: 0.15]
            return .success(RouteAnswer(pick: p.max { $0.value < $1.value }!.key, probabilities: p, seconds: 0.3))
        }
    }

    // MARK: Pictures

    /// A made-up selection: a page with a blue bar and two lines.
    static var fakePicture: NSImage {
        NSImage(size: NSSize(width: 160, height: 100), flipped: false) { r in
            NSColor(white: 0.95, alpha: 1).setFill(); r.fill()
            NSColor.systemBlue.setFill(); NSRect(x: 0, y: 70, width: 160, height: 30).fill()
            NSColor(white: 0.6, alpha: 1).setFill(); NSRect(x: 16, y: 40, width: 100, height: 10).fill()
            NSRect(x: 16, y: 20, width: 70, height: 10).fill()
            return true
        }
    }

    /// `--sent-notice [routed]`: the closed notch shows the notice of a sent selection, 1.5 s
    /// after launch, for the focused chat. It sends nothing. `routed` also shows the "Wrong?"
    /// control and prints where its window is. `--sent-notice-click` then sends a mouse-down to
    /// that window (in the app, not at a place on the screen) and prints whether the chat list
    /// opened; it needs `T3NOTCH_ROUTE_EVAL_DIR` with a send log, where it saves the failure.
    static func showNoticeIfAsked(_ panel: PanelController) {
        guard let routed = notice else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak panel] in
            guard let panel else { return }
            panel.showSent(fakePicture, to: panel.store.targetThreadId ?? "", routed: routed, wrongRoute: routed)
            guard routed else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak panel] in
                guard let panel else { return }
                let hint = WrongRouteControl.rect(notch: panel.notchRectForCheck)
                guard let w = panel.wrongControlForCheck.windowForCheck else { print("sent-notice: FAIL: no Wrong? control"); return }
                print("sent-notice: Wrong? control window \(NSStringFromRect(w.frame)), hint \(NSStringFromRect(hint)), "
                      + "takes clicks \(!w.ignoresMouseEvents), on screen \(w.isVisible)")
                fflush(stdout)
                guard CommandLine.arguments.contains("--sent-notice-click") else { return }
                guard ProcessInfo.processInfo.environment["T3NOTCH_ROUTE_EVAL_DIR"] != nil else {
                    print("sent-notice: set T3NOTCH_ROUTE_EVAL_DIR to a scratch folder to click"); return
                }
                let mid = NSPoint(x: w.frame.width / 2, y: w.frame.height / 2)
                if let down = NSEvent.mouseEvent(with: .leftMouseDown, location: mid, modifierFlags: [], timestamp: 0,
                                                 windowNumber: w.windowNumber, context: nil, eventNumber: 0,
                                                 clickCount: 1, pressure: 1) { w.sendEvent(down) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak panel] in
                    guard let panel else { return }
                    print("sent-notice: after the click: island \(panel.mode), chat list open \(panel.pickerOpenForCheck), "
                          + "control gone \(panel.wrongControlForCheck.windowForCheck == nil)")
                    fflush(stdout)
                }
            }
        }
    }

    /// `--render-card <dir>`: the card in each state, as PNG files.
    static func renderIfAsked() {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--render-card"), args.indices.contains(i + 1) else { return }
        let dir = URL(fileURLWithPath: args[i + 1])
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stay = CardRoute.Chat(key: "a", title: "Fix checkout total rounding")
        let model = CardRoute.Chat(key: "b", title: "Dark mode for settings")
        let long = CardRoute.Chat(key: "c", title: "Rewrite the onboarding flow for the new iPad layouts and split view")
        let states: [(String, CardRoute?, Bool, String)] = [
            ("plain", nil, false, ""),
            ("plain-enter-sends", nil, true, ""),
            ("routed", CardRoute(stay: stay, model: model, toModel: true), false, "this toggle does nothing"),
            ("routed-swapped", CardRoute(stay: stay, model: model, toModel: false, chosen: true), false, "this toggle does nothing"),
            ("suggested", CardRoute(stay: stay, model: model, toModel: false), false, ""),
            ("suggested-taken", CardRoute(stay: stay, model: model, toModel: true, chosen: true), true, ""),
            ("long-names", CardRoute(stay: long, model: CardRoute.Chat(key: "d", title: "Investigate the very slow Grafana dashboards"),
                                     toModel: true), false, ""),
        ]
        // A new chat in a project: picked by hand (no route), or routing's answer.
        let home = CardRoute.Chat(key: ChatKey.newChat(project: "demo/p-home"), title: "Home")
        var modelHome = home
        modelHome.detail = "Opus 5.5 · High"
        let newStates: [(String, CardRoute?, Bool, String)] = [
            ("new-chat", nil, false, ""),
            ("routed-new", CardRoute(stay: stay, model: home, toModel: true), false, "renew the passport"),
            ("routed-new-swapped", CardRoute(stay: stay, model: home, toModel: false, chosen: true), false, ""),
            ("suggested-new", CardRoute(stay: stay, model: home, toModel: false), false, ""),
            // The model the user's rules chose for the new chat, quiet after its name.
            ("routed-new-model", CardRoute(stay: stay, model: modelHome, toModel: true), false, "plan the trip"),
            ("routed-new-model-swapped", CardRoute(stay: stay, model: modelHome, toModel: false, chosen: true), false, ""),
        ]
        CommentCard.rendering = true
        func card(_ route: CardRoute?, _ sends: Bool, _ comment: String, newChat: Bool = false) -> some View {
            let state = ClipState()
            state.destination = newChat ? home.title : stay.title
            state.destinationIsNew = newChat
            state.route = route
            state.enterSends = sends
            state.comment = comment
            return CommentCard(state: state)
        }
        func write(_ view: some View, _ name: String) {
            let renderer = ImageRenderer(content: view.padding(24).background(Color(white: 0.55)))
            renderer.scale = 2
            guard let image = renderer.nsImage, let tiff = image.tiffRepresentation,
                  let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return }
            try? png.write(to: dir.appendingPathComponent(name))
            print(name)
        }
        for (name, route, sends, comment) in states { write(card(route, sends, comment), "card-\(name).png") }
        // All of them on one sheet, named.
        write(VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(states.enumerated()), id: \.offset) { _, s in
                Text(s.0).font(.system(size: 11, weight: .medium)).foregroundStyle(.black.opacity(0.7))
                card(s.1, s.2, s.3)
            }
        }, "card-all.png")
        write(VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(newStates.enumerated()), id: \.offset) { i, s in
                Text(s.0).font(.system(size: 11, weight: .medium)).foregroundStyle(.black.opacity(0.7))
                card(s.1, s.2, s.3, newChat: i == 0)
            }
        }, "card-new-chat.png")
        // The closed notch after a selection was sent at once (`SentNoticeView`), on a 190×32
        // notch: the real notch is drawn darker so the wings show.
        let picture = fakePicture
        let notices: [(String, SentNotice)] = [
            ("sent", SentNotice(thumbnail: picture, title: "Fix checkout total rounding", routed: false)),
            ("sent-routed", SentNotice(thumbnail: picture, title: "Dark mode", routed: true)),
            ("sent-new", SentNotice(thumbnail: picture, title: "Home", routed: false, newChat: true)),
            ("sent-new-routed", SentNotice(thumbnail: picture, title: "Home", routed: true, newChat: true)),
            ("sent-routed-wrong-key", SentNotice(thumbnail: picture, title: "Dark mode", routed: true,
                                                 wrongRoute: true, wrongKeys: KeyBinding.wrongRoute.label)),
            ("sent-routed-wrong-hover", SentNotice(thumbnail: picture, title: "Dark mode", routed: true,
                                                   wrongRoute: true, wrongKeys: KeyBinding.wrongRoute.label, hover: true)),
            ("sent-routed-wrong-unbound", SentNotice(thumbnail: picture, title: "Dark mode", routed: true, wrongRoute: true)),
            ("sent-new-routed-wrong-key", SentNotice(thumbnail: picture, title: "Home", routed: true, newChat: true,
                                                     wrongRoute: true, wrongKeys: KeyBinding.wrongRoute.label)),
        ]
        func notice(_ n: SentNotice) -> some View {
            SentNoticeView(notice: n, notchWidth: 190, height: 32)
                .background(alignment: .center) { Color(white: 0.12).frame(width: 190) }
                .background(.black)
                .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: 10, bottomTrailingRadius: 10, style: .continuous))
        }
        write(VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(notices.enumerated()), id: \.offset) { _, n in
                Text(n.0).font(.system(size: 11, weight: .medium)).foregroundStyle(.black.opacity(0.7))
                notice(n.1)
            }
        }, "notice-all.png")
        // The chat list searched for "home": the chats, then a new chat in each project found.
        let rowProjects: [String: JSON] = [
            "demo/p-home": ["id": "p-home", "key": "demo/p-home", "environmentId": "demo", "title": "Home", "workspaceRoot": "/tmp/home"],
            "demo/p-work": ["id": "p-work", "key": "demo/p-work", "environmentId": "demo", "title": "Work Home", "workspaceRoot": "/tmp/work"],
        ]
        let chatRow: JSON = ["key": "demo/c3", "id": "c3", "title": "Tidy the README", "projectId": "p-home",
                             "environmentId": "demo", "providerInstanceId": "claudeAgent", "pinnedAt": .null,
                             "updatedAt": .string(ISO8601DateFormatter().string(from: Date().addingTimeInterval(-3600)))]
        let listRows = [chatRow] + ["demo/p-home", "demo/p-work"].compactMap { rowProjects[$0] }.map(Store.newChatRow)
        write(VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(listRows.enumerated()), id: \.offset) { i, r in
                ThreadRow(thread: r, project: rowProjects[Store.projectKey(for: r)], now: Date())
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.white.opacity(i == 1 ? 0.12 : 0)))
            }
        }
        .padding(10).frame(width: 380).background(.black, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .environment(\.colorScheme, .dark), "rows-new-chat.png")
        exit(0)
    }
}

/// Calls `tick` on each frame of the display a window is on (`--select-route-typing`).
@MainActor
final class FrameProbe: NSObject {
    private let tick: @MainActor () -> Void
    private var link: CADisplayLink?

    init(_ tick: @escaping @MainActor () -> Void) { self.tick = tick }

    func start(on window: NSWindow) {
        guard let view = window.contentView else { return }
        let link = view.displayLink(target: self, selector: #selector(frame(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    @objc private func frame(_ link: CADisplayLink) { tick() }
}
