import AppKit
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
            "projects": [["id": "p-card", "title": "shop-web", "workspaceRoot": "/tmp/shop-web"]],
        ]])
        store.focusedThreadId = Store.key("demo", stayId)
        print("select-route-check: \(kind?.rawValue ?? (notice != nil ? "sent notice" : "?")) on fake chats")
        fflush(stdout)
    }

    /// The forced answer comes to the card a moment after the capture, as a real one would.
    static func arm(_ kind: Kind, select: inout ClipController.Select, panel: PanelController,
                    show: @escaping (CardRoute) -> Void) {
        let args = CommandLine.arguments
        let delay = args.firstIndex(of: "--select-route-delay").flatMap {
            args.indices.contains($0 + 1) ? Double(args[$0 + 1]) : nil
        } ?? 0.8
        let stay = CardRoute.Chat(key: Store.key("demo", stayId), title: "Fix checkout total rounding")
        let model = CardRoute.Chat(key: Store.key("demo", modelId), title: "Dark mode for settings")
        let route = CardRoute(stay: stay, model: model, toModel: kind == .routed)
        shown = nil
        let capture = select.onCapture
        select.onCapture = { image, app, window, host, path, element, pickedBy in
            capture(image, app, window, host, path, element, pickedBy)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard shown == nil else { return }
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
        // The model's choice (not the user's) lands: the island marks where it went.
        let pick = select.onPick
        select.onPick = { [weak panel] image, rect, comment, now in
            if let r = shown, r.toModel, !r.chosen, let panel {
                panel.store.focusedThreadId = model.key
                panel.showRouted(model.key)
            }
            pick(image, rect, comment, now)
        }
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
        let home = CardRoute.Chat(key: Store.newChatKey(project: "demo/p-home"), title: "Home")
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
