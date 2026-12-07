import AppKit
import Carbon.HIToolbox
import ServiceManagement

/// Every setting of T3 Notch in one table: its key (the UserDefaults key), type, default, what
/// it means, and how it is read, checked and written. The `t3notch settings` command line is
/// made from this table. The settings window writes through the same `Settings` and `Routing`
/// accessors and checks shortcuts with the same functions (`SettingsTable.checkIslandKey`), so
/// a value is valid in one exactly when it is valid in the other. A new setting goes here,
/// and gets a row in the window by its `item`.
struct SettingSpec {
    enum Kind: String {
        case bool, text, url, multiline, shortcut, modifiers, secret
    }

    let key: String
    let kind: Kind
    /// The settings window's tab and row.
    let tab: SettingsTab
    let item: SettingsItem
    /// One line: what it does.
    let meaning: String
    /// A shortcut that may be "none".
    var optional = false
    let defaultValue: String
    let get: () -> String
    /// Checks and writes the value as text. Throws with what is valid.
    let set: (String) throws(SettingError) -> Void

    var isDefault: Bool { kind != .secret && get() == defaultValue }

    /// The values this setting takes, in words, for an error and for `get`.
    var valid: String {
        switch kind {
        case .bool: return "true, false"
        case .text: return "any text"
        case .url: return "an http or https address"
        case .multiline: return "any text, up to \(Routing.maxRules) characters; - reads stdin, --file <path> a file"
        case .shortcut:
            return "modifiers and a key joined by +, such as cmd+k or opt+shift+space"
                + (optional ? "; none unbinds it" : "")
        case .modifiers: return "two or more of ctrl, opt, shift, cmd joined by +, such as ctrl+opt"
        case .secret: return "the key on stdin (never as an argument); get says saved or none"
        }
    }
}

struct SettingError: Error {
    let message: String
    var help: String?
    /// 2: the input was wrong. 1: the input was fine but it could not be done.
    var code: Int32 = 2
}

@MainActor
enum SettingsTable {
    static func spec(_ key: String) -> SettingSpec? { all.first { $0.key == key } }

    static let all: [SettingSpec] = [
        // General
        SettingSpec(key: "launchAtLogin", kind: .bool, tab: .general, item: .launchAtLogin,
                    meaning: "Start T3 Notch when you log in.", defaultValue: "false",
                    get: { text(SMAppService.mainApp.status == .enabled) },
                    set: { v throws(SettingError) in
                        let on = try bool(v, "launchAtLogin")
                        do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
                        catch { throw SettingError(message: "macOS refused the login item change", help: "Change it in System Settings > General > Login Items", code: 1) }
                    }),
        boolSpec("expandOnHover", .general, .expandOnHover, "Rest the pointer on the notch to open the island.", true,
                 { Settings.expandOnHover }, { Settings.expandOnHover = $0 }),
        boolSpec("statusDotHidden", .general, .statusDot, "Hide the status dot beside the notch.", false,
                 { UserDefaults.standard.bool(forKey: "statusDotHidden") },
                 { UserDefaults.standard.set($0, forKey: "statusDotHidden") }),
        boolSpec("showFinishedChats", .general, .finishedChats, "Show a finished chat's title beside the notch for a moment.", true,
                 { Settings.showFinishedChats }, { Settings.showFinishedChats = $0 }),
        SettingSpec(key: "toggleDotKey", kind: .shortcut, tab: .general, item: .dotKey,
                    meaning: "Shortcut in any app that hides or shows the status dot.", optional: true,
                    defaultValue: KeyBinding.toggleDot.text,
                    get: { Settings.toggleDotKey?.text ?? "none" },
                    set: { v throws(SettingError) in
                        let b = try optionalShortcut(v, "toggleDotKey")
                        if let b {
                            try checkGlobalKey(b)
                            if b.sameKeys(as: Settings.showIslandKey) {
                                throw SettingError(message: "\(b.text) is already the island's shortcut (showIslandKey)")
                            }
                        }
                        Settings.toggleDotKey = b
                    }),
        SettingSpec(key: "wrongRouteKey", kind: .shortcut, tab: .shortcuts, item: .wrongRouteKey,
                    meaning: "Shortcut in any app that marks the last sent selection as sent to the wrong chat.",
                    optional: true, defaultValue: KeyBinding.wrongRoute.text,
                    get: { Settings.wrongRouteKey?.text ?? "none" },
                    set: { v throws(SettingError) in
                        let b = try optionalShortcut(v, "wrongRouteKey")
                        if let b {
                            try checkGlobalKey(b)
                            if b.sameKeys(as: Settings.showIslandKey) || Settings.toggleDotKey.map(b.sameKeys) == true {
                                throw SettingError(message: "\(b.text) is already another shortcut of T3 Notch")
                            }
                        }
                        Settings.wrongRouteKey = b
                    }),
        // Island
        SettingSpec(key: "showIslandKey", kind: .shortcut, tab: .island, item: .islandKey,
                    meaning: "Shortcut in any app that opens and closes the island.",
                    defaultValue: KeyBinding.showIsland.text,
                    get: { Settings.showIslandKey.text },
                    set: { v throws(SettingError) in
                        let b = try shortcut(v, "showIslandKey")
                        try checkGlobalKey(b)
                        if let dot = Settings.toggleDotKey, b.sameKeys(as: dot) {
                            throw SettingError(message: "\(b.text) is already the dot's shortcut (toggleDotKey)")
                        }
                        Settings.showIslandKey = b
                    }),
        boolSpec("showWhenChatFinishes", .island, .showWhenFinished,
                 "Open the island when a chat finishes, while T3 Code is not on screen.", true,
                 { UserDefaults.standard.object(forKey: "showWhenChatFinishes") as? Bool ?? true },
                 { Settings.showWhenChatFinishes = $0 }),
        boolSpec("enterSteers", .island, .enterSteers,
                 "While an agent works, Enter steers the running turn and Cmd+Enter queues; false is the other way round.", true,
                 { Settings.enterSteers }, { Settings.enterSteers = $0 }),
        boolSpec("syncDraft", .island, .syncDraft, "The island and T3's message field share one draft.", true,
                 { Settings.syncDraft }, { Settings.syncDraft = $0 }),
        boolSpec("showThinking", .island, .showThinking,
                 "While an agent works, show its thinking in place of the last reply; false shows one line.", false,
                 { Settings.showThinking }, { Settings.showThinking = $0 }),
        // Select
        boolSpec("controlOptionSelect", .select, .holdSelect, "Holding the select keys in any app starts select mode.", true,
                 { Settings.controlOptionSelect }, { Settings.controlOptionSelect = $0 }),
        SettingSpec(key: "selectHoldKeys", kind: .modifiers, tab: .select, item: .holdKeys,
                    meaning: "The keys to hold for select mode.", defaultValue: "ctrl+opt",
                    get: { modifiersText(Settings.selectHoldKeys) },
                    set: { v throws(SettingError) in Settings.selectHoldKeys = try modifiers(v) }),
        boolSpec("selectFreeze", .select, .selectFreeze, "Freeze the screen while you pick.", false,
                 { Settings.selectFreeze }, { Settings.selectFreeze = $0 }),
        boolSpec("selectComment", .select, .selectComment, "A pick opens a comment field before it goes anywhere.", true,
                 { Settings.selectComment }, { Settings.selectComment = $0 }),
        boolSpec("selectSends", .select, .selectSends,
                 "Enter on a pick sends it to the chat now and Cmd+Enter adds it to the next message; false is the other way round.", false,
                 { Settings.selectSends }, { Settings.selectSends = $0 }),
        // Routing
        boolSpec("routeSelections", .routing, .routeSelections, "A decision model picks the chat a selection belongs to.", false,
                 { Routing.enabled }, { Routing.enabled = $0 }),
        SettingSpec(key: "routeKey", kind: .secret, tab: .routing, item: .routeKey,
                    meaning: "The decision model's API key, in the Keychain. Never printed.", defaultValue: "none",
                    get: { RouteKey.forget(); return RouteKey.read() == nil ? "none" : "saved" },
                    set: { v throws(SettingError) in
                        guard RouteKey.save(v), v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || RouteKey.read() != nil else {
                            throw SettingError(message: "the Keychain refused the key", code: 1)
                        }
                        Routing.keyState = .unknown
                    }),
        SettingSpec(key: "routeEndpoint", kind: .url, tab: .routing, item: .routeEndpoint,
                    meaning: "The Decisions endpoint routing calls.", defaultValue: Routing.defaultEndpoint,
                    get: { Routing.endpoint },
                    set: { v throws(SettingError) in
                        let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard let url = URL(string: t), ["http", "https"].contains(url.scheme ?? ""), url.host != nil else {
                            throw SettingError(message: "not an http or https address: \(t)")
                        }
                        Routing.endpoint = t
                        Routing.keyState = .unknown
                    }),
        SettingSpec(key: "routeModel", kind: .text, tab: .routing, item: .routeModel,
                    meaning: "The decision model routing asks.", defaultValue: Routing.defaultModel,
                    get: { Routing.model },
                    set: { v throws(SettingError) in
                        let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !t.isEmpty else { throw SettingError(message: "the model is empty", help: "t3notch settings reset routeModel") }
                        Routing.model = t
                        Routing.keyState = .unknown
                    }),
        SettingSpec(key: "routeRules", kind: .multiline, tab: .routing, item: .routeRules,
                    meaning: "Your own rules for the decision model, added after the built-in instruction.", defaultValue: "",
                    get: { Routing.rules },
                    set: { v throws(SettingError) in
                        guard v.count <= Routing.maxRules else {
                            throw SettingError(message: "the rules have \(v.count) characters; the most is \(Routing.maxRules)")
                        }
                        Routing.rules = v
                    }),
        // Shortcuts in the island
        SettingSpec(key: "showChatsKey", kind: .shortcut, tab: .shortcuts, item: .chatsKey,
                    meaning: "The island's shortcut for the chat list.", defaultValue: KeyBinding.showChats.text,
                    get: { Settings.showChatsKey.text },
                    set: { v throws(SettingError) in
                        let b = try shortcut(v, "showChatsKey")
                        try checkIslandKey(b, besides: Settings.openInT3Key)
                        Settings.showChatsKey = b
                    }),
        SettingSpec(key: "openInT3Key", kind: .shortcut, tab: .shortcuts, item: .openInT3Key,
                    meaning: "The island's shortcut that opens the chat in T3 Code.", optional: true,
                    defaultValue: KeyBinding.openInT3.text,
                    get: { Settings.openInT3Key?.text ?? "none" },
                    set: { v throws(SettingError) in
                        let b = try optionalShortcut(v, "openInT3Key")
                        if let b { try checkIslandKey(b, besides: Settings.showChatsKey) }
                        Settings.openInT3Key = b
                    }),
    ]

    // MARK: Checks, shared with the settings window

    /// An island shortcut must not be one of its fixed ones or its other rebindable one.
    static func checkIslandKey(_ b: KeyBinding, besides other: KeyBinding?) throws(SettingError) {
        if KeyBinding.islandReserved.contains(where: { $0.sameKeys(as: b) }) {
            throw SettingError(message: "\(b.text) is one of the island's fixed keys")
        }
        if let other, other.sameKeys(as: b) {
            throw SettingError(message: "\(b.text) is already the island's other shortcut")
        }
    }

    /// A shortcut in any app needs a modifier, unless it is a function key. Whether macOS or
    /// another app owns it shows only when the running app registers it.
    static func checkGlobalKey(_ b: KeyBinding) throws(SettingError) {
        if b.modifiers == 0 && !KeyBinding.isFunctionKey(UInt16(b.keyCode)) {
            throw SettingError(message: "\(b.text) needs a modifier in any app", help: "for example opt+\(b.text)")
        }
    }

    // MARK: Parsing

    private static func boolSpec(_ key: String, _ tab: SettingsTab, _ item: SettingsItem, _ meaning: String, _ fallback: Bool,
                                 _ get: @escaping () -> Bool, _ set: @escaping (Bool) -> Void) -> SettingSpec {
        SettingSpec(key: key, kind: .bool, tab: tab, item: item, meaning: meaning, defaultValue: text(fallback),
                    get: { text(get()) }, set: { v throws(SettingError) in set(try bool(v, key)) })
    }

    static func text(_ b: Bool) -> String { b ? "true" : "false" }

    static func bool(_ v: String, _ key: String) throws(SettingError) -> Bool {
        switch v.lowercased() {
        case "true", "on", "yes", "1": return true
        case "false", "off", "no", "0": return false
        default: throw SettingError(message: "\(key) takes true or false, not \(v)")
        }
    }

    private static let modifierNames: [(String, NSEvent.ModifierFlags, Int)] = [
        ("ctrl", .control, controlKey), ("opt", .option, optionKey), ("shift", .shift, shiftKey), ("cmd", .command, cmdKey),
    ]
    private static let modifierAliases = ["control": "ctrl", "option": "opt", "alt": "opt", "command": "cmd",
                                          "⌃": "ctrl", "⌥": "opt", "⇧": "shift", "⌘": "cmd"]

    static func modifiersText(_ flags: NSEvent.ModifierFlags) -> String {
        modifierNames.filter { flags.contains($0.1) }.map(\.0).joined(separator: "+")
    }

    static func modifiers(_ v: String) throws(SettingError) -> NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        for part in v.lowercased().split(separator: "+").map(String.init) {
            let name = modifierAliases[part] ?? part
            guard let m = modifierNames.first(where: { $0.0 == name }) else {
                throw SettingError(message: "\(part) is not a modifier", help: "use two or more of ctrl, opt, shift, cmd, such as ctrl+opt")
            }
            flags.insert(m.1)
        }
        guard SelectTrigger.usable(flags) else {
            throw SettingError(message: "select mode needs two or more of ctrl, opt, shift, cmd", help: "for example ctrl+opt")
        }
        return flags
    }

    static func optionalShortcut(_ v: String, _ key: String) throws(SettingError) -> KeyBinding? {
        v.lowercased() == "none" ? nil : try shortcut(v, key)
    }

    static func shortcut(_ v: String, _ key: String) throws(SettingError) -> KeyBinding {
        guard let b = KeyBinding(text: v) else {
            throw SettingError(message: "\(key) cannot be \(v)",
                               help: "modifiers and one key joined by +, such as cmd+k or opt+shift+space; keys: a-z, 0-9, space, return, tab, delete, escape, left, right, up, down, f1-f12, and , . / ; ' [ ] \\ - = `")
        }
        return b
    }
}

// MARK: - Shortcuts as text

extension KeyBinding {
    /// Key codes by the names the command line uses, with the label the island shows.
    fileprivate static let keyNames: [(name: String, code: Int, label: String)] = {
        var out: [(String, Int, String)] = []
        let letters = [kVK_ANSI_A, kVK_ANSI_B, kVK_ANSI_C, kVK_ANSI_D, kVK_ANSI_E, kVK_ANSI_F, kVK_ANSI_G, kVK_ANSI_H, kVK_ANSI_I,
                       kVK_ANSI_J, kVK_ANSI_K, kVK_ANSI_L, kVK_ANSI_M, kVK_ANSI_N, kVK_ANSI_O, kVK_ANSI_P, kVK_ANSI_Q, kVK_ANSI_R,
                       kVK_ANSI_S, kVK_ANSI_T, kVK_ANSI_U, kVK_ANSI_V, kVK_ANSI_W, kVK_ANSI_X, kVK_ANSI_Y, kVK_ANSI_Z]
        for (i, code) in letters.enumerated() {
            let c = String(UnicodeScalar(UInt8(97 + i)))
            out.append((c, code, c.uppercased()))
        }
        let digits = [kVK_ANSI_0, kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9]
        for (i, code) in digits.enumerated() { out.append(("\(i)", code, "\(i)")) }
        let fkeys = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12]
        for (i, code) in fkeys.enumerated() { out.append(("f\(i + 1)", code, "F\(i + 1)")) }
        out += [("space", kVK_Space, "Space"), ("return", kVK_Return, "⏎"), ("tab", kVK_Tab, "⇥"),
                ("delete", kVK_Delete, "⌫"), ("escape", kVK_Escape, "⎋"), ("left", kVK_LeftArrow, "←"),
                ("right", kVK_RightArrow, "→"), ("up", kVK_UpArrow, "↑"), ("down", kVK_DownArrow, "↓"),
                (",", kVK_ANSI_Comma, ","), (".", kVK_ANSI_Period, "."), ("/", kVK_ANSI_Slash, "/"),
                (";", kVK_ANSI_Semicolon, ";"), ("'", kVK_ANSI_Quote, "'"), ("[", kVK_ANSI_LeftBracket, "["),
                ("]", kVK_ANSI_RightBracket, "]"), ("\\", kVK_ANSI_Backslash, "\\"), ("-", kVK_ANSI_Minus, "-"),
                ("=", kVK_ANSI_Equal, "="), ("`", kVK_ANSI_Grave, "`")]
        return out
    }()
    private static let keyAliases = ["enter": "return", "esc": "escape", "backspace": "delete", "comma": ",",
                                     "period": ".", "slash": "/", "minus": "-", "equal": "="]

    static func isFunctionKey(_ code: UInt16) -> Bool {
        (122...135).contains(Int(code)) || [96, 97, 98, 99, 100, 101, 103, 105, 106, 107, 109, 111, 113, 118, 120].contains(Int(code))
    }

    /// The shortcut as the command line writes it: `cmd+k`, `opt+shift+space`.
    var text: String {
        var parts: [String] = []
        if modifiers & UInt32(controlKey) != 0 { parts.append("ctrl") }
        if modifiers & UInt32(optionKey) != 0 { parts.append("opt") }
        if modifiers & UInt32(shiftKey) != 0 { parts.append("shift") }
        if modifiers & UInt32(cmdKey) != 0 { parts.append("cmd") }
        parts.append(Self.keyNames.first { $0.code == Int(keyCode) }?.name ?? key.lowercased())
        return parts.joined(separator: "+")
    }

    /// Reads `cmd+k`. Nil when a part is unknown, there is not exactly one key, or the key
    /// has no modifier and is not a function key (as a recorded shortcut).
    init?(text: String) {
        let parts = text.lowercased().replacingOccurrences(of: " ", with: "").split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        // "+" itself is not a key here, so an empty part is an error.
        guard !parts.contains(where: \.isEmpty) else { return nil }
        var mods: UInt32 = 0
        var key: (name: String, code: Int, label: String)?
        let carbon = ["ctrl": controlKey, "control": controlKey, "⌃": controlKey, "opt": optionKey, "option": optionKey,
                      "alt": optionKey, "⌥": optionKey, "shift": shiftKey, "⇧": shiftKey, "cmd": cmdKey, "command": cmdKey, "⌘": cmdKey]
        for part in parts {
            if let m = carbon[part] { mods |= UInt32(m); continue }
            let name = Self.keyAliases[part] ?? part
            guard key == nil, let k = Self.keyNames.first(where: { $0.name == name }) else { return nil }
            key = k
        }
        guard let key, mods != 0 || Self.isFunctionKey(UInt16(key.code)) else { return nil }
        self.init(keyCode: UInt32(key.code), modifiers: mods, key: key.label)
    }
}
