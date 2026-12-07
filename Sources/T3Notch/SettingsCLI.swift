import AppKit

/// `t3notch`: the command line for agents. It reads and changes the settings of the copy of
/// T3 Notch whose binary runs it, and the running app takes a change at once.
///
/// `~/.local/bin/t3notch` is a small script that `--install-cli` (or the button in Settings →
/// General) writes: it runs this copy's binary with `T3NOTCH_CLI` set. The binary is the
/// app's own, so the settings and the Keychain entry are that copy's. Output is TOON on stdout
/// (`--json` for JSON); exit 0 on success and no-ops, 1 when it could not be done, 2 for a wrong
/// command or value.
@MainActor
enum SettingsCLI {
    static let version = Updater.currentVersion

    /// Takes over when run as `t3notch`, or as `T3Notch settings …`.
    static func runIfAsked() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.first == "--install-cli" { exit(CLIInstall.runFromCommandLine(Array(args.dropFirst()))) }
        let asCLI = ProcessInfo.processInfo.environment["T3NOTCH_CLI"] != nil
        guard asCLI || args.first == "settings" || args.first == "route" else { return }
        exit(run(args))
    }

    @MainActor
    static func run(_ args: [String]) -> Int32 {
        if args.count == 1, ["-v", "-V", "--version"].contains(args[0]) { print(version); return 0 }
        // Routing reports read the private eval folder, so they work from the bare binary too.
        if args.first == "route" {
            var rest = args
            let json = take("--json", from: &rest)
            return RouteCLI.run(Array(rest.dropFirst()), json: json)
        }
        guard Bundle.main.bundleIdentifier != nil else {
            return fail(SettingError(message: "this binary is not inside T3 Notch.app, so it has no settings",
                                     help: "run the app's own binary: \"<app>/Contents/MacOS/T3Notch\" settings, or t3notch"))
        }
        var rest = args
        let json = take("--json", from: &rest)
        guard let command = rest.first else { return home() }
        rest.removeFirst()
        switch command {
        case "settings": return settings(rest, json: json)
        case "route": return RouteCLI.run(rest, json: json)
        case "--help", "-h", "help": print(topHelp); return 0
        default:
            return fail(SettingError(message: "unknown command \(command)",
                                     help: "commands: settings, route. Run `t3notch settings --help` or `t3notch route --help`"))
        }
    }

    // MARK: Commands

    @MainActor
    private static func home() -> Int32 {
        let all = SettingsTable.all
        print("bin: \(tilde(binPath))")
        print("description: Read and change T3 Notch settings; the running app takes a change at once")
        print("app: \(appLine)")
        print("settings: \(all.count), \(all.filter { !$0.isDefault && $0.kind != .secret }.count) changed from default")
        print("help[3]:")
        print("  Run `t3notch settings` to list every setting with its value")
        print("  Run `t3notch settings get <key>` for one setting and its valid values")
        print("  Run `t3notch settings set <key> <value>` to change one")
        return 0
    }

    @MainActor
    private static func settings(_ args: [String], json: Bool) -> Int32 {
        var rest = args
        guard let sub = rest.first else { return list(json: json) }
        rest.removeFirst()
        if sub == "--help" || sub == "-h" { print(settingsHelp); return 0 }
        if rest.contains("--help") || rest.contains("-h") { print(help(for: sub)); return 0 }
        switch sub {
        case "list":
            guard rest.isEmpty else { return unknown(rest[0], "list") }
            return list(json: json)
        case "get":
            if let flag = rest.first(where: { $0.hasPrefix("-") }) { return unknown(flag, "get") }
            guard rest.count == 1 else { return usage("get takes one key", "t3notch settings get <key>") }
            return get(rest[0], json: json)
        case "set": return set(rest)
        case "reset":
            if let flag = rest.first(where: { $0.hasPrefix("-") }) { return unknown(flag, "reset") }
            guard rest.count == 1 else { return usage("reset takes one key", "t3notch settings reset <key>") }
            return reset(rest[0])
        default:
            return fail(SettingError(message: "unknown subcommand \(sub) for settings",
                                     help: "subcommands: list, get, set, reset. Run `t3notch settings --help`"))
        }
    }

    @MainActor
    private static func list(json: Bool) -> Int32 {
        let all = SettingsTable.all
        if json {
            printJSON(all.map(object))
            return 0
        }
        print("app: \(appLine)")
        print("settings[\(all.count)]{key,value,default,type,meaning}:")
        for s in all {
            print("  " + [s.key, preview(s), s.kind == .secret ? "none" : s.defaultValue, s.kind.rawValue, s.meaning]
                .map(toon).joined(separator: ","))
        }
        print("help[2]:")
        print("  Run `t3notch settings get <key>` for valid values")
        print("  Run `t3notch settings set <key> <value>` or `t3notch settings reset <key>`")
        return 0
    }

    @MainActor
    private static func get(_ key: String, json: Bool) -> Int32 {
        guard let s = spec(key) else { return unknownKey(key) }
        if json { printJSON(object(s)); return 0 }
        print("setting:")
        print("  key: \(s.key)")
        print("  value: \(toon(s.get()))")
        if s.kind != .secret { print("  default: \(toon(s.defaultValue))") }
        print("  type: \(s.kind.rawValue)")
        print("  valid: \(toon(s.valid))")
        print("  meaning: \(toon(s.meaning))")
        print("  tab: \(s.tab.title)")
        return 0
    }

    @MainActor
    private static func set(_ args: [String]) -> Int32 {
        var rest = args
        let file = value("--file", from: &rest)
        guard let key = rest.first else { return usage("set needs a key and a value", "t3notch settings set <key> <value>") }
        rest.removeFirst()
        if let flag = rest.first(where: { $0.hasPrefix("--") && $0 != "--" }) { return unknown(flag, "set") }
        guard let s = spec(key) else { return unknownKey(key) }
        var newValue: String
        if s.kind == .secret {
            // A key on the command line stays in the shell's history: stdin only.
            guard rest.isEmpty || rest == ["-"], file == nil else {
                return fail(SettingError(message: "\(key) is read from stdin only, never from an argument",
                                         help: "printf %s \"$KEY\" | t3notch settings set \(key)"))
            }
            guard isatty(STDIN_FILENO) == 0 else {
                return fail(SettingError(message: "\(key) needs the key on stdin", help: "printf %s \"$KEY\" | t3notch settings set \(key)"))
            }
            newValue = readStdin().trimmingCharacters(in: .whitespacesAndNewlines)
            guard !newValue.isEmpty else {
                return fail(SettingError(message: "nothing on stdin", help: "to delete the key: t3notch settings reset \(key)"))
            }
        } else if let file {
            guard rest.isEmpty else { return usage("give the value or --file, not both", "t3notch settings set \(key) --file <path>") }
            guard s.kind == .multiline else { return usage("--file is only for multi-line settings", "t3notch settings set \(key) <value>") }
            guard let text = try? String(contentsOfFile: file, encoding: .utf8) else {
                return fail(SettingError(message: "cannot read \(file)", code: 1))
            }
            newValue = text
        } else if rest == ["-"] {
            newValue = readStdin()
        } else {
            guard rest.count == 1 else {
                return usage(rest.isEmpty ? "set \(key) needs a value" : "set takes one value; quote a value with spaces",
                             "t3notch settings set \(key) <value>   (valid: \(s.valid))")
            }
            newValue = rest[0]
        }
        if s.kind == .multiline { newValue = newValue.trimmingCharacters(in: .whitespacesAndNewlines) }
        let before = s.get()
        if s.kind != .secret, before == canonical(s, newValue) {
            print("setting: \(key) is already \(toon(preview(s))) (no-op)")
            return 0
        }
        do throws(SettingError) { try s.set(newValue) } catch { return fail(error) }
        return applied(s, before: before)
    }

    @MainActor
    private static func reset(_ key: String) -> Int32 {
        guard let s = spec(key) else { return unknownKey(key) }
        let before = s.get()
        if s.kind == .secret {
            guard before == "saved" else { print("setting: \(key) is already none (no-op)"); return 0 }
            do throws(SettingError) { try s.set("") } catch { return fail(error) }
            return applied(s, before: before)
        }
        guard before != s.defaultValue else { print("setting: \(key) is already the default (no-op)"); return 0 }
        do throws(SettingError) { try s.set(s.defaultValue) } catch { return fail(error) }
        return applied(s, before: before)
    }

    /// Tells the running app, and reports. A shortcut in any app shows whether macOS let the
    /// app have it only after the app tried: the app puts the old one back if not.
    @MainActor
    private static func applied(_ s: SettingSpec, before: String) -> Int32 {
        CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication)
        let running = appIsRunning
        if running { SettingsSync.post(key: s.key) }
        if running, ["showIslandKey", "toggleDotKey"].contains(s.key) {
            Thread.sleep(forTimeInterval: 0.6)
            CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication)
            if s.get() == before {
                return fail(SettingError(message: "macOS or another app already uses that shortcut, so \(s.key) stays \(before)",
                                         help: "pick another: t3notch settings set \(s.key) <shortcut>", code: 1))
            }
        }
        print("setting: \(s.key) = \(toon(preview(s)))")
        print("applied: \(running ? "now, in the running app" : "at next launch (the app is not running)")")
        return 0
    }

    // MARK: Help

    static let topHelp = """
        usage: t3notch [settings] [--json] [-v]
        Read and change T3 Notch settings. Without a command it shows this copy and how many settings changed.
        commands:
          settings   list, get, set and reset settings (t3notch settings --help)
        flags:
          --json     JSON in place of TOON, for list and get
          -v         the version
        """

    static let settingsHelp = """
        usage: t3notch settings [list|get|set|reset] [--json]
          t3notch settings                       every setting: key, value, default, type, meaning
          t3notch settings get <key>             one setting, with its valid values
          t3notch settings set <key> <value>     change it; the running app takes it at once
          t3notch settings set <key> -           the value from stdin (multi-line text, the API key)
          t3notch settings set <key> --file <p>  the value from a file (multi-line text)
          t3notch settings reset <key>           back to the default (routeKey: deletes the key)
        values: true/false; shortcuts as cmd+k or opt+shift+space (none unbinds an optional one);
          selectHoldKeys as ctrl+opt
        examples:
          t3notch settings set selectSends true
          t3notch settings set showChatsKey cmd+j
          t3notch settings set routeRules --file rules.txt
          printf %s "$KEY" | t3notch settings set routeKey
        """

    static func help(for sub: String) -> String {
        switch sub {
        case "get": return "usage: t3notch settings get <key> [--json]\nexample: t3notch settings get selectSends"
        case "set": return """
            usage: t3notch settings set <key> <value> | set <key> - | set <key> --file <path>
            Checks the value as the settings window does and tells the running app. Exit 2 on a bad value, with the valid ones.
            examples:
              t3notch settings set enterSteers false
              t3notch settings set openInT3Key none
              printf %s "$KEY" | t3notch settings set routeKey
            """
        case "reset": return "usage: t3notch settings reset <key>\nexample: t3notch settings reset showIslandKey"
        case "list": return "usage: t3notch settings [list] [--json]"
        default: return settingsHelp
        }
    }

    // MARK: Parts

    private static var binPath: String {
        ProcessInfo.processInfo.environment["T3NOTCH_CLI"].flatMap { $0.isEmpty || $0 == "1" ? nil : $0 }
            ?? CommandLine.arguments[0]
    }

    @MainActor
    private static var appIsRunning: Bool {
        guard let id = Bundle.main.bundleIdentifier else { return false }
        let me = ProcessInfo.processInfo.processIdentifier
        return NSRunningApplication.runningApplications(withBundleIdentifier: id).contains { $0.processIdentifier != me }
    }

    @MainActor
    private static var appLine: String {
        let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "T3 Notch"
        return "\(name) (\(Bundle.main.bundleIdentifier ?? "?")) at \(tilde(Bundle.main.bundlePath)), "
            + (appIsRunning ? "running" : "not running")
    }

    private static func spec(_ key: String) -> SettingSpec? { SettingsTable.spec(key) }

    /// The value as `get` would show it after the set, for the no-op check.
    private static func canonical(_ s: SettingSpec, _ v: String) -> String {
        switch s.kind {
        case .bool: return (try? SettingsTable.bool(v, s.key)).map(SettingsTable.text) ?? v
        case .shortcut: return v.lowercased() == "none" ? "none" : KeyBinding(text: v)?.text ?? v
        case .modifiers: return (try? SettingsTable.modifiers(v)).map(SettingsTable.modifiersText) ?? v
        case .text, .url: return v.trimmingCharacters(in: .whitespacesAndNewlines)
        default: return v
        }
    }

    /// The value for a list row: multi-line text in one line, at most 60 characters.
    private static func preview(_ s: SettingSpec) -> String {
        let v = s.get()
        guard s.kind == .multiline else { return v }
        let line = v.split(whereSeparator: \.isNewline).joined(separator: " ")
        return line.count <= 60 ? line : String(line.prefix(60)) + "… (\(v.count) chars, get shows all)"
    }

    private static func object(_ s: SettingSpec) -> [String: Any] {
        var o: [String: Any] = ["key": s.key, "value": s.get(), "type": s.kind.rawValue, "meaning": s.meaning,
                                "valid": s.valid, "tab": s.tab.rawValue]
        if s.kind != .secret { o["default"] = s.defaultValue }
        return o
    }

    private static func printJSON(_ value: Any) {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return }
        print(text)
    }

    /// A TOON value: quoted when it holds a delimiter, a quote or a line break, or is empty.
    nonisolated static func toon(_ s: String) -> String {
        let special = CharacterSet(charactersIn: ",:\"\\[]{}#\n\r\t")
        let needs = s.isEmpty || s.rangeOfCharacter(from: special) != nil || s.first == " " || s.last == " " || s.hasPrefix("-")
        guard needs else { return s }
        let escaped = s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n").replacingOccurrences(of: "\r", with: "\\r").replacingOccurrences(of: "\t", with: "\\t")
        return "\"\(escaped)\""
    }

    nonisolated static func tilde(_ path: String) -> String {
        let home = NSHomeDirectory()
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }

    private static func readStdin() -> String {
        String(data: FileHandle.standardInput.readDataToEndOfFile(), encoding: .utf8) ?? ""
    }

    private static func take(_ flag: String, from args: inout [String]) -> Bool {
        guard let i = args.firstIndex(of: flag) else { return false }
        args.remove(at: i)
        return true
    }

    private static func value(_ flag: String, from args: inout [String]) -> String? {
        guard let i = args.firstIndex(of: flag), args.indices.contains(i + 1) else { return nil }
        let v = args[i + 1]
        args.removeSubrange(i...(i + 1))
        return v
    }

    private static func unknownKey(_ key: String) -> Int32 {
        fail(SettingError(message: "unknown setting \(key)",
                          help: "valid keys: " + SettingsTable.all.map(\.key).joined(separator: ", ")))
    }

    private static func unknown(_ flag: String, _ sub: String) -> Int32 {
        let flags = switch sub {
        case "set": "--file <path>, --help"
        case "reset": "--help"
        default: "--json, --help"
        }
        return fail(SettingError(message: "unknown flag \(flag) for `settings \(sub)`", help: "valid flags: \(flags)"))
    }

    private static func usage(_ message: String, _ help: String) -> Int32 {
        fail(SettingError(message: message, help: help))
    }

    private static func fail(_ e: SettingError) -> Int32 {
        print("error: \(e.message)")
        if let help = e.help { print("help: \(help)") }
        return e.code
    }
}

/// Tells the running copy that a setting changed outside it, by a distributed notification
/// named for its bundle id, so the dev copy and the release never hear each other.
enum SettingsSync {
    static var name: Notification.Name {
        Notification.Name((Bundle.main.bundleIdentifier ?? "dev.t3notch.app") + ".settingsChanged")
    }

    static func post(key: String) {
        DistributedNotificationCenter.default().postNotificationName(name, object: key, userInfo: nil, deliverImmediately: true)
    }

    /// Calls `onChange` with the key on the main thread, after reading the settings again.
    static func observe(_ onChange: @escaping @MainActor (String) -> Void) -> NSObjectProtocol {
        DistributedNotificationCenter.default().addObserver(forName: name, object: nil, queue: .main) { note in
            let key = note.object as? String ?? ""
            CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication)
            MainActor.assumeIsolated { onChange(key) }
        }
    }
}

/// Puts `t3notch` on the PATH: a script in `~/.local/bin` that runs this copy's binary. No sudo.
enum CLIInstall {
    static var directory: URL { URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".local/bin") }
    static var target: URL { directory.appendingPathComponent("t3notch") }

    /// The script for this copy.
    static var script: String {
        let binary = Bundle.main.executablePath ?? CommandLine.arguments[0]
        let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "T3 Notch"
        let quoted = "'" + binary.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return """
            #!/bin/sh
            # t3notch: the T3 Notch command line, for \(name). Written by T3 Notch; install again to point it at another copy.
            T3NOTCH_CLI="$0" exec \(quoted) "$@"

            """
    }

    enum State: Equatable { case missing, thisCopy, otherCopy }

    static var state: State {
        guard let text = try? String(contentsOf: target, encoding: .utf8) else { return .missing }
        return text == script ? .thisCopy : .otherCopy
    }

    /// Writes the script. Nil on success, else what went wrong.
    @discardableResult
    static func install() -> String? {
        guard Bundle.main.bundleIdentifier != nil else { return "this binary is not inside T3 Notch.app" }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try script.write(to: target, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
            return nil
        } catch {
            return "cannot write \(SettingsCLI.tilde(target.path))"
        }
    }

    static var onPath: Bool {
        (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").contains { $0 == directory.path || $0 == "~/.local/bin" }
    }

    /// `T3Notch --install-cli`.
    static func runFromCommandLine(_ args: [String]) -> Int32 {
        if let extra = args.first {
            print("error: unknown argument \(extra) for --install-cli")
            print("help: \"<app>/Contents/MacOS/T3Notch\" --install-cli")
            return 2
        }
        if state == .thisCopy {
            print("installed: \(SettingsCLI.tilde(target.path)) already runs this copy (no-op)")
        } else if let problem = install() {
            print("error: \(problem)")
            return 1
        } else {
            print("installed: \(SettingsCLI.tilde(target.path))")
        }
        print("runs: \(SettingsCLI.tilde(Bundle.main.executablePath ?? ""))")
        if !onPath { print("path: ~/.local/bin is not on PATH; add it, or run \(SettingsCLI.tilde(target.path)) by its path") }
        print("help[1]:")
        print("  Run `t3notch settings` to list the settings")
        return 0
    }
}
