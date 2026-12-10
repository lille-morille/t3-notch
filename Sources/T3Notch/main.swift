import AppKit
import Carbon.HIToolbox
import ServiceManagement
import os

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store = Store()
    private let updater = Updater()
    private var panel: PanelController!
    private var hotkey: Hotkey!
    /// Nil while its shortcut is unbound.
    private var dotHotkey: Hotkey?
    private var wrongRouteHotkey: Hotkey?
    private var routeObserver: NSObjectProtocol?
    private var selectTrigger: SelectTrigger!
    private var settings: SettingsController!
    private var statusDot: StatusDotController!
    private var demo: DemoController?
    private var questionCheck: QuestionCheck?
    private var settingsObserver: NSObjectProtocol?
    private var composerCheck: ComposerCheck?

    func applicationDidFinishLaunching(_ notification: Notification) {
        quitOtherCopy()
        CrashReports.logNew()
        panel = PanelController(store: store)
        hotkey = Hotkey(Settings.showIslandKey, id: 1) { [weak self] in self?.panel.toggle() }
        // Hides or shows the status dot, e.g. while watching a film.
        if let key = Settings.toggleDotKey { dotHotkey = makeDotHotkey(key) }
        bindWrongRoute()
        selectTrigger = SelectTrigger(onHold: { [weak self] held in self?.panel.selectHold(held) },
                                      onTap: { [weak self] in self?.panel.selectTap() })
        panel.onSelectEnded = { [weak self] in self?.selectTrigger.resume() }
        BrowserBridge.shared.start()
        store.onAttentionNeeded = { [weak self] reason in
            guard let self, self.panel.mode != .expanded else { return }
            // A mirrored display is a shared one: nothing opens by itself there.
            if NSScreen.screens.contains(where: { screen in
                (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID)
                    .map { CGDisplayIsInMirrorSet($0) != 0 } ?? false
            }) { return }
            // T3 Code is in view on some display: it shows the reply and the request itself.
            if let t3 = self.store.t3App?.processIdentifier, T3Visibility.isInView(pid: t3) { return }
            // Finished replies fade; requests that block the agent stay until handled.
            self.panel.peek(autoHide: reason == .finished, cause: reason == .finished ? "chat finished" : "chat needs you")
        }
        store.onAttentionElsewhere = { [weak self] key in
            guard let self, self.panel.mode == .hidden, self.store.holdsTarget?() != true else { return }
            if let t3 = self.store.t3App?.processIdentifier, T3Visibility.isInView(pid: t3) { return }
            // The island holds nothing: it goes to the chat that waits, and shows its request.
            self.store.focusForAttention(key)
            self.store.onAttentionNeeded?(.needsYou)
        }
        statusDot = StatusDotController(store: store, ui: panel.ui,
                                        onClick: { [weak self] in self?.panel.expand(cause: "click on dot") },
                                        onRightClick: { [weak self] in self?.settings.toggle() })
        store.start()
        panel.ui.updater = updater
        updater.start()
        settings = SettingsController(store: store, updater: updater, ui: panel.ui, actions: .init(
            reconnect: { [weak self] in self?.reconnect() },
            newToken: { [weak self] in self?.resetToken() },
            openLogs: { [weak self] in self?.openLogs() },
            quit: { NSApp.terminate(nil) },
            rebind: { [weak self] shortcut, binding in self?.rebind(shortcut, to: binding) ?? false },
            unbind: { [weak self] shortcut in self?.unbind(shortcut) },
            pauseShortcuts: { [weak self] paused in
                for h in [self?.hotkey, self?.dotHotkey] { paused ? h?.suspend() : h?.resume() }
            },
            showWelcome: { [weak self] in
                self?.settings.close()
                self?.panel.startOnboarding()
            },
            grantPermissions: { [weak self] first in self?.panel.grantPermissions(startingWith: first) }))
        panel.onOpenSettings = { [weak self] in self?.settings.toggle() }
        // The island and the settings window would overlap: the island folds away. The window
        // takes the keyboard, so the island leaves the focus where it is.
        settings.onOpen = { [weak self] in
            guard let self, self.panel.mode != .hidden else { return }
            self.panel.hide(returnFocus: false, cause: "settings")
        }
        // `--open-settings` shows the settings window at launch, for checking its design.
        if CommandLine.arguments.contains("--open-settings") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.settings.open() }
        }
        // `--permission-guide [screenRecording|accessibility]` starts the permission guide at
        // launch, for checking it.
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--permission-guide") {
            let named = args.indices.contains(i + 1) ? Permission(rawValue: args[i + 1]) : nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.panel.grantPermissions(startingWith: named ?? Permission.missing.first ?? .accessibility)
            }
        }
        // The welcome tour: on first launch, resuming an unfinished one, or with
        // `--onboarding [welcome|connect|hotkey|chats|select|tips|done]`.
        if let i = args.firstIndex(of: "--onboarding") {
            let step = args.indices.contains(i + 1)
                ? OnboardingStep.allCases.first { "\($0)" == args[i + 1] } ?? .welcome : .welcome
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.panel.startOnboarding(at: step) }
        } else if Onboarding.startsAtLaunch, let step = Onboarding.saved {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                self?.panel.startOnboarding(at: step == .done ? .welcome : step)
            }
        }
        // `--select` shows select mode at launch as if ⌃⌥ were held, for checking it. It
        // stays until a click and then Esc or ⏎. `--select-dry` sends nothing for as long as
        // the app runs: a selection and its comment go to the island.
        panel.selectSendsNothing = CommandLine.arguments.contains("--select-dry")
        if CommandLine.arguments.contains("--select") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.panel.selectHold(true) }
        }
        SelectRouteCheck.showNoticeIfAsked(panel)
        if let kind = ComposerCheck.kind {
            composerCheck = ComposerCheck(panel: panel, store: store, kind: kind)
            composerCheck?.run()
        } else if let kind = QuestionCheck.kind {
            questionCheck = QuestionCheck(panel: panel, store: store, kind: kind)
            questionCheck?.run()
        } else if SelectRouteCheck.kind != nil || SelectRouteCheck.notice != nil {
            SelectRouteCheck.setUp(store)
        } else if SelectLookCheck.dir != nil {
            SelectRouteCheck.setUp(store) // fake chats: nothing real shows in the shots
            _ = SelectLookCheck.startIfAsked(panel)
        } else if DragSwitchCheck.dir != nil {
            SelectRouteCheck.setUp(store)
            _ = DragSwitchCheck.startIfAsked(panel)
        } else if Store.demo {
            demo = DemoController(panel: panel, store: store)
            demo?.run()
        }
        setUpEditMenu()
        // `t3notch settings set` changed a setting: take it now.
        settingsObserver = SettingsSync.observe { [weak self] key in self?.settingChangedOutside(key) }
        // `t3notch route wrong --should`: send a logged note to the right chat.
        routeObserver = RouteRequest.observe { [weak self] send, to in
            await self?.panel.correctRoute(send, to: to) ?? "the app is closing"
        }
    }

    /// A setting changed in another process (`t3notch`). Most settings are read where they are
    /// used; these hold a copy: the global shortcuts, the dot, the Keychain key and the window.
    private func settingChangedOutside(_ key: String) {
        switch key {
        case "showIslandKey":
            // macOS or another app owns it: the old one stays, and the command line reports it.
            if !hotkey.binding.sameKeys(as: Settings.showIslandKey), !hotkey.rebind(Settings.showIslandKey) {
                Settings.showIslandKey = hotkey.binding
            }
        case "toggleDotKey":
            if let key = Settings.toggleDotKey {
                if let dotHotkey {
                    if !dotHotkey.binding.sameKeys(as: key), !dotHotkey.rebind(key) { Settings.toggleDotKey = dotHotkey.binding }
                } else {
                    let made = makeDotHotkey(key)
                    if made.isRegistered { dotHotkey = made } else { made.suspend(); Settings.toggleDotKey = nil }
                }
            } else {
                dotHotkey?.suspend()
                dotHotkey = nil
            }
        case "wrongRouteKey":
            bindWrongRoute()
        case "statusDotHidden":
            let hidden = UserDefaults.standard.bool(forKey: "statusDotHidden")
            if panel.ui.dotHiddenByUser != hidden { panel.ui.dotHiddenByUser = hidden }
        case "routeKey":
            RouteKey.forget()
        default:
            break
        }
        settings.refresh()
        Logger(subsystem: Bundle.main.bundleIdentifier ?? "dev.t3notch.app", category: "settings")
            .notice("changed outside: \(key, privacy: .public)")
    }

    /// Text editing shortcuts (⌘X/C/V/A/Z) reach a text field through the main menu's key
    /// equivalents. A menu-bar-only app has no menu by default, so add a standard Edit menu.
    /// It is never shown, since the app has no menu bar of its own.
    private func setUpEditMenu() {
        let main = NSMenu()
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)
        NSApp.mainMenu = main
    }

    @objc private func togglePanel() { panel.toggle() }
    @objc private func openT3() { store.openTargetInT3() }
    @objc private func reconnect() { store.reconnectNow() }
    @objc private func resetToken() { Auth.clear(); store.reconnectNow() }
    @objc private func openLogs() {
        try? FileManager.default.createDirectory(at: FrameLog.directory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(FrameLog.directory)
    }
    @objc private func toggleShowWhenFinished() { Settings.showWhenChatFinishes.toggle() }
    @objc private func toggleToolSteps() { Settings.showThinking.toggle() }
    @objc private func installUpdate() { updater.install() }
    @objc private func checkForUpdates() { Task { await updater.check() } }
    /// Applies a new global shortcut and saves it; false if macOS or another app owns it.
    private func rebind(_ shortcut: SettingsModel.Shortcut, to binding: KeyBinding) -> Bool {
        switch shortcut {
        case .showIsland:
            guard hotkey.rebind(binding) else { return false }
            Settings.showIslandKey = binding
        case .toggleDot:
            if let dotHotkey {
                guard dotHotkey.rebind(binding) else { return false }
            } else {
                let made = makeDotHotkey(binding)
                guard made.isRegistered else { made.suspend(); return false }
                dotHotkey = made
            }
            Settings.toggleDotKey = binding
        case .wrongRoute:
            let made = Hotkey(binding, id: 3) { [weak self] in self?.panel.markWrongRoute() }
            guard made.isRegistered else { made.suspend(); return false }
            wrongRouteHotkey?.suspend()
            wrongRouteHotkey = made
            Settings.wrongRouteKey = binding
        case .showChats:
            // Only inside the island: just not one of its other shortcuts.
            guard islandKeyFree(binding, besides: Settings.openInT3Key) else { return false }
            Settings.showChatsKey = binding
        case .openInT3:
            guard islandKeyFree(binding, besides: Settings.showChatsKey) else { return false }
            Settings.openInT3Key = binding
        case .selectHold:
            return false // modifiers only, set by `SettingsModel.recordHold`
        }
        return true
    }

    /// An island shortcut must not be one of its fixed ones or its other rebindable one. The
    /// command line checks with the same function.
    private func islandKeyFree(_ binding: KeyBinding, besides other: KeyBinding?) -> Bool {
        (try? SettingsTable.checkIslandKey(binding, besides: other)) != nil
    }

    /// The wrong-route shortcut, as the setting says (`PanelController.markWrongRoute`).
    private func bindWrongRoute() {
        wrongRouteHotkey?.suspend()
        wrongRouteHotkey = Settings.wrongRouteKey.map { Hotkey($0, id: 3) { [weak self] in self?.panel.markWrongRoute() } }
    }

    private func makeDotHotkey(_ binding: KeyBinding) -> Hotkey {
        Hotkey(binding, id: 2) { [weak self] in self?.toggleDot() }
    }

    /// Removes a shortcut that has another way in (see `SettingsModel.Shortcut.canUnbind`).
    private func unbind(_ shortcut: SettingsModel.Shortcut) {
        switch shortcut {
        case .toggleDot:
            dotHotkey?.suspend()
            dotHotkey = nil
            Settings.toggleDotKey = nil
        case .openInT3:
            Settings.openInT3Key = nil
        case .wrongRoute:
            wrongRouteHotkey?.suspend()
            wrongRouteHotkey = nil
            Settings.wrongRouteKey = nil
        case .showIsland, .showChats, .selectHold:
            break
        }
    }

    @objc private func toggleDot() {
        // The tour's keys card asks you to try this shortcut; trying it there ticks it off.
        if panel.ui.onboarding == .tips { panel.triedTip(.toggleDot); return }
        panel.ui.dotHiddenByUser.toggle()
    }
    @objc private func toggleLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled { try service.unregister() } else { try service.register() }
        } catch {
            NSAlert(error: error).runModal()
        }
    }
    @objc private func quit() { NSApp.terminate(nil) }

    /// The release and the dev copy never run together: both would take the notch, the
    /// shortcuts and the ⌃⌥ hold. The one that starts last quits the other.
    private func quitOtherCopy() {
        guard let me = Bundle.main.bundleIdentifier else { return } // the bare binary (`--demo`)
        let dev = BuildInfo.bundleId + ".dev"
        guard me == BuildInfo.bundleId || me == dev else { return }
        let other = me == dev ? BuildInfo.bundleId : dev
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: other) {
            app.terminate()
            // It may be busy, or stuck: then it goes anyway.
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { if !app.isTerminated { app.forceTerminate() } }
        }
    }
}


// The router module's log lines go to the app's `route` log.
Router.log = RouteLog()

// `t3notch …` (the script `--install-cli` writes) or `T3Notch settings …`: the command line for
// settings, which quits when done (see SettingsCLI.swift).
MainActor.assumeIsolated { SettingsCLI.runIfAsked() }
// `--crash-reports <dir>` prints a line for each crash report in the folder and quits (see CrashReports.swift).
CrashReports.printIfAsked()

if let i = CommandLine.arguments.firstIndex(of: "--render-dots"), CommandLine.arguments.count > i + 1 {
    MainActor.assumeIsolated { DotPreview.render(to: CommandLine.arguments[i + 1]) }
    exit(0)
}
// `--render-notch <dir>` draws the closed notch's ear (the status dot) in each state and quits.
if let i = CommandLine.arguments.firstIndex(of: "--render-notch"), CommandLine.arguments.count > i + 1 {
    MainActor.assumeIsolated { DotPreview.renderNotch(to: CommandLine.arguments[i + 1]) }
    exit(0)
}

// `--render-card <dir>` draws the comment card's routing states and quits (see CardCheck.swift).
MainActor.assumeIsolated { SelectRouteCheck.renderIfAsked() }

// `--pick-check x,y ...` prints what the picker finds at each point and quits (see PickCheck.swift).
MainActor.assumeIsolated { PickCheck.runIfAsked() }
// `--select-case <dir>` saves the screen as a select eval case, `--select-viz <dir>` draws what each
// source finds on a case, and quit (see Picking/SelectCase.swift, SelectViz.swift).
MainActor.assumeIsolated { SelectCaseCapture.runIfAsked() }
MainActor.assumeIsolated { SelectViz.runIfAsked() }
MainActor.assumeIsolated { SelectEval.runIfAsked() }
MainActor.assumeIsolated { SelectSynth.runIfAsked() }

// `--new-chat-payload` and `--picker-check` print what a new chat would get and quit (see NewChatCheck.swift).
MainActor.assumeIsolated { NewChatCheck.runIfAsked() }
MainActor.assumeIsolated { RouteCorrectCheck.runIfAsked() }

// `--route-check <cases.json>` runs routing against fake chats and quits (see RouteCheck.swift).
RouteCheck.runIfAsked()
// `--dev-context-check` checks the T3DevContext parse and chat match, and quits (see DevContextCheck.swift).
MainActor.assumeIsolated { DevContextCheck.runIfAsked() }
RouteReplay.runIfAsked()
RouteStableCheck.runIfAsked()
RouteFootprintDump.runIfAsked()
RouteFootprintCheck.runIfAsked()
MainActor.assumeIsolated { RouteIdleCheck.runIfAsked() }

// `--composer-live at [query]` runs the `@` list against the real servers, read-only, and quits (see ComposerLive.swift).
MainActor.assumeIsolated { ComposerLive.runIfAsked() }
// `--route-messages-live <seconds>` reads routing's candidate chats' latest messages, read-only, and quits.
MainActor.assumeIsolated { RouteMessagesLive.runIfAsked() }
MainActor.assumeIsolated { RouteFootprintLive.runIfAsked() }
// `--route-origin-check <folder>` checks content origin on made-up cases and quits (RouteOriginCheck.swift).
RouteOriginCheck.runIfAsked()
// `--search-snapshot` saves the real chat list for the ⌘K search's eval, read-only; `--search-eval` and
// `--search-tune` score and tune the ranker on the cases, and quit (see SearchEval.swift).
MainActor.assumeIsolated { SearchEval.runIfAsked() }
// `--header-live [--titles]` prints the top row's counts on the real chats, read-only, and quits (see HeaderLive.swift).
MainActor.assumeIsolated { HeaderLive.runIfAsked() }

if CommandLine.arguments.contains("--demo") || CommandLine.arguments.contains("--idle-check") || EarCheck.dir != nil
    || MainActor.assumeIsolated({ AXThreadCheck.dir != nil || SelectLookCheck.dir != nil || DragSwitchCheck.dir != nil }) { Store.demo = true }
// `--question [kind]` shows a fake question card and sends nothing (see QuestionCheck.swift).
QuestionCheck.parseArguments()
// `--select-route routed|suggested` forces routing's answer on the comment card.
MainActor.assumeIsolated { SelectRouteCheck.parseArguments() }
// `--composer-menu [kind]` shows the composer's list on fake chats; `--composer-payload` prints
// the message for a draft with references and quits. Neither sends anything (see ComposerCheck.swift).
ComposerCheck.parseArguments()

// AppKit's password AutoFill check walks the key views when a text field takes focus. With
// several SwiftUI text fields in the island (composer, chat search, question answers) that
// walk never ends on macOS 27 and hangs the main thread. The island has no password fields.
UserDefaults.standard.register(defaults: ["NSAutoFillHeuristicsEnabled": false])

let app = NotchApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
// `--settings-check <dir>` checks the settings window in place of the app (see SettingsCheck.swift).
// `--idle-check` measures the closed island's cost in place of the app (see IdleCheck.swift).
// `--ear-check <dir>` films and measures the ear's and the island's motion (see EarCheck.swift).
// `--ax-thread-check <dir>` calls every view's accessibility API from a background thread (see AXThreadCheck.swift).
if !MainActor.assumeIsolated({ SettingsCheck.startIfAsked() || IdleCheck.startIfAsked() || EarCheck.startIfAsked()
        || AXThreadCheck.startIfAsked() || StatusCheck.startIfAsked() }) { app.delegate = delegate }
app.run()
