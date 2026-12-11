import AppKit
import ServiceManagement
import SwiftUI

/// The settings window: dark glass, tabs along the top, the settings on the left, and on the
/// right what the setting under the pointer does. Opened by right-clicking the status dot or
/// ⌘, in the island. ⌘1–⌘7 switch tabs; Esc or ⌘W closes it.
@MainActor
final class SettingsController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let model: SettingsModel
    private var monitors: [Any] = []
    /// The app in front before the window opened; it gets the focus back on close.
    private var previousApp: NSRunningApplication?
    /// Called as the window opens. The app delegate folds the island away, so the two don't overlap.
    var onOpen: () -> Void = {}
    /// The size it opens at the first time. It can be moved and resized like any window, also by
    /// window managers (through Accessibility); what it shows never changes its size.
    static let size = CGSize(width: 800, height: 560)
    /// Small enough for half of a 14-inch screen, big enough that no row is cut.
    static let minSize = CGSize(width: 700, height: 480)

    init(store: Store, updater: Updater, ui: OverlayUIState, actions: SettingsModel.Actions) {
        model = SettingsModel(store: store, updater: updater, ui: ui, actions: actions)
        super.init()
        BrowserBridge.shared.onChange = { [model] in model.browserConnected = BrowserBridge.shared.isConnected }
        model.close = { [weak self] in self?.close() }
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self, let window = self.window, window.isKeyWindow else { return e }
            return MainActor.assumeIsolated { self.key(e) } ? nil : e
        } as Any)
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] e in
            guard let self, let window = self.window, window.isKeyWindow else { return e }
            MainActor.assumeIsolated { self.model.flagsChanged(e.modifierFlags) }
            return e
        } as Any)
    }

    var isOpen: Bool { window?.isVisible == true }

    /// A setting changed outside the window (`t3notch`): the open window shows it.
    func refresh() { if isOpen { model.refresh() } }

    func toggle() { isOpen && window?.isKeyWindow == true ? close() : open() }

    func open(tab: SettingsTab? = nil) {
        onOpen()
        let window = self.window ?? makeWindow()
        if let tab { model.tab = tab }
        model.refresh()
        let front = NSWorkspace.shared.frontmostApplication
        if front?.processIdentifier != ProcessInfo.processInfo.processIdentifier { previousApp = front }
        // A menu-bar app opened from the dot is not the active app, and macOS may turn down a
        // polite `activate()`: bring the window forward regardless, then take the keyboard.
        NSApp.activate(ignoringOtherApps: true)
        window.orderFrontRegardless()
        window.makeKey()
    }

    func close() {
        guard let window, window.isVisible else { return }
        window.orderOut(nil)
        windowWillClose(Notification(name: NSWindow.willCloseNotification))
    }

    func windowWillClose(_ notification: Notification) {
        if model.recording != nil { model.cancelRecording() }
        model.hidePhonePairing()
        model.focus = nil
        // An accessory app keeps the focus with no window open: hand it back.
        if NSApp.isActive, let previousApp, !previousApp.isTerminated { previousApp.activate() }
        previousApp = nil
    }

    func windowDidBecomeKey(_ notification: Notification) {
        // Permissions and the connection may have changed while the window was behind.
        model.refreshLive()
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: Self.size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = "T3 Notch Settings"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenNone]
        window.tabbingMode = .disallowed
        window.contentMinSize = Self.minSize
        window.delegate = self
        let glass = NSVisualEffectView()
        glass.material = .hudWindow
        glass.blendingMode = .behindWindow
        glass.state = .active
        let host = FirstClickHostingView(rootView: SettingsView(model: model))
        // The window's size is the user's: SwiftUI never sets it, whatever a page or the explainer
        // asks for. The layout fills the window at any size from `minSize` up.
        host.sizingOptions = []
        host.frame = glass.bounds
        host.autoresizingMask = [.width, .height]
        glass.addSubview(host)
        window.contentView = glass
        window.setContentSize(Self.size)
        window.center()
        window.setFrameAutosaveName("T3NotchSettings")
        self.window = window
        return window
    }

    /// `--settings-check`: the window, shown without reading settings or the Keychain.
    func openForCheck() -> (NSWindow, SettingsModel) {
        let window = self.window ?? makeWindow()
        window.orderFrontRegardless()
        return (window, model)
    }

    /// A key press while the window is in front. True when it was used.
    private func key(_ e: NSEvent) -> Bool {
        if model.recording != nil {
            if e.keyCode == 53 { model.cancelRecording() } else { model.record(e) }
            return true
        }
        let mods = e.modifierFlags.intersection([.command, .option, .control, .shift])
        if e.keyCode == 53 || (mods == .command && e.keyCode == 13) { close(); return true } // Esc, ⌘W
        if mods == .command, let n = Int(e.charactersIgnoringModifiers ?? ""), (1...SettingsTab.allCases.count).contains(n) {
            withAnimation(Motion.snappy) { model.tab = SettingsTab.allCases[n - 1] }
            return true
        }
        return false
    }
}

// MARK: - Model

enum SettingsTab: String, CaseIterable, Identifiable {
    case general, island, select, routing, shortcuts, connection, about
    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "General"
        case .island: return "Island"
        case .select: return "Select"
        case .routing: return "Routing"
        case .shortcuts: return "Shortcuts"
        case .connection: return "Connection"
        case .about: return "About"
        }
    }

    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .island: return "capsule.inset.filled"
        case .select: return "cursorarrow.rays"
        case .routing: return "arrow.triangle.branch"
        case .shortcuts: return "command"
        case .connection: return "point.3.connected.trianglepath.dotted"
        case .about: return "info.circle"
        }
    }
}

/// One setting, for the panel that explains it.
enum SettingsItem: Hashable {
    case launchAtLogin, expandOnHover, statusDot, finishedChats, dotKey, welcomeTour, commandLine
    case islandKey, enterSteers, syncDraft, showWhenFinished, showThinking
    case holdSelect, holdKeys, selectFreeze, selectComment, selectSends, permissions, browserExtension
    case routeSelections, routeKey, routeEndpoint, routeModel, routeRules, routeReads
    case chatsKey, openInT3Key, wrongRouteKey
    case t3, environment(String), phoneApp, phonePairing, newToken, logs
    case updates, quit
}

/// What the settings window shows and changes. Toggles write the same UserDefaults keys the
/// rest of the app reads.
@Observable
@MainActor
final class SettingsModel {
    struct Actions {
        var reconnect: () -> Void
        var newToken: () -> Void
        var openLogs: () -> Void
        var quit: () -> Void
        var rebind: (Shortcut, KeyBinding) -> Bool
        /// Removes a shortcut that has another way in.
        var unbind: (Shortcut) -> Void
        var pauseShortcuts: (Bool) -> Void
        var showWelcome: () -> Void
        var grantPermissions: (Permission) -> Void
    }

    /// `selectHold` is the modifiers held for select mode; the others are key shortcuts.
    enum Shortcut {
        case showIsland, toggleDot, showChats, openInT3, selectHold, wrongRoute

        /// The shortcuts with another way to do the same, which may be left unbound: the dot
        /// has its switch, Open in T3 its arrow in the island's header, Wrong chat the control
        /// in the sent notice.
        var canUnbind: Bool { self == .toggleDot || self == .openInT3 || self == .wrongRoute }
    }

    var tab: SettingsTab = SettingsTab(rawValue: UserDefaults.standard.string(forKey: "settingsTab") ?? "") ?? .general {
        didSet {
            UserDefaults.standard.set(tab.rawValue, forKey: "settingsTab")
            focus = nil
            if tab != .connection { hidePhonePairing() } else { probeLocalHTTPS() }
        }
    }
    /// The setting under the pointer; the side panel explains it. Nil: the tab's overview.
    var focus: SettingsItem?
    @ObservationIgnored var close: () -> Void = {}

    /// The shortcut being recorded, if any; the next key press sets it.
    var recording: Shortcut?
    /// The shortcut whose last recording was refused (already in use, or too few keys).
    var taken: Shortcut?
    /// Bumped by every shortcut set, so its keycaps bottom out and light up.
    var recorded = 0
    /// The shortcut set last, lit for a moment.
    var lit: Shortcut?
    /// Keys held down while recording, by keycap symbol.
    var held: Set<String> = []
    var showIslandKey = Settings.showIslandKey
    var toggleDotKey = Settings.toggleDotKey
    var wrongRouteKey = Settings.wrongRouteKey
    var showChatsKey = Settings.showChatsKey
    var openInT3Key = Settings.openInT3Key
    var selectHoldKeys = Settings.selectHoldKeys
    /// While recording the select keys: every modifier pressed since the first went down.
    var holdPeak: NSEvent.ModifierFlags = []

    func startRecording(_ shortcut: Shortcut) {
        taken = nil
        holdPeak = []
        held = []
        recording = shortcut
        SelectTrigger.paused = shortcut == .selectHold
        actions.pauseShortcuts(true)
    }

    func cancelRecording() {
        recording = nil
        holdPeak = []
        held = []
        SelectTrigger.paused = false
        actions.pauseShortcuts(false)
    }

    private func didSet(_ shortcut: Shortcut) {
        recorded += 1
        withAnimation(Motion.snappy) { lit = shortcut }
        let mark = recorded
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.6))
            guard let self, self.recorded == mark else { return }
            withAnimation(Motion.content) { self.lit = nil }
        }
    }

    /// The modifiers changed. While recording they press the keycaps down; for the select keys
    /// they are the recording, set when all go up: the ones that were down together, if two or
    /// more.
    func flagsChanged(_ flags: NSEvent.ModifierFlags) {
        guard let recording else { return }
        let down = flags.intersection(SelectTrigger.candidates)
        withAnimation(Motion.select) { held = Set(SelectTrigger.label(down).map(String.init)) }
        guard recording == .selectHold else { return }
        guard down.isEmpty else { holdPeak.formUnion(down); return }
        guard !holdPeak.isEmpty else { return }
        let keys = holdPeak
        cancelRecording()
        if SelectTrigger.usable(keys) {
            Settings.selectHoldKeys = keys
            selectHoldKeys = keys
            didSet(.selectHold)
        } else {
            taken = .selectHold
        }
    }

    /// Removes the shortcut being recorded, if it may be left unbound.
    func unbind(_ shortcut: Shortcut) {
        guard shortcut.canUnbind else { return }
        cancelRecording()
        actions.unbind(shortcut)
        withAnimation(Motion.snappy) {
            switch shortcut {
            case .toggleDot: toggleDotKey = nil
            case .openInT3: openInT3Key = nil
            case .wrongRoute: wrongRouteKey = nil
            default: break
            }
        }
    }

    /// Applies a recorded key press. Returns false when it is not a usable shortcut.
    @discardableResult
    func record(_ event: NSEvent) -> Bool {
        // The select keys take modifiers only; other keys are ignored while they record.
        guard let shortcut = recording, shortcut != .selectHold, let binding = KeyBinding(event: event) else { return false }
        cancelRecording()
        if actions.rebind(shortcut, binding) {
            switch shortcut {
            case .showIsland: showIslandKey = binding
            case .toggleDot: toggleDotKey = binding
            case .showChats: showChatsKey = binding
            case .openInT3: openInT3Key = binding
            case .wrongRoute: wrongRouteKey = binding
            case .selectHold: break
            }
            didSet(shortcut)
        } else {
            taken = shortcut
        }
        return true
    }

    /// The keycaps a shortcut shows now: the keys held while it records, or its keys.
    func keycaps(_ shortcut: Shortcut) -> [KeyCap] {
        switch shortcut {
        case .showIsland: return showIslandKey.keycaps
        case .toggleDot: return toggleDotKey?.keycaps ?? []
        case .showChats: return showChatsKey.keycaps
        case .openInT3: return openInT3Key?.keycaps ?? []
        case .wrongRoute: return wrongRouteKey?.keycaps ?? []
        case .selectHold: return SelectTrigger.keycaps
        }
    }

    let store: Store
    let updater: Updater
    let ui: OverlayUIState
    let actions: Actions
    var showWhenChatFinishes = Settings.showWhenChatFinishes {
        didSet { Settings.showWhenChatFinishes = showWhenChatFinishes }
    }
    var showThinking = Settings.showThinking {
        didSet { Settings.showThinking = showThinking }
    }
    var expandOnHover = Settings.expandOnHover {
        didSet { Settings.expandOnHover = expandOnHover }
    }
    var showFinishedChats = Settings.showFinishedChats {
        didSet { Settings.showFinishedChats = showFinishedChats }
    }
    var controlOptionSelect = Settings.controlOptionSelect {
        didSet { Settings.controlOptionSelect = controlOptionSelect }
    }
    var syncDraft = Settings.syncDraft {
        didSet { Settings.syncDraft = syncDraft }
    }
    var selectFreeze = Settings.selectFreeze {
        didSet { Settings.selectFreeze = selectFreeze }
    }
    var selectComment = Settings.selectComment {
        didSet { Settings.selectComment = selectComment }
    }
    var selectSends = Settings.selectSends {
        didSet { Settings.selectSends = selectSends }
    }
    var enterSteers = Settings.enterSteers {
        didSet { Settings.enterSteers = enterSteers }
    }
    var launchAtLogin = SMAppService.mainApp.status == .enabled
    /// `t3notch` in `~/.local/bin`, and whether it runs this copy.
    var cliState = CLIInstall.state
    var cliProblem: String?

    func installCLI() {
        cliProblem = CLIInstall.install()
        withAnimation(Motion.snappy) { cliState = CLIInstall.state }
    }
    /// A browser with the T3 Notch extension is connected.
    var browserConnected = BrowserBridge.shared.isConnected
    /// Select mode's permissions that are still off.
    var missingPermissions: [Permission] = Permission.missing
    var checking = false
    var upToDate = false

    // Routing (see Routing.swift). The key is never kept here: the field is empty after a save.
    var routeSelections = Routing.enabled {
        didSet {
            Routing.enabled = routeSelections
            if routeSelections, routeHasKey, routeKeyState == .unknown { checkRouteKey() }
        }
    }
    var routeEndpoint = Routing.endpoint
    var routeModel = Routing.model
    /// The user's own rules for the model, saved as typed.
    var routeRules = Routing.rules {
        didSet { if Routing.rules != routeRules { Routing.rules = routeRules } }
    }
    var routeKeyInput = ""
    var routeHasKey = false
    var routeKeyState = Routing.keyState
    var routeChecking = false
    @ObservationIgnored private var keyStateObserver: Any?

    // iPhone QR pairing (see PhonePairing.swift): one QR code covers all reachable machines + routing key.
    var phonePairingOpen = false
    var phonePairingBusy = false
    var phonePairingBundle: PhonePairing.IssuedBundle?
    var phonePairingQR: CGImage?
    var phonePairingError: String?
    var phonePairingCopied = false
    var localHTTPSOrigin: String?
    @ObservationIgnored private var phonePairingTask: Task<Void, Never>?
    @ObservationIgnored private var localHTTPSProbeTask: Task<Void, Never>?
    @ObservationIgnored private var phoneCopyResetTask: Task<Void, Never>?

    var phonePairingTargets: [PhonePairing.Target] {
        PhonePairing.targets(store: store, localHTTPSOrigin: localHTTPSOrigin)
    }

    func probeLocalHTTPS() {
        guard !Store.readOnly, let runtime = store.runtime else { return }
        localHTTPSProbeTask?.cancel()
        localHTTPSProbeTask = Task { [weak self] in
            let origin = await PhonePairing.detectLocalHTTPSOrigin(port: runtime.port, runtimeOrigin: runtime.origin)
            guard !Task.isCancelled, let self else { return }
            self.localHTTPSOrigin = origin
        }
    }

    func togglePhonePairing() {
        if phonePairingOpen { hidePhonePairing() } else { showPhonePairing() }
    }

    func showPhonePairing() {
        phonePairingTask?.cancel()
        phonePairingOpen = true
        phonePairingBusy = true
        phonePairingError = nil
        phonePairingCopied = false

        phonePairingTask = Task { [weak self] in
            guard let self else { return }
            if self.localHTTPSOrigin == nil, let runtime = self.store.runtime, self.store.connection == .connected {
                self.localHTTPSOrigin = await PhonePairing.detectLocalHTTPSOrigin(port: runtime.port, runtimeOrigin: runtime.origin)
                guard !Task.isCancelled else { return }
            }
            let targets = self.phonePairingTargets
            guard !targets.isEmpty else {
                self.phonePairingBundle = nil
                self.phonePairingQR = nil
                self.phonePairingError = self.store.connection == .connected
                    ? "Connect a linked machine in T3 Code, or turn on Tailscale Serve for this Mac."
                    : "Start T3 Code first so T3 Notch can issue a pairing code."
                self.phonePairingBusy = false
                return
            }
            let routingKey = Store.readOnly ? nil : RouteKey.read()
            let rules = Store.readOnly ? nil : Routing.rules
            do {
                let bundle = try await PhonePairing.issueAll(
                    targets: targets,
                    store: self.store,
                    openRouterKey: routingKey,
                    routeRules: rules
                )
                guard !Task.isCancelled else { return }
                self.phonePairingBundle = bundle
                self.phonePairingQR = PhonePairing.qrImage(for: bundle.qrPayloadURL)
                self.phonePairingError = nil
            } catch {
                guard !Task.isCancelled else { return }
                self.phonePairingBundle = nil
                self.phonePairingQR = nil
                self.phonePairingError = error.localizedDescription
            }
            self.phonePairingBusy = false
        }
    }

    func copyPhonePairingLink() {
        guard let url = phonePairingBundle?.payloadURL else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(url, forType: .string)
        withAnimation(Motion.snappy) { phonePairingCopied = true }
        phoneCopyResetTask?.cancel()
        phoneCopyResetTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.8))
            guard !Task.isCancelled, let self else { return }
            withAnimation(Motion.snappy) { self.phonePairingCopied = false }
        }
    }

    func hidePhonePairing() {
        phonePairingTask?.cancel(); phonePairingTask = nil
        phoneCopyResetTask?.cancel(); phoneCopyResetTask = nil
        phonePairingOpen = false
        phonePairingBusy = false
        phonePairingBundle = nil
        phonePairingQR = nil
        phonePairingError = nil
        phonePairingCopied = false
    }

    /// Populates the QR pairing card with a fake bundle for `--settings-check` (no network, no Keychain).
    func previewPhonePairingForCheck() {
        phonePairingOpen = true
        phonePairingBusy = false
        phonePairingError = nil
        let codes = [
            PhonePairing.IssuedCode(
                targetId: "local",
                targetLabel: "leela",
                origin: "https://leela.example.ts.net",
                credential: "CHECKLOCAL12",
                expiresAt: Date().addingTimeInterval(295)
            ),
            PhonePairing.IssuedCode(
                targetId: "fry",
                targetLabel: "fry",
                origin: "https://fry.example.ts.net",
                credential: "CHECKFRY1234",
                expiresAt: Date().addingTimeInterval(295)
            ),
        ]
        let url = PhonePairing.pairingURL(codes: codes, openRouterKey: nil, routeRules: nil)
        let qrURL = PhonePairing.pairingURL(codes: codes, openRouterKey: nil, routeRules: nil, compact: true)
        phonePairingBundle = PhonePairing.IssuedBundle(
            codes: codes,
            skipped: [],
            includesRoutingKey: true,
            includesRoutingRules: true,
            payloadURL: url,
            qrPayloadURL: qrURL,
            rulesInLinkOnly: false
        )
        phonePairingQR = PhonePairing.qrImage(for: qrURL)
    }

    init(store: Store, updater: Updater, ui: OverlayUIState, actions: Actions) {
        self.store = store
        self.updater = updater
        self.ui = ui
        self.actions = actions
        keyStateObserver = NotificationCenter.default.addObserver(forName: Routing.keyStateChanged, object: nil,
                                                                  queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.routeKeyState = Routing.keyState }
        }
    }

    /// ⏎ in the key field: the key goes to the Keychain, and one small call checks it.
    func saveRouteKey() {
        let key = routeKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        routeKeyInput = ""
        guard !key.isEmpty else { return }
        routeHasKey = RouteKey.save(key)
        Routing.keyState = .unknown
        checkRouteKey()
    }

    /// Takes the endpoint and model as typed (empty means the default), then checks the key.
    func saveRouteTarget() {
        Routing.endpoint = routeEndpoint
        Routing.model = routeModel
        routeEndpoint = Routing.endpoint
        routeModel = Routing.model
        Routing.keyState = .unknown
        checkRouteKey()
    }

    func checkRouteKey() {
        guard let key = RouteKey.read(), !routeChecking else { return }
        routeChecking = true
        Task {
            let state: Routing.KeyState
            do throws(RouteFailure) {
                try await DecisionClient(key: key).check()
                state = .works
            } catch {
                if case .refused = error { state = .refused } else { state = .failing }
                Routing.log.notice("key check: \(error.description, privacy: .public)")
            }
            Routing.keyState = state
            routeChecking = false
        }
    }

    func refresh() {
        if recording == nil {
            showIslandKey = Settings.showIslandKey
            toggleDotKey = Settings.toggleDotKey
            wrongRouteKey = Settings.wrongRouteKey
            showChatsKey = Settings.showChatsKey
            openInT3Key = Settings.openInT3Key
        }
        cliState = CLIInstall.state
        showWhenChatFinishes = Settings.showWhenChatFinishes
        showThinking = Settings.showThinking
        expandOnHover = Settings.expandOnHover
        showFinishedChats = Settings.showFinishedChats
        controlOptionSelect = Settings.controlOptionSelect
        selectHoldKeys = Settings.selectHoldKeys
        enterSteers = Settings.enterSteers
        selectFreeze = Settings.selectFreeze
        selectComment = Settings.selectComment
        selectSends = Settings.selectSends
        syncDraft = Settings.syncDraft
        upToDate = false
        RouteKey.forget()
        routeHasKey = RouteKey.read() != nil
        routeSelections = Routing.enabled
        routeEndpoint = Routing.endpoint
        routeModel = Routing.model
        routeRules = Routing.rules
        routeKeyState = Routing.keyState
        if tab == .connection { probeLocalHTTPS() }
        refreshLive()
    }

    /// What can change outside the app: permissions, login item, the browser.
    func refreshLive() {
        browserConnected = BrowserBridge.shared.isConnected
        launchAtLogin = SMAppService.mainApp.status == .enabled
        missingPermissions = Permission.missing
    }

    /// Copies the bundled extension to Application Support (a folder the browser can keep
    /// loading after app updates) and shows it in Finder, for "Load unpacked".
    func revealExtension() {
        guard let bundled = Bundle.main.url(forResource: "Extension", withExtension: nil) else { return }
        let fm = FileManager.default
        let dir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "dev.t3notch.app")
        let target = dir.appendingPathComponent("Browser Extension")
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try? fm.removeItem(at: target)
        try? fm.copyItem(at: bundled, to: target)
        NSWorkspace.shared.activateFileViewerSelecting([target])
    }

    func setLaunchAtLogin(_ on: Bool) {
        let service = SMAppService.mainApp
        do {
            if on { try service.register() } else { try service.unregister() }
        } catch {}
        launchAtLogin = service.status == .enabled
    }

    func checkForUpdates() {
        checking = true
        Task {
            await updater.check()
            checking = false
            upToDate = updater.availableVersion == nil
            if upToDate {
                try? await Task.sleep(for: .seconds(2.5))
                withAnimation(Motion.snappy) { upToDate = false }
            }
        }
    }
}

// MARK: - Views

enum SettingsLayout {
    /// The explainer's width in a window `width` wide: about two fifths, as at the default size
    /// (329 of 800), so the list gets the rest.
    static func explainerWidth(for width: CGFloat) -> CGFloat { min(420, max(280, (width * 0.41).rounded())) }
    /// The explainer's inner margin, left and right.
    static let explainerPadding: CGFloat = 28
}

private let green = Color(red: 0.16, green: 0.78, blue: 0.38)

private struct SettingsView: View {
    @Bindable var model: SettingsModel
    @Namespace private var tabs

    var body: some View {
        VStack(spacing: 0) {
            tabBar
            Rectangle().fill(.white.opacity(0.08)).frame(height: 1)
            // The list takes what the explainer leaves. The explainer has a set width and draws
            // inside it, so what it shows never moves the list or sizes the window.
            GeometryReader { geo in
                let explainer = SettingsLayout.explainerWidth(for: geo.size.width)
                HStack(spacing: 0) {
                    ScrollView {
                        page.padding(20)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                    .scrollIndicators(.automatic)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .onHover { inside in if !inside { withAnimation(Motion.content) { model.focus = nil } } }
                    Rectangle().fill(.white.opacity(0.08)).frame(width: 1)
                    ExplainerPanel(model: model, width: explainer)
                        .frame(width: explainer, alignment: .topLeading)
                        .frame(maxHeight: .infinity, alignment: .top)
                        .clipped()
                }
            }
        }
        .frame(minWidth: SettingsController.minSize.width, maxWidth: .infinity,
               minHeight: SettingsController.minSize.height, maxHeight: .infinity)
        // The window has a full-size content view: the tabs sit level with the traffic lights'
        // row, below them by their own top margin.
        .ignoresSafeArea()
        // Tinted dark, as the island is, so what is behind the window does not show through.
        .background(Color.black.opacity(0.62))
        .environment(\.colorScheme, .dark)
    }

    private var tabBar: some View {
        HStack(spacing: 4) {
            ForEach(SettingsTab.allCases) { tab in
                let on = model.tab == tab
                Button {
                    withAnimation(Motion.snappy) { model.tab = tab }
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: tab.symbol).font(.system(size: 17, weight: .medium)).frame(height: 22)
                        Text(tab.title).font(.system(size: 11, weight: on ? .semibold : .medium))
                    }
                    .foregroundStyle(on ? .primary : .secondary)
                    .frame(width: 76, height: 54)
                    .background {
                        if on {
                            RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.white.opacity(0.10))
                                .matchedGeometryEffect(id: "tab", in: tabs)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("\(tab.title)  ⌘\((SettingsTab.allCases.firstIndex(of: tab) ?? 0) + 1)")
            }
        }
        .padding(.top, 26).padding(.bottom, 10)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder private var page: some View {
        ZStack(alignment: .topLeading) {
            switch model.tab {
            case .general: GeneralPage(model: model)
            case .island: IslandPage(model: model)
            case .select: SelectPage(model: model)
            case .routing: RoutingPage(model: model)
            case .shortcuts: ShortcutsPage(model: model)
            case .connection: ConnectionPage(model: model)
            case .about: AboutPage(model: model)
            }
        }
        .id(model.tab)
        .transition(.opacity.combined(with: .offset(y: 6)))
    }
}

// MARK: Pages

private struct GeneralPage: View {
    @Bindable var model: SettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup(title: "Startup") {
                SettingRow(model: model, item: .launchAtLogin, title: "Launch at login",
                           caption: "Start T3 Notch when you log in to your Mac.") {
                    Switch(isOn: Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
                }
            }
            SettingsGroup(title: "The notch") {
                SettingRow(model: model, item: .expandOnHover, title: "Open on hover",
                           caption: "Rest the pointer on the notch to open the island.") {
                    Switch(isOn: $model.expandOnHover)
                }
                RowDivider()
                SettingRow(model: model, item: .statusDot, title: "Status dot",
                           caption: "A light beside the notch that shows what your agents are doing.") {
                    Switch(isOn: Binding(get: { !model.ui.dotHiddenByUser }, set: { model.ui.dotHiddenByUser = !$0 }))
                }
                RowDivider()
                SettingRow(model: model, item: .finishedChats, title: "Show finished chats",
                           caption: "The dot shows a chat's title for a moment when it finishes.") {
                    Switch(isOn: $model.showFinishedChats)
                }
                .opacity(model.ui.dotHiddenByUser ? 0.5 : 1)
                RowDivider()
                SettingRow(model: model, item: .dotKey, title: "Show or hide the dot",
                           caption: "Works in any app.") {
                    ShortcutButton(model: model, shortcut: .toggleDot, current: model.toggleDotKey?.label)
                }
            }
            SettingsGroup(title: "Help") {
                SettingRow(model: model, item: .welcomeTour, title: "Welcome tour",
                           caption: "Go through the basics again, in the island.") {
                    Pill("Start") { model.actions.showWelcome() }
                }
                RowDivider()
                SettingRow(model: model, item: .commandLine, title: "Command line tool", caption: cliCaption) {
                    if model.cliState == .thisCopy { StatusMark(ok: true) } else { Pill("Install") { model.installCLI() } }
                }
            }
        }
    }
}

extension GeneralPage {
    fileprivate var cliCaption: String {
        if let problem = model.cliProblem { return "Not installed: \(problem)." }
        switch model.cliState {
        case .thisCopy: return "t3notch in ~/.local/bin. Agents can change these settings."
        case .otherCopy: return "t3notch runs the other copy of T3 Notch. Install to use this one."
        case .missing: return "Puts t3notch in ~/.local/bin, so agents can change these settings."
        }
    }
}

private struct IslandPage: View {
    @Bindable var model: SettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup(title: "Opening") {
                SettingRow(model: model, item: .islandKey, title: "Open and close the island",
                           caption: "Works in any app.") {
                    ShortcutButton(model: model, shortcut: .showIsland, current: model.showIslandKey.label)
                }
                RowDivider()
                SettingRow(model: model, item: .showWhenFinished, title: "Open when a chat finishes",
                           caption: "Only while T3 Code is not on screen.") {
                    Switch(isOn: $model.showWhenChatFinishes)
                }
            }
            SettingsGroup(title: "Writing") {
                SettingRow(model: model, item: .enterSteers, title: "⏎ while an agent works",
                           caption: model.enterSteers ? "Goes into the running turn. ⌘⏎ queues it."
                                                      : "Waits for the turn to end. ⌘⏎ steers.") {
                    Choice(selection: $model.enterSteers, options: [(true, "Steer"), (false, "Queue")])
                }
                RowDivider()
                SettingRow(model: model, item: .syncDraft, title: "Share the draft with T3",
                           caption: "One message field: what you type shows in both.") {
                    Switch(isOn: $model.syncDraft)
                }
            }
            SettingsGroup(title: "While an agent works") {
                SettingRow(model: model, item: .showThinking, title: "Show",
                           caption: model.showThinking ? "Its thinking, in place of the last reply."
                                                       : "One line that names the step it is on.") {
                    Choice(selection: $model.showThinking, options: [(true, "Thinking"), (false, "Step")])
                }
            }
        }
    }
}

private struct SelectPage: View {
    @Bindable var model: SettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup(title: "Start") {
                SettingRow(model: model, item: .holdSelect, title: "Hold \(SelectTrigger.label(model.selectHoldKeys)) to select",
                           caption: "Hold them in any app, point, click. Press them once and it stays on.") {
                    Switch(isOn: $model.controlOptionSelect)
                }
                if model.controlOptionSelect {
                    RowDivider()
                    SettingRow(model: model, item: .holdKeys, title: "Keys to hold",
                               caption: "Two or more of ⌃ ⌥ ⇧ ⌘.") {
                        ShortcutButton(model: model, shortcut: .selectHold, current: SelectTrigger.label(model.selectHoldKeys))
                    }
                    .transition(.opacity)
                }
            }
            .animation(Motion.snappy, value: model.controlOptionSelect)
            SettingsGroup(title: "Picking") {
                SettingRow(model: model, item: .selectFreeze, title: "Freeze the screen",
                           caption: model.selectFreeze ? "What is on screen holds still while you pick."
                                                       : "The screen stays live while you pick.") {
                    Switch(isOn: $model.selectFreeze)
                }
                RowDivider()
                SettingRow(model: model, item: .selectComment, title: "Ask for a comment",
                           caption: model.selectComment ? "A click opens a field to say what you mean."
                                                        : "A click is enough: the pick goes at once.") {
                    Switch(isOn: $model.selectComment)
                }
                RowDivider()
                SettingRow(model: model, item: .selectSends, title: "A pick goes to",
                           caption: pickCaption) {
                    Choice(selection: $model.selectSends, options: [(false, "Island"), (true, "Chat")])
                }
            }
            SettingsGroup(title: "Setup") {
                SettingRow(model: model, item: .permissions, title: "Permissions",
                           caption: model.missingPermissions.isEmpty
                               ? "\(Permission.accessibility.title) and Screen Recording are on."
                               : "\(model.missingPermissions.map(\.title).joined(separator: " and ")) "
                                 + (model.missingPermissions.count == 1 ? "is" : "are") + " off.") {
                    if let first = model.missingPermissions.first {
                        Pill("Turn on") { model.actions.grantPermissions(first) }
                    } else {
                        StatusMark(ok: true)
                    }
                }
                RowDivider()
                SettingRow(model: model, item: .browserExtension, title: "Browser extension",
                           caption: model.browserConnected ? "Connected. Picks show the exact page element."
                                                           : "Optional. Picks the exact element on a web page.") {
                    if model.browserConnected { StatusMark(ok: true) } else { Pill("Show folder") { model.revealExtension() } }
                }
            }
        }
    }
}

extension SelectPage {
    /// What a pick does, in one line, with the key for the other way when there is one.
    fileprivate var pickCaption: String {
        switch (model.selectSends, model.selectComment) {
        case (false, true): return "⏎ adds it to your next message. ⌘⏎ sends it now."
        case (true, true): return "⏎ sends it to the chat now. ⌘⏎ adds it to your next message."
        case (false, false): return "A click adds it to your next message in the island."
        case (true, false): return "A click sends it to the chat at once."
        }
    }
}

private struct RoutingPage: View {
    @Bindable var model: SettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup(title: "Routing") {
                SettingRow(model: model, item: .routeSelections, title: "Route picks to their chat",
                           caption: model.routeSelections ? "A decision model picks the chat a pick belongs to."
                                                          : "A pick goes to the chat in the island.") {
                    Switch(isOn: $model.routeSelections)
                }
            }
            if model.routeSelections {
                SettingsGroup(title: "Decision model") {
                    SettingRow(model: model, item: .routeKey, title: "API key", caption: keyCaption) {
                        RouteField(text: $model.routeKeyInput, prompt: model.routeHasKey ? "Saved" : "Paste key",
                                   secure: true) { model.saveRouteKey() }
                    }
                    RowDivider()
                    SettingRow(model: model, item: .routeEndpoint, title: "Endpoint", caption: "⏎ saves. Empty: the default.") {
                        RouteField(text: $model.routeEndpoint, prompt: Routing.defaultEndpoint) { model.saveRouteTarget() }
                    }
                    RowDivider()
                    SettingRow(model: model, item: .routeModel, title: "Model", caption: "⏎ saves. Empty: the default.") {
                        RouteField(text: $model.routeModel, prompt: Routing.defaultModel) { model.saveRouteTarget() }
                    }
                }
                .transition(.opacity)
                SettingsGroup(title: "Instruction") {
                    SettingRow(model: model, item: .routeRules, title: "Your rules",
                               caption: model.routeRules.isEmpty ? "None. The built-in instruction only."
                                                                 : "Added after the built-in instruction.") {
                        if !model.routeRules.isEmpty {
                            Pill("Clear") { model.routeRules = "" }.transition(.opacity)
                        }
                    }
                    RulesEditor(model: model)
                }
                .transition(.opacity)
                .animation(Motion.snappy, value: model.routeRules.isEmpty)
                // Not a switch: all of it makes routing better. Pointing at it shows the details.
                Text("The model gets the picture, the selected element, the page path, and each chat's title and last message.")
                    .font(.system(size: 11)).foregroundStyle(.tertiary).padding(.horizontal, 4)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentShape(Rectangle())
                    .onHover { inside in if inside { withAnimation(Motion.content) { model.focus = .routeReads } } }
                    .transition(.opacity)
            }
        }
        .animation(Motion.snappy, value: model.routeSelections)
    }

    /// The key's state in a few words, for the row under the field.
    private var keyCaption: String {
        guard model.routeHasKey else { return "None yet. ⏎ saves it in the Keychain." }
        if model.routeChecking { return "Saved in the Keychain. Checking it…" }
        switch model.routeKeyState {
        case .works: return "Saved in the Keychain. It works."
        case .refused: return "Saved, but the provider refused it."
        case .failing: return "Saved. The last call failed."
        case .unknown: return "Saved in the Keychain."
        }
    }
}

/// The rules text: several lines, saved as you type. It sits under its row, in the same group.
private struct RulesEditor: View {
    @Bindable var model: SettingsModel

    var body: some View {
        ZStack(alignment: .topLeading) {
            if model.routeRules.isEmpty {
                Text("For example: selections from Figma go to the chat named Design.")
                    .font(.system(size: 12)).foregroundStyle(.tertiary)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .allowsHitTesting(false)
            }
            TextEditor(text: $model.routeRules)
                .font(.system(size: 12))
                .scrollContentBackground(.hidden)
                .scrollIndicators(.never)
        }
        .padding(.horizontal, 8).padding(.vertical, 7)
        .frame(height: 96)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(.black.opacity(0.25)))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(.white.opacity(0.08), lineWidth: 1))
        .padding(.horizontal, 10).padding(.bottom, 10)
        .onHover { inside in if inside { withAnimation(Motion.content) { model.focus = .routeRules } } }
    }
}

/// A short text field for a routing setting. ⏎ submits it.
private struct RouteField: View {
    @Binding var text: String
    let prompt: String
    var secure = false
    let onSubmit: () -> Void

    var body: some View {
        Group {
            if secure {
                SecureField("", text: $text, prompt: Text(prompt))
            } else {
                TextField("", text: $text, prompt: Text(prompt))
            }
        }
        .textFieldStyle(.plain).font(.system(size: 12)).lineLimit(1)
        .padding(.horizontal, 10).frame(width: 190, height: 28)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(.black.opacity(0.25)))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(.white.opacity(0.08), lineWidth: 1))
        .onSubmit(onSubmit)
    }
}

private struct ShortcutsPage: View {
    @Bindable var model: SettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup(title: "In any app") {
                SettingRow(model: model, item: .islandKey, title: "Open and close the island") {
                    ShortcutButton(model: model, shortcut: .showIsland, current: model.showIslandKey.label)
                }
                RowDivider()
                SettingRow(model: model, item: .dotKey, title: "Show or hide the dot") {
                    ShortcutButton(model: model, shortcut: .toggleDot, current: model.toggleDotKey?.label)
                }
                RowDivider()
                SettingRow(model: model, item: .wrongRouteKey, title: "Mark the last send as wrong chat") {
                    ShortcutButton(model: model, shortcut: .wrongRoute, current: model.wrongRouteKey?.label)
                }
                if model.controlOptionSelect {
                    RowDivider()
                    SettingRow(model: model, item: .holdKeys, title: "Hold to select") {
                        ShortcutButton(model: model, shortcut: .selectHold, current: SelectTrigger.label(model.selectHoldKeys))
                    }
                }
            }
            SettingsGroup(title: "In the island") {
                SettingRow(model: model, item: .chatsKey, title: "Switch chat") {
                    ShortcutButton(model: model, shortcut: .showChats, current: model.showChatsKey.label)
                }
                RowDivider()
                SettingRow(model: model, item: .openInT3Key, title: "Open the chat in T3 Code") {
                    ShortcutButton(model: model, shortcut: .openInT3, current: model.openInT3Key?.label)
                }
            }
            Text("Click a shortcut, then press the new keys. Esc cancels. The dot, the wrong chat mark and Open in T3 can be unbound.")
                .font(.system(size: 11)).foregroundStyle(.tertiary).padding(.leading, 4)
        }
    }
}

private struct ConnectionPage: View {
    @Bindable var model: SettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup(title: "This Mac") {
                SettingRow(model: model, item: .t3, title: "T3 Code", caption: connectionText) {
                    HStack(spacing: 10) {
                        StatusDotView(on: model.store.connection == .connected)
                        Pill("Reconnect") { model.actions.reconnect() }
                    }
                }
            }
            SettingsGroup(title: "Linked environments") {
                let envs = model.store.linked.values.sorted { $0.label < $1.label }
                if envs.isEmpty {
                    SettingRow(model: model, item: .environment(""), title: "None yet",
                               caption: "Link machines in T3 Code, under Settings → Labs.") { EmptyView() }
                }
                ForEach(Array(envs.enumerated()), id: \.element.id) { i, env in
                    if i > 0 { RowDivider() }
                    SettingRow(model: model, item: .environment(env.id), title: env.label,
                               caption: Self.describe(env.state), symbol: "server.rack") {
                        StatusDotView(on: env.state == .connected)
                    }
                }
            }
            SettingsGroup(title: "iPhone") {
                SettingRow(model: model, item: .phoneApp, title: "iPhone app",
                           caption: "Install the T3 Notch beta on TestFlight.", symbol: "arrow.down.app") {
                    Pill("TestFlight") {
                        NSWorkspace.shared.open(PhonePairing.testFlightURL)
                    }
                }
                RowDivider()
                SettingRow(model: model, item: .phonePairing, title: "Pair iPhone",
                           caption: phoneCaption, symbol: "iphone") {
                    Pill(model.phonePairingOpen ? "Hide" : "Show QR") {
                        withAnimation(Motion.snappy) { model.togglePhonePairing() }
                    }
                }
                if model.phonePairingOpen {
                    RowDivider()
                    PhonePairingCard(model: model)
                        .transition(.opacity)
                }
            }
            SettingsGroup(title: "Troubleshooting") {
                SettingRow(model: model, item: .newToken, title: "New access token",
                           caption: "If T3 Code no longer lets this app in.") {
                    Pill("New token") { model.actions.newToken() }
                }
                RowDivider()
                SettingRow(model: model, item: .logs, title: "Logs",
                           caption: "Useful to attach to a bug report.") {
                    Pill("Open folder") { model.actions.openLogs() }
                }
            }
        }
    }

    private var phoneCaption: String {
        if model.phonePairingOpen { return "Scan with T3 Notch or Camera on iPhone." }
        let targets = model.phonePairingTargets
        if targets.count == 1, let target = targets.first {
            return "Scan one QR code to connect to \(target.label)."
        }
        if targets.count > 1 {
            let names = targets.map(\.label).joined(separator: " and ")
            return "Scan one QR code to connect to \(names)."
        }
        return "Scan a one-time QR code to connect T3 Notch on iPhone."
    }

    private var connectionText: String {
        switch model.store.connection {
        case .connected: return "Connected."
        case .connecting: return "Connecting…"
        case .t3NotRunning: return "T3 Code is not running."
        case .failed(let reason): return "Can't connect: \(reason)"
        }
    }

    static func describe(_ state: LinkedEnvironment.State) -> String {
        switch state {
        case .connecting: return "Connecting…"
        case .connected: return "Connected. Its chats are in your list."
        case .failed(let reason): return "Can't reach it: \(reason)"
        case .unavailable(let reason): return "Can't pair: \(reason)"
        }
    }
}

/// Inline QR code card under Connection → iPhone.
private struct PhonePairingCard: View {
    @Bindable var model: SettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if model.phonePairingBusy {
                HStack(spacing: 14) {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(.white.opacity(0.06))
                        .frame(width: 200, height: 200)
                        .overlay(ProgressView().controlSize(.small))
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Making a one-time code…").font(.system(size: 13, weight: .medium))
                        Text("Asking T3 Code for short-lived pairing credentials.")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
            } else if let error = model.phonePairingError {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Could not make a QR code").font(.system(size: 13, weight: .medium))
                        Text(error).font(.system(size: 11)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Pill("Try again") { model.showPhonePairing() }
                }
            } else if let bundle = model.phonePairingBundle, let qr = model.phonePairingQR {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let remaining = max(0, Int(bundle.expiresAt.timeIntervalSince(context.date).rounded(.down)))
                    let expired = remaining == 0
                    HStack(alignment: .top, spacing: 14) {
                        qrTile(image: qr, expired: expired)
                        VStack(alignment: .leading, spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(bundle.title).font(.system(size: 13, weight: .semibold))
                                Text(bundle.subtitle).font(.system(size: 11)).foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                            Text(expired ? "Code expired." : "One-time code · \(Self.countdown(remaining))")
                                .font(.system(size: 11).monospacedDigit())
                                .foregroundStyle(expired ? Color.orange : Color.secondary)
                            if bundle.rulesInLinkOnly {
                                Text("Custom routing rules are too long for QR. Use Copy link to include them.")
                                    .font(.system(size: 11)).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if !bundle.skipped.isEmpty {
                                Text("Could not reach \(bundle.skipped.joined(separator: ", ")).")
                                    .font(.system(size: 11)).foregroundStyle(.orange)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            HStack(spacing: 8) {
                                Pill(model.phonePairingCopied ? "Copied" : "Copy link") {
                                    model.copyPhonePairingLink()
                                }
                                .disabled(expired)
                                .opacity(expired ? 0.45 : 1)
                                Pill("New code") {
                                    model.showPhonePairing()
                                }
                            }
                        }
                        Spacer(minLength: 0)
                    }
                }
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 12)
        .contentShape(Rectangle())
        .onHover { inside in
            if inside { withAnimation(Motion.content) { model.focus = .phonePairing } }
        }
    }

    @ViewBuilder
    private func qrTile(image: CGImage, expired: Bool) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.white)
            Image(decorative: image, scale: 1)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .padding(4)
                .opacity(expired ? 0.28 : 1)
            if expired {
                Text("Expired")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9).padding(.vertical, 4)
                    .background(Capsule().fill(.black.opacity(0.78)))
            }
        }
        .frame(width: 200, height: 200)
    }

    private static func countdown(_ seconds: Int) -> String {
        String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

private struct AboutPage: View {
    @Bindable var model: SettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 56, height: 56)
                    .shadow(color: .white.opacity(0.15), radius: 14)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text("T3 Notch").font(.system(size: 17, weight: .semibold))
                        if BuildInfo.isDev {
                            Text("DEV").font(.system(size: 10, weight: .bold)).foregroundStyle(.black)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Capsule().fill(.orange))
                        }
                    }
                    Text(BuildInfo.isDev ? "Version \(Updater.currentVersion), local build" : "Version \(Updater.currentVersion)")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 4)
            SettingsGroup(title: "Software update") {
                SettingRow(model: model, item: .updates, title: updateTitle, caption: updateCaption) {
                    UpdateButton(model: model)
                }
            }
            SettingsGroup(title: "App") {
                SettingRow(model: model, item: .quit, title: "Quit T3 Notch",
                           caption: "The island, the dot and the shortcuts stop until you open it again.") {
                    Pill("Quit") { model.actions.quit() }
                }
            }
        }
    }

    private var updateTitle: String {
        if let v = model.updater.availableVersion { return "Version \(v) is out" }
        return model.upToDate ? "Up to date" : "Automatic updates"
    }

    private var updateCaption: String {
        if BuildInfo.isDev { return "A local build never updates itself." }
        if model.updater.availableVersion != nil { return "Install it now; T3 Notch restarts." }
        return "Checked at launch and every six hours."
    }
}

// MARK: The explainer

/// The right side: what the setting under the pointer does, or what the tab is for. Each
/// has a picture: the keys of a shortcut as keycaps (they go down while you record new
/// ones, and light up once set), or a symbol on a key.
private struct ExplainerPanel: View {
    @Bindable var model: SettingsModel
    /// The panel's width; the keycaps shrink to fit inside it.
    let width: CGFloat

    struct Info {
        var hero: Hero
        var title: String
        var text: String
        var note: String?
    }

    enum Hero {
        case keys(SettingsModel.Shortcut)
        case symbol(String)
        case icon
    }

    var body: some View {
        let info = model.focus.map(self.info) ?? overview(model.tab)
        let id = model.focus.map { "\($0)" } ?? model.tab.rawValue
        VStack(alignment: .leading, spacing: 16) {
            hero(info.hero).frame(height: 96, alignment: .leading)
            VStack(alignment: .leading, spacing: 8) {
                Text(info.title).font(.system(size: 17, weight: .semibold))
                Text(info.text).font(.system(size: 13)).foregroundStyle(.secondary)
                    .lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                if let note = info.note {
                    Text(note).font(.system(size: 12)).foregroundStyle(.tertiary)
                        .lineSpacing(2).fixedSize(horizontal: false, vertical: true).padding(.top, 4)
                }
            }
        }
        .frame(width: width - 2 * SettingsLayout.explainerPadding, alignment: .leading)
        .id(id)
        .transition(.blurReplace)
        .padding(.horizontal, SettingsLayout.explainerPadding).padding(.top, 28)
        .animation(Motion.content, value: id)
    }

    @ViewBuilder private func hero(_ hero: Hero) -> some View {
        switch hero {
        case .keys(let shortcut):
            let recording = model.recording == shortcut
            let caps = recording && !model.held.isEmpty
                ? model.held.sorted { order($0) < order($1) }.map { KeyCap(symbol: $0, name: name($0)) }
                : model.keycaps(shortcut)
            if caps.isEmpty {
                SymbolKey(symbol: "keyboard", size: 64)
            } else {
                KeycapRow(caps: caps, lit: model.lit == shortcut, held: recording ? model.held : [],
                          size: fit(caps), click: model.lit == shortcut ? model.recorded : 0)
                    .animation(Motion.snappy, value: caps)
            }
        case .symbol(let name):
            SymbolKey(symbol: name, size: 64)
        case .icon:
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 80, height: 80)
                .shadow(color: .white.opacity(0.18), radius: 18)
        }
    }

    /// The keycap size that fits the row in the panel: 58, or 48 for four keys or more, and
    /// smaller when the panel is narrow (a space bar is 2.8 keys wide, the gaps 0.16).
    private func fit(_ caps: [KeyCap]) -> CGFloat {
        let preferred: CGFloat = caps.count > 3 ? 48 : 58
        let keys = caps.reduce(0) { $0 + ($1.symbol == "Space" ? 2.8 : 1) } + 0.16 * CGFloat(caps.count - 1)
        return min(preferred, ((width - 2 * SettingsLayout.explainerPadding) / keys).rounded(.down))
    }

    private func order(_ symbol: String) -> Int { ["⌃", "⌥", "⇧", "⌘"].firstIndex(of: symbol) ?? 9 }
    private func name(_ symbol: String) -> String? {
        ["⌃": "control", "⌥": "option", "⇧": "shift", "⌘": "command"][symbol]
    }

    private func overview(_ tab: SettingsTab) -> Info {
        switch tab {
        case .general:
            return Info(hero: .icon, title: "T3 Notch",
                        text: "Your T3 Code chats, in the notch at the top of the screen. Follow your agents, answer them and send them new work from any app, without going to T3 Code.",
                        note: "Point at a setting to see what it does.")
        case .island:
            return Info(hero: .symbol("capsule.inset.filled"), title: "The island",
                        text: "The island grows out of the notch and holds one chat: the agent's last reply, what it is doing now, and a field to write to it. Pick another chat with \(model.showChatsKey.label).",
                        note: "Point at a setting to see what it does.")
        case .select:
            return Info(hero: .keys(.selectHold), title: "Select mode",
                        text: "Show your agent what you mean: point at anything on screen, a button, a paragraph, a whole window, and click. The agent gets a picture of it and a description of what it is, with your comment. Here you choose how select mode starts and what a pick does.",
                        note: "Point at a setting to see what it does.")
        case .routing:
            return Info(hero: .symbol("arrow.triangle.branch"), title: "Routing",
                        text: "You pick something while the island shows one chat, but it belongs to another. With routing on, a decision model reads the pick and your list of chats, and the pick goes to the chat it names. When it is not sure, the pick stays where it was.",
                        note: "It needs an API key for the provider. Point at a setting to see what it does.")
        case .shortcuts:
            return Info(hero: .symbol("command"), title: "Shortcuts",
                        text: "The keys that reach T3 Notch. Those marked in any app work wherever you are; the others work while the island is open.",
                        note: "Click a shortcut and press the new keys. Esc cancels.")
        case .connection:
            return Info(hero: .symbol("point.3.connected.trianglepath.dotted"), title: "Connection",
                        text: "T3 Notch talks to the T3 Code app on this Mac. Through it, it also shows the chats of the machines T3 Code links to, and pairs the T3 Notch iPhone app.",
                        note: nil)
        case .about:
            return Info(hero: .symbol("sparkles"), title: "About",
                        text: "T3 Notch is a companion to T3 Code: it needs T3 Code running on this Mac. It keeps itself up to date, and restarts when it installs a new version.",
                        note: nil)
        }
    }

    private func info(_ item: SettingsItem) -> Info {
        let hold = SelectTrigger.label(model.selectHoldKeys)
        switch item {
        case .launchAtLogin:
            return Info(hero: .symbol("power"), title: "Launch at login",
                        text: "T3 Notch runs in the background, with no window and no icon in the Dock. With this on, it starts with your Mac, so the island and its shortcuts are there whenever T3 Code is.")
        case .expandOnHover:
            return Info(hero: .symbol("cursorarrow"), title: "Open on hover",
                        text: "Move the pointer onto the notch and the island opens with your chat in it. Move away and it folds back.",
                        note: "Turn it off if it opens when you only reach for the menu bar. The shortcut and the dot still open it.")
        case .statusDot:
            return Info(hero: .symbol("circle.fill"), title: "Status dot",
                        text: "A small light just right of the notch. It shows when an agent is working, when a chat has finished, and when one is waiting for your answer. Click it to open the island; right-click it for these settings.",
                        note: "Hide it during a film or a screen share.")
        case .finishedChats:
            return Info(hero: .symbol("checkmark.circle"), title: "Show finished chats",
                        text: "When an agent finishes, the dot makes room for the chat's title for a few seconds, then goes back. Click the title to open that chat in the island.",
                        note: "It does not show while the island is open, or when the chat is already in front in T3 Code.")
        case .dotKey:
            return Info(hero: .keys(.toggleDot), title: "Show or hide the dot",
                        text: "Hides the status dot, or brings it back, from any app. Handy before you share your screen.",
                        note: "Optional: the Status dot switch does the same. To remove the shortcut, click it, then Unbind.")
        case .wrongRouteKey:
            return Info(hero: .keys(.wrongRoute), title: "Mark the last send as wrong chat",
                        text: "When routing sent a selection to the wrong chat, press it to take the selection back there and pick the right chat. It works for the last selection you sent, also later.",
                        note: "Optional: the sent notice has the same control. Each mark is kept as a private test case on this Mac.")
        case .welcomeTour:
            return Info(hero: .symbol("sparkles"), title: "Welcome tour",
                        text: "The short tour from your first launch, in the island. It walks you through opening the island, picking a chat and select mode, with your real keys.")
        case .islandKey:
            return Info(hero: .keys(.showIsland), title: "Open and close the island",
                        text: "Opens the island from any app, ready to type to your chat. Press it again, or Esc, to close it.")
        case .enterSteers:
            return Info(hero: .symbol("return"), title: "⏎ while an agent works",
                        text: "When the agent is still busy, a message can go two ways. Steer sends it into the running turn, so the agent reads it at once and can change course. Queue holds it, and sends it as the next turn once the agent is done.",
                        note: "⏎ does the one you pick here, ⌘⏎ the other. When the agent is idle, ⏎ just sends.")
        case .syncDraft:
            return Info(hero: .symbol("arrow.left.arrow.right"), title: "Share the draft with T3",
                        text: "The island's message field and T3 Code's are one draft while both show the same chat. Start typing in one, finish in the other.",
                        note: "Turn it off to keep the two apart.")
        case .showWhenFinished:
            return Info(hero: .symbol("bell.badge"), title: "Open when a chat finishes",
                        text: "When an agent finishes, the island opens by itself to show its reply, then folds away. It stays closed while T3 Code is on screen, since you can see the reply there.")
        case .showThinking:
            return Info(hero: .symbol("brain"), title: "While an agent works",
                        text: "What the island shows while the agent is busy. Thinking shows its reasoning as it streams, in place of the last reply. Step shows one short line, such as the file it is reading or the command it runs.")
        case .holdSelect:
            return Info(hero: .keys(.selectHold), title: "Select by holding \(hold)",
                        text: "Hold the keys in any app and what is under the pointer lights up. Scroll to take more or less of it, or drag across a region. Click to pick it; Picking, below, sets what happens next.",
                        note: "Tap the keys instead of holding them, and select mode stays on until Esc.")
        case .holdKeys:
            return Info(hero: .keys(.selectHold), title: "Keys to hold",
                        text: "Click the button, then press the keys together and let go. Any two or more of Control, Option, Shift and Command.",
                        note: "Pick keys your other apps do not hold down on their own.")
        case .selectFreeze:
            return Info(hero: .symbol("snowflake"), title: "Freeze the screen",
                        text: "With this on, the screen turns into a still picture the moment select mode starts, so nothing moves while you pick: an open menu, a tooltip, a playing video, a log that scrolls. You can still point at anything in it.",
                        note: "Off, the screen stays live until you click, and the picture is taken then.")
        case .selectComment:
            return Info(hero: .symbol("text.bubble"), title: "Ask for a comment",
                        text: "After a click, a small field opens beside what you picked, to tell the agent what you mean: \"make this blue\", \"why is this empty?\". The comment goes with the picture.",
                        note: "Off, a click is the whole gesture: the pick goes straight to the island or the chat.")
        case .selectSends:
            return Info(hero: .symbol("paperplane"), title: "Where a pick goes",
                        text: "Island: the pick waits as a chip in the island's message field, so you can add more picks and text, then send it all together. Chat: the pick and its comment go to the agent at once, as their own message.",
                        note: model.selectComment ? "In the comment field, ⏎ does what you pick here and ⌘⏎ the other." : nil)
        case .permissions:
            return Info(hero: .symbol("lock.shield"), title: "Permissions",
                        text: "To see what is under the pointer, select mode needs \(Permission.accessibility.title). To take the picture your agent gets, it needs Screen Recording. Both are in System Settings → Privacy & Security.",
                        note: model.missingPermissions.isEmpty ? nil : "Turn on opens System Settings, with a guide beside it.")
        case .browserExtension:
            return Info(hero: .symbol("puzzlepiece.extension"), title: "Browser extension",
                        text: "In a browser, select mode sees only what is on screen. With the extension, a pick also carries the page element itself: its text, its link and where it sits on the page.",
                        note: model.browserConnected ? nil
                            : "To add it: Show folder, then open your browser's extensions page, turn on Developer mode, choose Load unpacked and pick that folder. Works in Chrome, Arc, Dia and Brave.")
        case .routeSelections:
            return Info(hero: .symbol("arrow.triangle.branch"), title: "Route picks to their chat",
                        text: "At the click, the picture, the app, the window and the page's address go to the decision model with the names of your chats. It answers before you finish the comment. The island then shows the chosen chat, and the pick lands there.",
                        note: "An arrow in the island's title, or ⌘Z, sends the pick back to the chat before. A chat chosen by hand in the comment card is not routed.")
        case .routeKey:
            return Info(hero: .symbol("key"), title: "API key",
                        text: "The key for the provider at the endpoint. Paste it and press ⏎: it goes to the Keychain and never shows again. One small call then checks that the provider takes it.",
                        note: "To change it, paste a new one.")
        case .routeEndpoint:
            return Info(hero: .symbol("network"), title: "Endpoint",
                        text: "Where the decision model is asked. The default is OpenRouter's decisions endpoint.",
                        note: "Leave it empty for the default.")
        case .routeModel:
            return Info(hero: .symbol("cpu"), title: "Model",
                        text: "The decision model that picks the chat. It must take a picture and answer with a choice.",
                        note: "Leave it empty for the default.")
        case .commandLine:
            return Info(hero: .symbol("terminal"), title: "Command line tool",
                        text: "t3notch lets you and your agents read and change every setting here from a terminal, and T3 Notch takes a change at once. Install writes a small script to ~/.local/bin that runs this copy of T3 Notch; no password is needed.",
                        note: "Try: t3notch settings. An agent can install it too: \"<app>/Contents/MacOS/T3Notch\" --install-cli")
        case .routeRules:
            return Info(hero: .symbol("text.badge.checkmark"), title: "Your rules",
                        text: "Your own rules for the decision model, in plain words. They go after the built-in instruction, which stays as it is: it tells the model to prefer the chat you opened last and to treat what is on screen as data. Name chats as they are titled. A rule moves a pick only when the model is fairly sure (0.6).",
                        note: "Agents can set them too: t3notch settings set routeRules --file rules.txt")
        case .routeReads:
            return Info(hero: .symbol("eye"), title: "What it reads",
                        text: "For each pick: a picture of it, the app, the window title, the page's host and path, the selected element in short and your comment. For up to 30 chats: the title, project, branch, times, state and last message.",
                        note: "All of it goes to the provider at the endpoint, with your rules.")
        case .chatsKey:
            return Info(hero: .keys(.showChats), title: "Switch chat",
                        text: "In the open island, lists your chats in T3 Code's order. Pick one and the island follows it.")
        case .openInT3Key:
            return Info(hero: .keys(.openInT3), title: "Open the chat in T3 Code",
                        text: "In the open island, brings T3 Code forward on the chat you are looking at.",
                        note: "Optional: the arrow at the top right of the island does the same. To remove the shortcut, click it, then Unbind.")
        case .t3:
            return Info(hero: .symbol("macwindow"), title: "T3 Code",
                        text: "T3 Notch connects to the T3 Code app on this Mac on its own, and connects again if T3 Code restarts. Reconnect starts over at once.")
        case .environment(let id):
            guard let env = model.store.linked[id] else {
                return Info(hero: .symbol("server.rack"), title: "Linked environments",
                            text: "Machines that T3 Code links to, such as a server or another Mac. Their chats show in your list next to this Mac's.",
                            note: "Add one in T3 Code: Settings → Labs → Linked environments.")
            }
            let address = env.httpBase?.host() ?? "the address T3 Code gives"
            var note: String?
            switch env.state {
            case .failed(let reason), .unavailable(let reason): note = reason
            default: break
            }
            return Info(hero: .symbol("server.rack"), title: env.label,
                        text: "A machine T3 Code links to. Its chats are in your list, and what you send goes straight to it, at \(address).",
                        note: note)
        case .phoneApp:
            return Info(hero: .symbol("arrow.down.app"), title: "iPhone app",
                        text: "Opens the public TestFlight beta for T3 Notch on iPhone. Install TestFlight on your phone, join the beta, then scan the pairing QR code below.",
                        note: PhonePairing.testFlightURL.absoluteString)
        case .phonePairing:
            return Info(hero: .symbol("qrcode"), title: "Pair iPhone",
                        text: "Shows one QR code for the T3 Notch iPhone app. One scan pairs this Mac and all connected linked machines, and carries over your routing key automatically.",
                        note: "Each code works once and expires after a few minutes.")
        case .newToken:
            return Info(hero: .symbol("key"), title: "New access token",
                        text: "T3 Notch signs in to T3 Code with a token of its own, made on first launch. Make a new one if it keeps failing to connect after T3 Code was reinstalled or reset.")
        case .logs:
            return Info(hero: .symbol("doc.text.magnifyingglass"), title: "Logs",
                        text: "When T3 Code changes how it talks to apps, T3 Notch saves what it received here. Attach them to a bug report.")
        case .updates:
            return Info(hero: .symbol("arrow.triangle.2.circlepath"), title: "Updates",
                        text: "T3 Notch looks for a new version at launch and every six hours. When one is out, this button turns green; click it to install, and T3 Notch restarts.")
        case .quit:
            return Info(hero: .symbol("power"), title: "Quit T3 Notch",
                        text: "Closes T3 Notch. The island, the dot and the shortcuts stop until you open it again from Applications.")
        }
    }
}

// MARK: Pieces

/// A titled card of rows, as in the welcome tour.
private struct SettingsGroup<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary).padding(.leading, 4)
            VStack(spacing: 0) { content }
                .padding(.horizontal, 6).padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(.white.opacity(0.06)))
        }
    }
}

private struct RowDivider: View {
    var body: some View { Rectangle().fill(.white.opacity(0.07)).frame(height: 1).padding(.horizontal, 10) }
}

/// One setting: its name, a line on what it does, and its control. The pointer on it shows
/// the full explanation beside the list.
private struct SettingRow<Control: View>: View {
    let model: SettingsModel
    let item: SettingsItem
    let title: String
    var caption: String?
    var symbol: String?
    @ViewBuilder var control: Control
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 10) {
            if let symbol {
                Image(systemName: symbol).font(.system(size: 12)).foregroundStyle(.secondary).frame(width: 16)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13))
                if let caption {
                    Text(caption).font(.system(size: 11)).foregroundStyle(.secondary)
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                        .contentTransition(.opacity)
                        .animation(Motion.content, value: caption)
                }
            }
            Spacer(minLength: 12)
            control
        }
        .padding(.horizontal, 10).padding(.vertical, 9)
        .frame(minHeight: 44)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(.white.opacity(hovering ? 0.05 : 0)))
        .contentShape(Rectangle())
        .onHover { inside in
            withAnimation(Motion.hover) { hovering = inside }
            if inside { withAnimation(Motion.content) { model.focus = item } }
        }
    }
}

private struct Switch: View {
    @Binding var isOn: Bool
    var body: some View { Toggle("", isOn: $isOn).labelsHidden().toggleStyle(.switch).controlSize(.small) }
}

/// Two or three choices in a capsule; the chosen one sits on a lit pill that slides over.
private struct Choice<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [(Value, String)]
    @Namespace private var pill

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.0) { value, label in
                let on = value == selection
                Button { withAnimation(Motion.snappy) { selection = value } } label: {
                    Text(label).font(.system(size: 12, weight: on ? .semibold : .medium))
                        .lineLimit(1).fixedSize()
                        .foregroundStyle(on ? .primary : .secondary)
                        .padding(.horizontal, 11).frame(height: 24)
                        .background {
                            if on {
                                Capsule().fill(.white.opacity(0.16))
                                    .overlay(Capsule().strokeBorder(.white.opacity(0.12), lineWidth: 1))
                                    .matchedGeometryEffect(id: "pill", in: pill)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(Capsule().fill(.black.opacity(0.25)))
    }
}

private struct Pill: View {
    let title: String
    let action: () -> Void
    init(_ title: String, action: @escaping () -> Void) { self.title = title; self.action = action }

    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 12, weight: .medium))
                .lineLimit(1).fixedSize()
                .padding(.horizontal, 12).frame(height: 28)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .capsule)
    }
}

/// A shortcut's keys; click to record new ones. The select keys are held down together and
/// let go.
private struct ShortcutButton: View {
    let model: SettingsModel
    let shortcut: SettingsModel.Shortcut
    let current: String?

    var body: some View {
        let recording = model.recording == shortcut
        let hold = shortcut == .selectHold
        let taken = model.taken == shortcut
        let label = recording
            ? (model.held.isEmpty ? (hold ? "Hold keys" : "Press keys") : SelectTrigger.label(heldFlags) + (hold ? "" : "…"))
            : taken ? (hold ? "Two or more" : "Taken") : current ?? "None"
        HStack(spacing: 6) {
            // While it records, a shortcut with another way in can be removed.
            if recording, shortcut.canUnbind, current != nil {
                Button { model.unbind(shortcut) } label: {
                    Text("Unbind").font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 11).frame(height: 28)
                        .background(Capsule().fill(Color.red.opacity(0.85)))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help("Remove this shortcut")
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
            box(recording: recording, taken: taken, label: label)
        }
        .animation(Motion.snappy, value: recording)
    }

    private func box(recording: Bool, taken: Bool, label: String) -> some View {
        Button {
            recording ? model.cancelRecording() : model.startRecording(shortcut)
        } label: {
            Text(label)
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .foregroundStyle(recording ? Color.accentColor : taken ? .red : model.lit == shortcut ? green
                                 : current == nil ? .secondary : .primary)
                .contentTransition(.opacity)
                .padding(.horizontal, 10).frame(height: 28)
                .frame(minWidth: 84)
        }
        .buttonStyle(.plain)
        .glassEffect(recording ? .regular.tint(.accentColor.opacity(0.35)).interactive() : .regular.interactive(), in: .capsule)
        .animation(Motion.snappy, value: label)
    }

    private var heldFlags: NSEvent.ModifierFlags {
        var f: NSEvent.ModifierFlags = []
        for (flag, s) in [(NSEvent.ModifierFlags.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
            where model.held.contains(s) { f.insert(flag) }
        return f
    }
}

private struct UpdateButton: View {
    let model: SettingsModel

    var body: some View {
        if let version = model.updater.availableVersion {
            let installing: Bool = { if case .installing = model.updater.state { return true }; return false }()
            Button { model.updater.install() } label: {
                HStack(spacing: 5) {
                    if installing {
                        ProgressView().controlSize(.mini).tint(.white)
                    } else {
                        Image(systemName: "arrow.up").font(.system(size: 11, weight: .heavy))
                    }
                    Text("Install \(version)").font(.system(size: 12, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 12).frame(height: 28)
                .background(Capsule().fill(green))
                .shadow(color: green.opacity(0.6), radius: 6)
            }
            .buttonStyle(.plain)
            .disabled(installing)
            .transition(.blurReplace.combined(with: .scale(0.8)))
        } else {
            Button { model.checkForUpdates() } label: {
                HStack(spacing: 6) {
                    Image(systemName: model.upToDate ? "checkmark" : "arrow.triangle.2.circlepath")
                        .font(.system(size: 11, weight: .semibold))
                        .contentTransition(.symbolEffect(.replace))
                        .symbolEffect(.rotate, options: .repeating, isActive: model.checking)
                        .foregroundStyle(model.upToDate ? green : .primary)
                    Text(model.checking ? "Checking" : "Check now").font(.system(size: 12, weight: .medium))
                }
                .padding(.horizontal, 12).frame(height: 28)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .capsule)
            .disabled(model.checking || BuildInfo.isDev)
        }
    }
}

private struct StatusDotView: View {
    let on: Bool
    var body: some View {
        Circle().fill(on ? green : Color.gray).frame(width: 7, height: 7)
            .shadow(color: on ? green.opacity(0.7) : .clear, radius: 4)
    }
}

private struct StatusMark: View {
    let ok: Bool
    var body: some View {
        Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
            .font(.system(size: 15)).foregroundStyle(ok ? green : .orange)
    }
}

/// A symbol on a key, drawn like the tour's keycaps.
private struct SymbolKey: View {
    let symbol: String
    var size: CGFloat = 64

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
        let depth = max(2, size * 0.085)
        Image(systemName: symbol)
            .font(.system(size: size * 0.4, weight: .medium))
            .frame(width: size, height: size)
            .background { Keycap.face(shape, lit: false, flash: 0, down: 0) }
            .background(shape.fill(Color(white: 0.055)).offset(y: depth))
            .shadow(color: .black.opacity(0.5), radius: 5, y: 3)
    }
}
