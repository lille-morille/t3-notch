import Foundation

/// Which chat works on which app: a small index per chat of the apps and pages its agent ran,
/// built, opened or named (its "footprint"), matched against a selection at the pick.
///
/// A footprint keeps marks: addresses (`host:port`) and domains, bundle ids, app names, URL
/// schemes, simulator or device names, short strings its changes put on screen, and its
/// project's, folder's, branch's and repository's names. Each mark counts its `uses` (in a
/// command or a tool call the agent ran, or a server it started: it runs or builds that app) and
/// its `mentions` (in a message: it only talks about it). A mention never makes a strong match:
/// a chat that only names an app must not win over the chat that builds it.
///
/// The caller builds a footprint from a chat's messages and turn items (`RouteFootprints.refresh`,
/// on a change of the chat, in the background) or from T3's database (the eval). The match at
/// the pick is local and takes no wait (`RouteFootprints.match`).
public struct RouteFootprint: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case address, domain, bundle, app, scheme, device, string, name
    }

    public struct Mark: Codable, Sendable, Equatable {
        public var kind: Kind
        /// Lowercased.
        public var value: String
        public var uses: Int
        public var mentions: Int
        /// The latest use or mention, in seconds since 1970.
        public var last: Double
        public init(kind: Kind, value: String, uses: Int, mentions: Int, last: Double) {
            self.kind = kind; self.value = value; self.uses = uses; self.mentions = mentions; self.last = last
        }
    }

    /// The chat's last activity when the footprint was built: a later activity builds it again.
    public var stamp: Double
    public var marks: [Mark]
    public init(stamp: Double = 0, marks: [Mark] = []) { self.stamp = stamp; self.marks = marks }

    /// The most marks kept of each kind, newest first (strings: `maxStrings`).
    public static let maxMarks = 40
    public static let maxStrings = 150

    // MARK: - Building

    /// One text of a chat, with where it came from.
    public struct Source: Sendable {
        public enum Role: String, Sendable {
            /// A shell command the agent ran (T3 sends no output with it).
            case command
            /// A tool call's input (a browser opened at a page, a simulator app launched).
            case tool
            /// A file the agent changed: the new text.
            case change
            /// A message of the user or the agent.
            case message
        }
        public var role: Role
        public var text: String
        /// Seconds since 1970.
        public var at: Double
        public init(role: Role, text: String, at: Double) { self.role = role; self.text = text; self.at = at }
    }

    /// One mark found in one text.
    public struct Found: Sendable, Equatable {
        public var kind: Kind
        public var value: String
        public var use: Bool
        public init(kind: Kind, value: String, use: Bool) { self.kind = kind; self.value = value; self.use = use }
    }

    /// The marks in one text. The eval keeps these with their times, so a case sees only what
    /// came before it.
    public static func find(in s: Source) -> [Found] {
        var out: [Found] = []
        func add(_ kind: Kind, _ value: String, use: Bool) {
            let v = value.trimmingCharacters(in: .whitespacesAndNewlines.union(.init(charactersIn: "\"'`"))).lowercased()
            guard v.count >= 2, v.count <= 80, !out.contains(Found(kind: kind, value: v, use: use)) else { return }
            out.append(Found(kind: kind, value: v, use: use))
        }
        let text = s.role == .change || s.role == .message ? String(s.text.prefix(maxScan)) : s.text
        switch s.role {
        case .command, .tool:
            for a in addresses(in: text) { add(.address, a, use: true) }
            for d in domains(in: text) { add(.domain, d, use: true) }
            for (kind, v) in appMarks(in: text) { add(kind, v, use: true) }
            // A server started on a port it is given (`PORT=5174 pnpm dev`, `vite --port 5174`).
            if s.role == .command, startsServer(text) {
                for p in groups(portSetting, in: text) { add(.address, "localhost:\(p)", use: true) }
            }
        case .change:
            for (kind, v) in configMarks(in: text) { add(kind, v, use: true) }
            for v in screenStrings(in: text) { add(.string, v, use: true) }
        case .message:
            for a in addresses(in: text) { add(.address, a, use: false) }
            for d in domains(in: text) { add(.domain, d, use: false) }
        }
        return out
    }

    /// The footprint from marks found (with their times) and the chat's names (project title,
    /// folders, branch, repository): names count as one use each.
    public static func make(_ found: [(Found, Double)], names: [String], stamp: Double) -> RouteFootprint {
        var by: [String: Mark] = [:]
        for (f, at) in found {
            let k = f.kind.rawValue + "\u{1}" + f.value
            var m = by[k] ?? Mark(kind: f.kind, value: f.value, uses: 0, mentions: 0, last: 0)
            if f.use { m.uses += 1 } else { m.mentions += 1 }
            m.last = max(m.last, at)
            by[k] = m
        }
        for n in names {
            let v = n.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard v.count >= 4, !genericNames.contains(v) else { continue }
            let k = Kind.name.rawValue + "\u{1}" + v
            by[k] = by[k] ?? Mark(kind: .name, value: v, uses: 1, mentions: 0, last: stamp)
        }
        var marks: [Mark] = []
        for kind in Kind.allCases {
            let list = by.values.filter { $0.kind == kind }.sorted { ($0.last, $0.value) > ($1.last, $1.value) }
            marks += list.prefix(kind == .string ? maxStrings : maxMarks)
        }
        return RouteFootprint(stamp: stamp, marks: marks)
    }

    /// The names of a chat that count as weak evidence: the project's title, the folder names of
    /// its workspace and worktree, a branch other than the main one, and its pull requests'
    /// repository names.
    public static func names(project: String?, folders: [String?], branch: String?, repositories: [String] = []) -> [String] {
        var out: [String] = []
        func add(_ s: String?) {
            guard let s = s?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty, !out.contains(s) else { return }
            out.append(s)
        }
        add(project)
        for f in folders { add(f.map { ($0 as NSString).lastPathComponent }) }
        if let b = branch, !["main", "master", "develop", "dev"].contains(b) { add(b.split(separator: "/").last.map(String.init)) }
        for r in repositories { add(r.split(separator: "/").last.map(String.init)) }
        return out
    }

    // MARK: - Patterns

    /// Long changes and messages are read up to here.
    static let maxScan = 20_000

    static func rx(_ p: String, _ o: NSRegularExpression.Options = [.caseInsensitive]) -> NSRegularExpression {
        try! NSRegularExpression(pattern: p, options: o)
    }

    static func matches(_ re: NSRegularExpression, in text: String) -> [String] {
        re.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { Range($0.range, in: text).map { String(text[$0]) } }
    }

    static func groups(_ re: NSRegularExpression, in text: String, _ n: Int = 1) -> [String] {
        re.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { m in
            (1...n).lazy.compactMap { i in Range(m.range(at: i), in: text).map { String(text[$0]) } }.first
        }
    }

    static func firstGroup(_ re: NSRegularExpression, in text: String) -> String? { groups(re, in: text).first }

    /// `host:port` addresses (as `RouteMessages.addresses`).
    static func addresses(in text: String) -> [String] { RouteMessages.addresses(in: text) }

    /// Dotted hosts of `http(s)` links with no port: a deployed app or a preview. Hosts every
    /// chat names (code hosts, docs, package registries, model providers) do not count.
    static func domains(in text: String) -> [String] {
        groups(link, in: text).compactMap { h in
            let host = h.lowercased()
            guard host.contains("."), !host.contains(":"), !commonHost(host) else { return nil }
            return host
        }
    }

    static func commonHost(_ host: String) -> Bool {
        let parts = host.split(separator: ".")
        let base = parts.suffix(2).joined(separator: ".")
        return commonDomains.contains(base) || commonDomains.contains(host) || host.hasPrefix("docs.") || host.hasPrefix("api.")
    }

    static let commonDomains: Set<String> = [
        "github.com", "githubusercontent.com", "gitlab.com", "google.com", "googleapis.com", "apple.com", "npmjs.com",
        "npmjs.org", "openai.com", "anthropic.com", "claude.ai", "openrouter.ai", "vercel.com", "cloudflare.com",
        "stackoverflow.com", "wikipedia.org", "mozilla.org", "jsdelivr.net", "unpkg.com", "cdnjs.cloudflare.com",
        "example.com", "example.org", "w3.org", "schema.org", "youtube.com", "x.com", "twitter.com", "linear.app",
        "figma.com", "tailwindcss.com", "react.dev", "swift.org", "python.org", "pypi.org", "nodejs.org",
        "shields.io", "gstatic.com", "microsoft.com", "ratstack.sh", "t3.chat", "ts.net",
    ]

    static let link = rx(#"\bhttps?://([a-z0-9.-]+\.[a-z]{2,})(?![a-z0-9.:-])"#)

    /// App names, bundle ids, schemes and device names in a command or a tool call: an app the
    /// agent opened, built, launched or installed.
    static func appMarks(in text: String) -> [(Kind, String)] {
        var out: [(Kind, String)] = []
        for v in groups(openApp, in: text, 2) { out.append((.app, v)) }
        for v in groups(builtApp, in: text) { out.append((.app, v)) }
        for v in groups(scheme, in: text, 2) { out.append((.app, v)) }
        for v in groups(tellApp, in: text) { out.append((.app, v)) }
        for v in groups(bundleArg, in: text) where looksLikeBundle(v) { out.append((.bundle, v)) }
        for v in groups(simDevice, in: text, 2) { out.append((.device, v)) }
        for v in groups(customScheme, in: text) where !ordinarySchemes.contains(v.lowercased()) { out.append((.scheme, v)) }
        return out.filter { !($0.0 == .app && genericApps.contains($0.1.lowercased())) }
    }

    /// Bundle ids, app names, ports and schemes a changed file sets: the app it builds.
    static func configMarks(in text: String) -> [(Kind, String)] {
        var out: [(Kind, String)] = []
        for v in groups(bundleSetting, in: text) where looksLikeBundle(v) { out.append((.bundle, v)) }
        for v in groups(appNameSetting, in: text) { out.append((.app, v)) }
        for p in groups(portSetting, in: text) { out.append((.address, "localhost:\(p)")) }
        for v in groups(schemeSetting, in: text) where !ordinarySchemes.contains(v.lowercased()) { out.append((.scheme, v)) }
        return out.filter { !($0.0 == .app && genericApps.contains($0.1.lowercased())) }
    }

    static func looksLikeBundle(_ v: String) -> Bool {
        let parts = v.split(separator: ".")
        guard parts.count >= 3, !v.contains("$("), let ext = parts.last.map(String.init) else { return false }
        return !RouteMessages.fileExtensions.contains(ext.lowercased()) && v.first?.isLetter == true
    }

    static let openApp = rx(#"\bopen\s+(?:-\w\s+)*-a\s+(?:"([^"]{2,60})"|([A-Za-z][\w.-]{1,60}))"#)
    static let builtApp = rx(#"/([A-Za-z][\w .-]{1,60}?)\.app\b"#)
    static let scheme = rx(#"\bxcodebuild\b[^\n]*?\s-scheme\s+(?:"([^"]{2,60})"|([A-Za-z][\w.-]{1,60}))"#)
    static let tellApp = rx(#"tell application\s+\\?"([^"\\]{2,60})\\?""#)
    static let bundleArg = rx(#"(?:simctl\s+(?:launch|install|terminate|uninstall|get_app_container)\s+(?:--?\w+\s+)*\S+\s+|open\s+-b\s+|--bundle-id[ =]|-bundle-id\s+|bundleId["']?\s*[:=]\s*["']?)([A-Za-z][\w-]*(?:\.[\w-]+){2,})"#)
    static let simDevice = rx(#"(?:platform=iOS Simulator,(?:[^'"\n]*?,)?name=([^,'"\n]{3,40})|simctl\s+boot\s+"([^"]{3,40})")"#)
    static let customScheme = rx(#"(?<![\w.+-])([a-z][a-z0-9+.-]{2,30})://"#)
    static let ordinarySchemes: Set<String> = [
        "http", "https", "file", "ws", "wss", "git", "ssh", "mailto", "data", "about", "chrome", "blob", "ftp",
        "t3-context", "postgres", "postgresql", "mysql", "redis", "mongodb", "sqlite", "s3", "gs", "op", "tel",
        "javascript", "app", "webcal", "x-apple", "vscode", "cursor", "raycast", "obsidian", "slack", "zoommtg",
    ]
    static let bundleSetting = rx(#"(?:PRODUCT_BUNDLE_IDENTIFIER|bundleIdentifier|CFBundleIdentifier\W+string|appId|applicationId)["']?\s*[:=>]\s*["']?([A-Za-z][\w-]*(?:\.[\w-]+){2,})"#)
    static let appNameSetting = rx(#"(?:PRODUCT_NAME|CFBundleDisplayName\W+string|CFBundleName\W+string|productName)["']?\s*[:=>]\s*["']?([A-Za-z][\w .-]{1,40}?)["'<;\n]"#)
    static let portSetting = rx(#"(?:\bport["']?\s*[:=]\s*|--port[ =]|\bPORT=|\s-p\s)(\d{4,5})(?!\d)"#)
    static let schemeSetting = rx(#"CFBundleURLSchemes(?:\W+key)?\W+(?:array\W+)?(?:string>|["'])([a-z][a-z0-9+.-]{2,30})["'<]"#)
    /// A command that starts a dev server: a port it names (`PORT=5174`, `--port 5174`) is its
    /// server's.
    public static func startsServer(_ command: String) -> Bool {
        firstMatch(startsServerRx, in: command)
    }
    static func firstMatch(_ re: NSRegularExpression, in text: String) -> Bool {
        re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
    /// At a command's start (a line, or after `&&` or `;`), with env settings and a runner
    /// before it: `pnpm dev`, `npm run start`, `bunx vite`, `next dev`, `python3 -m http.server`.
    static let startsServerRx = rx(#"(?:^|&&|;)\s*(?:\w+=\S*\s+)*(?:(?:npx|bunx|pnpx)\s+|(?:pnpm|npm|yarn|bun|vp)\s+(?:run\s+)?(?:-\S+\s+)*)?(?:dev|serve|start|preview|vite|(?:next|astro|wrangler|vinxi|nuxt|remix)\s+(?:dev|start|preview)|expo\s+start|python3?\s+-m\s+http\.server|uvicorn|rails\s+s(?:erver)?)(?=\s|$|&|;)"#, [.caseInsensitive, .anchorsMatchLines])

    /// Apps that show every chat's work: browsers, editors, terminals and the simulator.
    static let genericApps: Set<String> = [
        "safari", "google chrome", "chrome", "arc", "brave browser", "firefox", "ardia", "orion", "dia", "zen",
        "simulator", "xcode", "terminal", "iterm", "iterm2", "ghostty", "warp", "finder", "preview", "code",
        "visual studio code", "cursor", "zed", "t3 code", "t3 code (nightly)", "t3 notch", "t3 notch dev",
        "iphone mirroring", "system settings", "activity monitor", "console", "textedit", "notes", "debug",
        "release", "build", "products", "app", "main",
    ]
    static let genericNames: Set<String> = ["home", "main", "master", "test", "tests", "demo", "app", "apps", "web", "site", "work"]

    /// Short UI strings a change puts on screen: JSX text and quoted strings of 6 to 48 characters
    /// with a space, no code. As shown, lowercased.
    static func screenStrings(in text: String) -> [String] {
        var out: [String] = []
        for v in groups(jsxText, in: text) + groups(quoted, in: text, 2) {
            let s = v.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard s.count >= 6, s.count <= 48, s.contains(" "), s.contains(where: \.isLetter),
                  s.rangeOfCharacter(from: codeChars) == nil, !out.contains(s) else { continue }
            out.append(s)
        }
        return out
    }

    static let codeChars = CharacterSet(charactersIn: "{}()[]<>=;/\\_$#@|`*+^~")
    static let jsxText = rx(#">\s*([A-Za-z][^<>{}\n]{4,60}?)\s*<"#)
    static let quoted = rx(#""([^"\n]{6,48})"|'([^'\n]{6,48})'"#)
}

// MARK: - The index and the match

/// What matched one chat at a pick.
public struct FootprintHit: Codable, Sendable, Equatable {
    public enum Level: Int, Codable, Sendable, Comparable {
        case weak = 1, medium = 2, strong = 3
        public static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }
    }
    public var level: Level
    /// `address` (the page's server: host and port), `app` (the app in front: name, bundle id or
    /// scheme), `named` (strings on the screen its changes added), `site` (the page's site, with
    /// no port), `project` (a name).
    public var reason: String
    /// The latest use of what matched, in seconds since 1970.
    public var last: Double
    public init(level: Level, reason: String, last: Double) { self.level = level; self.reason = reason; self.last = last }
}

/// The footprints of the chats, by chat key: kept on disk by the caller (mode 600), built on a
/// change of a chat in the background, never at a pick or a key.
public enum RouteFootprints {
    /// Uses older than this do not count; mentions count for `mentionWindow`, as the message
    /// signals (`RouteSignals.messageWindow`).
    public static let useWindow: TimeInterval = 14 * 24 * 3600
    public static let mentionWindow: TimeInterval = 48 * 3600
    /// A string on more chats than this says nothing about one of them.
    static let maxChatsPerString = 2

    /// The selection against each chat's footprint (the candidates'). `bundle`: the app in
    /// front's bundle id; `scheme`: the page's URL scheme when it is not http(s). Local: no wait.
    public static func match(_ s: RouteSelection, bundle: String? = nil, scheme: String? = nil,
                             footprints: [String: RouteFootprint], now: Date) -> [String: FootprintHit] {
        let t = now.timeIntervalSince1970
        let host = s.host?.lowercased()
        let app = s.appName?.lowercased()
        let bundleID = bundle?.lowercased()
        let urlScheme = scheme?.lowercased()
        let screen = " " + [s.windowTitle, s.element, s.screenText].compactMap { $0 }.joined(separator: " \u{1} ")
            .lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ") + " "
        let place = " " + words([s.appName, s.windowTitle, host.map { String($0.split(separator: ":").first ?? "") }, s.path]
            .compactMap { $0 }.joined(separator: " ")) + " "
        // Cheap tests first: a string must start with a word on the screen, an address must end in the port.
        let screenWords = Set(screen.split(separator: " ").map(String.init))
        let portSuffix = host.flatMap { RouteSignals.port(of: $0) }.map { ":" + $0 }
        // How many chats name each string they changed.
        var spread: [String: Int] = [:]
        for f in footprints.values {
            for m in f.marks where m.kind == .string && t - m.last <= useWindow { spread[m.value, default: 0] += 1 }
        }
        var out: [String: FootprintHit] = [:]
        for (key, f) in footprints {
            var best: FootprintHit?
            func take(_ level: FootprintHit.Level, _ reason: String, _ last: Double) {
                if best == nil || level > best!.level || (level == best!.level && last > best!.last) {
                    best = FootprintHit(level: level, reason: reason, last: last)
                }
            }
            var strings: [RouteFootprint.Mark] = []
            for m in f.marks {
                let used = m.uses > 0 && t - m.last <= useWindow
                let said = m.mentions > 0 && t - m.last <= mentionWindow
                guard used || said else { continue }
                switch m.kind {
                case .address:
                    if let host, let portSuffix, m.value.hasSuffix(portSuffix), RouteSignals.sameAddress(host, m.value) {
                        take(used ? .strong : .medium, "address", m.last)
                    }
                case .domain:
                    // A site with no port: agents open public sites for many reasons, so it is
                    // weak (in the eval, a chat that once opened a site was wrong for it).
                    if used, let host, host == m.value { take(.weak, "site", m.last) }
                case .bundle:
                    if used, let bundleID, bundleID == m.value { take(.strong, "app", m.last) }
                case .app:
                    if used, let app, app == m.value, !RouteFootprint.genericApps.contains(app) { take(.strong, "app", m.last) }
                case .scheme:
                    if used, let urlScheme, urlScheme == m.value { take(.strong, "app", m.last) }
                case .device:
                    if used, app == "simulator", screen.contains(" " + m.value + " ") { take(.weak, "app", m.last) }
                case .string:
                    if used, let first = m.value.split(separator: " ").first, screenWords.contains(String(first)),
                       (spread[m.value] ?? 0) <= maxChatsPerString, screen.range(of: m.value, options: .literal) != nil { strings.append(m) }
                case .name:
                    if place.contains(" " + words(m.value) + " ") {
                        take(.weak, "project", m.last)
                    }
                }
            }
            if strings.count >= 2 || strings.contains(where: { $0.value.count >= 16 }) {
                take(.medium, "named", strings.map(\.last).max() ?? 0)
            }
            if let best { out[key] = best }
        }
        return out
    }

    /// Lowercased letters and digits, with one space for each run of other characters.
    static func words(_ s: String) -> String {
        var out = ""
        var gap = false
        for ch in s.lowercased() {
            if ch.isLetter || ch.isNumber { out.append(ch); gap = false } else if !gap { out.append(" "); gap = true }
        }
        return out
    }

    /// The chat the footprints point to before the model: the one chat with a strong match, or,
    /// with several, the one that used the app last (not sure: the model weighs the others).
    public static func guess(_ hits: [String: FootprintHit]) -> (key: String, sure: Bool, reason: String)? {
        let strong = hits.filter { $0.value.level == .strong }
        if strong.count == 1, let (k, h) = strong.first { return (k, true, h.reason) }
        if let (k, _) = strong.max(by: { ($0.value.last, $1.key) < ($1.value.last, $0.key) }) { return (k, false, "recent") }
        return nil
    }

    // MARK: - On disk

    public static func load(_ url: URL) -> [String: RouteFootprint] {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([String: RouteFootprint].self, from: $0) } ?? [:]
    }

    /// Mode 600: the marks name local servers, apps and strings of the user's work.
    public static func save(_ all: [String: RouteFootprint], to url: URL) {
        guard let data = try? JSONEncoder().encode(all) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmp = url.appendingPathExtension("tmp")
        FileManager.default.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600])
        _ = try? FileManager.default.replaceItemAt(url, withItemAt: tmp)
    }
}
