import Foundation

/// `T3DevContext v1` emitted by a dev-instrumented web page (`window.__T3_DEV_CONTEXT__` or
/// `<meta name="t3-dev-context">`) or native app. Data-only: never contains credentials or
/// prompt instructions.
struct DevContext: Sendable, Codable, Equatable {
    var v: Int = 1
    var repo: String?
    var worktree: String?
    var branch: String?
    var commit: String?
    var platform: String?
    var app: String?
    var bundleId: String?
    var devServerURL: String?
    var port: Int?
    var screen: String?
    var route: String?
    var userRole: String?
    var flags: [String: String]?
    var lastErrors: [String]?
    var redactedCount: Int?

    var normalizedRepoSlug: String? {
        guard let raw = repo?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let stripped = raw
            .replacingOccurrences(of: ".git", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let leaf = stripped.split(separator: "/").last.map(String.init) ?? stripped
        let lowered = leaf.lowercased()
        return lowered.isEmpty ? nil : lowered
    }

    var normalizedBranch: String? {
        guard let raw = branch?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        return raw.replacingOccurrences(of: "refs/heads/", with: "")
    }

    var normalizedWorktree: String? {
        guard let raw = worktree?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        return Self.normalizePath(raw)
    }

    var shortCommit: String? {
        guard let commit, !commit.isEmpty else { return nil }
        return String(commit.prefix(7))
    }

    static func normalizePath(_ path: String) -> String {
        var p = path.trimmingCharacters(in: .whitespacesAndNewlines)
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }

    /// Parses untrusted dictionary data from the browser extension (`sourceOf`) into a scrubbed,
    /// bounded `DevContext`.
    static func parse(_ raw: Any?) -> DevContext? {
        guard let d = raw as? [String: Any] else { return nil }
        let v = (d["v"] as? NSNumber)?.intValue ?? 1
        guard v == 1 else { return nil }

        func clean(_ key: String, max: Int) -> String? {
            guard let s = d[key] as? String else { return nil }
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty, !t.hasPrefix("$(") else { return nil }
            return redactSecretPatterns(String(t.prefix(max)))
        }

        let devServer = clean("devServerURL", max: 300) ?? clean("dev_server", max: 300)
        let port = (d["port"] as? NSNumber)?.intValue
            ?? devServer.flatMap { URL(string: $0)?.port }

        let stateDict = d["state"] as? [String: Any]
        func cleanState(_ key: String, max: Int) -> String? {
            let raw = (d[key] as? String) ?? (stateDict?[key] as? String)
            guard let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
            return redactSecretPatterns(String(s.prefix(max)))
        }

        var flagsOut: [String: String]?
        if let rawFlags = (d["flags"] as? [String: Any]) ?? (stateDict?["flags"] as? [String: Any]) {
            var kept: [String: String] = [:]
            for k in rawFlags.keys.sorted().prefix(8) {
                guard !isSensitiveIdentifier(k) else { continue }
                let val = String(describing: rawFlags[k] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !val.isEmpty else { continue }
                kept[String(k.prefix(40))] = redactSecretPatterns(String(val.prefix(80)))
            }
            if !kept.isEmpty { flagsOut = kept }
        }

        var errorsOut: [String]?
        if let rawErrors = (d["lastErrors"] as? [Any]) ?? (d["last_errors"] as? [Any]) ?? (stateDict?["lastErrors"] as? [Any]) {
            let cleaned = rawErrors.prefix(3).compactMap { item -> String? in
                let s = String(describing: item).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !s.isEmpty else { return nil }
                return redactSecretPatterns(String(s.prefix(120)))
            }
            if !cleaned.isEmpty { errorsOut = cleaned }
        }

        let ctx = DevContext(
            v: v,
            repo: clean("repo", max: 120),
            worktree: clean("worktree", max: 300),
            branch: clean("branch", max: 160),
            commit: clean("commit", max: 64),
            platform: clean("platform", max: 32) ?? "web",
            app: clean("app", max: 120),
            bundleId: clean("bundleId", max: 160) ?? clean("bundle_id", max: 160),
            devServerURL: devServer,
            port: port,
            screen: cleanState("screen", max: 120),
            route: cleanState("route", max: 200),
            userRole: cleanState("userRole", max: 60) ?? cleanState("user_role", max: 60),
            flags: flagsOut,
            lastErrors: errorsOut,
            redactedCount: (d["redactedCount"] as? NSNumber)?.intValue ?? (d["redacted_fields"] as? NSNumber)?.intValue
        )
        guard ctx.repo != nil || ctx.worktree != nil || ctx.branch != nil || ctx.port != nil || ctx.screen != nil else {
            return nil
        }
        return ctx
    }

    func compactJSON() -> JSON {
        var o: [String: JSON] = ["v": .number(Double(v))]
        if let platform { o["platform"] = .string(platform) }
        if let repo { o["repo"] = .string(repo) }
        if let branch = normalizedBranch { o["branch"] = .string(branch) }
        if let sha = shortCommit { o["commit"] = .string(sha) }
        if let wt = normalizedWorktree {
            let parts = wt.split(separator: "/").map(String.init)
            o["worktree"] = .string(parts.count <= 3 ? wt : parts.suffix(2).joined(separator: "/"))
        }
        if let devServerURL { o["dev_server"] = .string(devServerURL) }
        if let port { o["port"] = .number(Double(port)) }
        if let screen { o["screen"] = .string(screen) }
        if let route { o["route"] = .string(route) }
        if let userRole { o["user_role"] = .string(userRole) }
        if let flags, !flags.isEmpty { o["flags"] = .object(flags.mapValues { .string($0) }) }
        if let lastErrors, !lastErrors.isEmpty { o["last_errors"] = .array(lastErrors.map { .string($0) }) }
        if let redactedCount, redactedCount > 0 { o["redacted_fields"] = .number(Double(redactedCount)) }
        return .object(o)
    }

    private static let sensitiveSubstrings = [
        "password", "passwd", "secret", "token", "apikey", "api_key", "api-key",
        "bearer", "cookie", "credential", "passcode", "privatekey", "private_key",
        "accesskey", "access_key", "auth_code", "authcode", "auth-code", "authorization",
        "otp", "cvv", "cvc", "ssn",
    ]
    private static let sensitiveWords: Set<String> = ["auth", "key", "pin", "pwd", "jwt"]

    static func isSensitiveIdentifier(_ raw: String?) -> Bool {
        guard let raw else { return false }
        let lowered = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lowered.isEmpty else { return false }
        for needle in sensitiveSubstrings where lowered.contains(needle) { return true }
        for tok in lowered.split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
            if sensitiveWords.contains(String(tok)) { return true }
        }
        return false
    }

    static func redactSecretPatterns(_ input: String) -> String {
        var out = input
        let patterns: [(String, String)] = [
            (#"(?i)\bBearer\s+[A-Za-z0-9._\-~+/]+=*"#, "Bearer [REDACTED]"),
            (#"\beyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{6,}"#, "[REDACTED_JWT]"),
            (#"(?i)\b(token|api[_-]?key|secret|password|cookie)=[^\s&;\"']+"#, "$1=[REDACTED]"),
        ]
        for (pattern, replacement) in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                out = regex.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: replacement)
            }
        }
        return out
    }
}

// MARK: - 4-Tier Deterministic Thread Matcher

enum DevContextMatchTier: Int, Comparable, Sendable {
    case exactWorktree = 1
    case repoAndBranch = 2
    case repoAndFile = 3
    case sameRepo = 4

    static func < (lhs: DevContextMatchTier, rhs: DevContextMatchTier) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

struct DevContextMatchCandidate: Sendable, Equatable {
    var key: String
    var title: String
    var tier: DevContextMatchTier
    var reason: String
    var isRunning: Bool
    var matchedSourceFile: Bool
    var activityAt: Date?
    var openedAt: Date?
}

enum DevContextMatchResult: Sendable, Equatable {
    case matched(DevContextMatchCandidate)
    case ambiguous(tier: DevContextMatchTier, candidates: [DevContextMatchCandidate], recommended: DevContextMatchCandidate)
    case unmatched
}

enum DevContextMatcher {
    static let staleTieWindow: TimeInterval = 7 * 24 * 3600

    static func match(
        context: DevContext?,
        sourceFile: String? = nil,
        chats: [RouteChat]
    ) -> DevContextMatchResult {
        guard let ctx = context else { return .unmatched }
        let targetRepo = ctx.normalizedRepoSlug
        let targetBranch = ctx.normalizedBranch
        let targetWorktree = ctx.normalizedWorktree
        let targetPort = ctx.port
        guard targetRepo != nil || targetWorktree != nil || targetPort != nil else {
            return .unmatched
        }

        let normalizedSource = normalizeSourceFile(sourceFile)
        var byTier: [DevContextMatchTier: [DevContextMatchCandidate]] = [:]

        for chat in chats where !chat.isNew {
            let chatWT = chat.worktreePath.map(DevContext.normalizePath)
            let chatRoot = chat.workspaceRoot.map(DevContext.normalizePath)
            let chatBranch = chat.branch?.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "refs/heads/", with: "")
            let chatRepo = deriveRepoSlug(workspaceRoot: chatRoot, worktreePath: chatWT, project: chat.project, folder: chat.folder)
            let isRunning = isActiveStatus(chat.status)
            let fileHit = matchesSourceFile(normalizedSource, in: chat)
            let repoMatches = targetRepo != nil && chatRepo == targetRepo
            let branchMatches = targetBranch != nil
                && !(chatBranch ?? "").isEmpty
                && chatBranch?.caseInsensitiveCompare(targetBranch!) == .orderedSame

            var tier: DevContextMatchTier?
            var reason = ""

            if let targetWorktree, let chatWT,
               worktreePathsMatch(targetWorktree, chatWT),
               targetBranch == nil || (chatBranch ?? "").isEmpty || branchMatches
            {
                tier = .exactWorktree
                reason = targetBranch.map { "Same worktree · \($0)" } ?? "Same worktree"
            } else if let targetPort, portMatches(targetPort, in: chat) {
                tier = .exactWorktree
                reason = "Same dev port :\(targetPort)"
            } else if repoMatches && branchMatches, let repo = targetRepo, let branch = targetBranch {
                tier = .repoAndBranch
                reason = "\(repo) · \(branch)"
            } else if repoMatches && fileHit, let repo = targetRepo {
                tier = .repoAndFile
                let leaf = normalizedSource?.split(separator: "/").last.map(String.init) ?? "file"
                reason = "\(repo) · \(leaf)"
            } else if repoMatches, let repo = targetRepo {
                tier = .sameRepo
                reason = "Same repo · \(repo)"
            }

            guard let matchedTier = tier else { continue }
            byTier[matchedTier, default: []].append(DevContextMatchCandidate(
                key: chat.key,
                title: chat.title,
                tier: matchedTier,
                reason: reason,
                isRunning: isRunning,
                matchedSourceFile: fileHit,
                activityAt: chat.activityAt,
                openedAt: chat.openedAt
            ))
        }

        guard let bestTier = byTier.keys.min(),
              let tierCandidates = byTier[bestTier],
              !tierCandidates.isEmpty
        else { return .unmatched }

        let sorted = tierCandidates.sorted(by: ranksHigher)
        if sorted.count == 1 { return .matched(sorted[0]) }

        let running = sorted.filter(\.isRunning)
        if running.count == 1 { return .matched(running[0]) }

        let fileMatched = sorted.filter(\.matchedSourceFile)
        if fileMatched.count == 1 { return .matched(fileMatched[0]) }

        if let topTime = sorted[0].activityAt ?? sorted[0].openedAt,
           let secondTime = sorted[1].activityAt ?? sorted[1].openedAt,
           topTime.timeIntervalSince(secondTime) > staleTieWindow
        {
            return .matched(sorted[0])
        }

        return .ambiguous(tier: bestTier, candidates: Array(sorted.prefix(3)), recommended: sorted[0])
    }

    private static func ranksHigher(_ a: DevContextMatchCandidate, _ b: DevContextMatchCandidate) -> Bool {
        if a.isRunning != b.isRunning { return a.isRunning }
        if a.matchedSourceFile != b.matchedSourceFile { return a.matchedSourceFile }
        let aAct = a.activityAt ?? .distantPast
        let bAct = b.activityAt ?? .distantPast
        if aAct != bAct { return aAct > bAct }
        let aOpen = a.openedAt ?? .distantPast
        let bOpen = b.openedAt ?? .distantPast
        if aOpen != bOpen { return aOpen > bOpen }
        return a.key < b.key
    }

    private static func isActiveStatus(_ status: String?) -> Bool {
        guard let s = status?.lowercased() else { return false }
        return s == "working" || s == "running" || s == "thinking"
    }

    private static func worktreePathsMatch(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        let aParts = a.split(separator: "/").map(String.init)
        let bParts = b.split(separator: "/").map(String.init)
        guard aParts.count >= 2, bParts.count >= 2 else { return false }
        return aParts.suffix(2) == bParts.suffix(2)
    }

    static func deriveRepoSlug(workspaceRoot: String?, worktreePath: String?, project: String?, folder: String?) -> String? {
        if let root = workspaceRoot, !root.isEmpty {
            let parts = DevContext.normalizePath(root).split(separator: "/").map(String.init)
            if let last = parts.last, !last.isEmpty { return last.lowercased() }
        }
        if let wt = worktreePath, !wt.isEmpty {
            let parts = DevContext.normalizePath(wt).split(separator: "/").map(String.init)
            if let idx = parts.firstIndex(of: "git-worktrees"), idx + 1 < parts.count {
                return parts[idx + 1].lowercased()
            }
            if let last = parts.last, !last.isEmpty { return last.lowercased() }
        }
        if let f = folder, !f.isEmpty {
            let parts = f.split(separator: "/").map(String.init)
            if let first = parts.first, !first.isEmpty { return first.lowercased() }
        }
        if let p = project?.trimmingCharacters(in: .whitespacesAndNewlines), !p.isEmpty {
            return (p.split(separator: "/").last.map(String.init) ?? p).lowercased()
        }
        return nil
    }

    private static func normalizeSourceFile(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let stripped = raw.replacingOccurrences(of: #"(:\d+)+$"#, with: "", options: .regularExpression)
        let parts = stripped.split(separator: "/").map(String.init)
        guard !parts.isEmpty else { return nil }
        return parts.suffix(2).joined(separator: "/")
    }

    private static func matchesSourceFile(_ normalizedSource: String?, in chat: RouteChat) -> Bool {
        guard let normalizedSource, !normalizedSource.isEmpty else { return false }
        let leaf = normalizedSource.split(separator: "/").last.map(String.init) ?? normalizedSource
        let hay = [chat.lastMessage ?? "", chat.title].joined(separator: " ")
        guard !hay.isEmpty else { return false }
        if hay.localizedCaseInsensitiveContains(normalizedSource) { return true }
        return leaf.count >= 8 && hay.localizedCaseInsensitiveContains(leaf)
    }

    private static func portMatches(_ port: Int, in chat: RouteChat) -> Bool {
        guard let msg = chat.lastMessage, !msg.isEmpty else { return false }
        guard let pattern = RouteSignals.portPattern(String(port)) else { return false }
        return pattern.firstMatch(in: msg, range: NSRange(msg.startIndex..., in: msg)) != nil
    }
}

// MARK: - Built-in Verification Check (`--dev-context-check`)

enum DevContextCheck {
    static func runIfAsked() {
        guard CommandLine.arguments.contains("--dev-context-check") else { return }
        var failures: [String] = []
        func check(_ cond: Bool, _ msg: String) {
            if !cond { failures.append(msg) }
        }

        // 1. Parse + redaction
        let parsed = DevContext.parse([
            "v": 1,
            "repo": "henrikkvamme/meld.git",
            "worktree": "/Users/henrikkvamme/.local/share/git-worktrees/meld/dev-context/",
            "branch": "refs/heads/feat/dev-context",
            "commit": "92b8ab01234",
            "platform": "web",
            "flags": ["darkMode": "true", "api_key": "should-be-dropped"],
            "lastErrors": ["401 Bearer secret.tok.123"],
        ])
        check(parsed?.normalizedRepoSlug == "meld", "repo slug normalization failed")
        check(parsed?.normalizedBranch == "feat/dev-context", "branch normalization failed")
        check(parsed?.flags?["api_key"] == nil && parsed?.flags?["darkMode"] == "true", "flag redaction failed")
        check(parsed?.lastErrors?.first?.contains("Bearer [REDACTED]") == true, "error token redaction failed")

        // 2. Tier 1 exact worktree beats Tier 2 repo+branch
        let now = Date()
        let chats = [
            RouteChat(key: "a", title: "Meld main", project: "meld", branch: "feat/dev-context",
                      worktreePath: "/Users/henrikkvamme/development/meld",
                      workspaceRoot: "/Users/henrikkvamme/development/meld", activityAt: now),
            RouteChat(key: "b", title: "Meld worktree", project: "meld", branch: "feat/dev-context",
                      worktreePath: "/Users/henrikkvamme/.local/share/git-worktrees/meld/dev-context",
                      workspaceRoot: "/Users/henrikkvamme/development/meld", activityAt: now.addingTimeInterval(-300)),
        ]
        if case .matched(let win) = DevContextMatcher.match(context: parsed, chats: chats) {
            check(win.key == "b" && win.tier == .exactWorktree, "tier 1 should pick exact worktree b")
        } else {
            check(false, "expected tier 1 match")
        }

        // 3. Tier 2 repo+branch vs other repo with same branch
        let repoBranchChats = [
            RouteChat(key: "other", title: "Notch", project: "t3-notch", branch: "feat/signin",
                      workspaceRoot: "/Users/henrikkvamme/development/t3-notch"),
            RouteChat(key: "meld-signin", title: "Sign-in", project: "meld", branch: "feat/signin",
                      workspaceRoot: "/Users/henrikkvamme/development/meld"),
        ]
        let ctx2 = DevContext(repo: "meld", branch: "feat/signin", platform: "web")
        if case .matched(let win) = DevContextMatcher.match(context: ctx2, chats: repoBranchChats) {
            check(win.key == "meld-signin" && win.tier == .repoAndBranch, "tier 2 should pick meld-signin")
        } else {
            check(false, "expected tier 2 match")
        }

        // 4. Tier 3 repo + source file
        let fileChats = [
            RouteChat(key: "c1", title: "Inbox", project: "meld", branch: "main",
                      workspaceRoot: "/Users/henrikkvamme/development/meld", activityAt: now,
                      lastMessage: "Updated InboxScreen.ts"),
            RouteChat(key: "c2", title: "SignIn", project: "meld", branch: "main",
                      workspaceRoot: "/Users/henrikkvamme/development/meld", activityAt: now.addingTimeInterval(-60),
                      lastMessage: "Fixed screens/SignInScreen.ts button"),
        ]
        let ctx3 = DevContext(repo: "meld", branch: "unmatched", platform: "web")
        if case .matched(let win) = DevContextMatcher.match(context: ctx3, sourceFile: "apps/mobile/src/screens/SignInScreen.ts:241", chats: fileChats) {
            check(win.key == "c2" && win.tier == .repoAndFile, "tier 3 should pick c2 by source file")
        } else {
            check(false, "expected tier 3 match")
        }

        // 5. True ambiguity returns candidates in recency order
        let ambChats = [
            RouteChat(key: "m1", title: "Meld nav", project: "meld", branch: "main",
                      workspaceRoot: "/Users/henrikkvamme/development/meld", activityAt: now),
            RouteChat(key: "m2", title: "Meld auth", project: "meld", branch: "main",
                      workspaceRoot: "/Users/henrikkvamme/development/meld", activityAt: now.addingTimeInterval(-900)),
        ]
        let ctx4 = DevContext(repo: "meld", branch: "main", platform: "web")
        if case .ambiguous(let tier, let cands, let rec) = DevContextMatcher.match(context: ctx4, chats: ambChats) {
            check(tier == .repoAndBranch && cands.map(\.key) == ["m1", "m2"] && rec.key == "m1", "ambiguity result mismatch")
        } else {
            check(false, "expected ambiguous result")
        }

        // 6. PickContext.applyPage + elementRecord embeds dev_context
        var pick = PickContext(appName: "Chrome", bundleID: "com.google.Chrome", appIconPNG: nil,
                               windowTitle: "Meld", windowFrame: CGRect(x: 0, y: 0, width: 1200, height: 800),
                               clipFrame: CGRect(x: 100, y: 100, width: 120, height: 40))
        pick.applyPage([
            "selector": "button#signin",
            "tag": "button",
            "name": "Continue",
            "source": "src/SignIn.tsx:42",
            "devContext": ["v": 1, "repo": "meld", "branch": "feat/dev-context", "commit": "92b8ab0"],
        ])
        let rec = pick.elementRecord(id: "el_1", index: 1, image: "pick.png")
        let styles = rec["styles"].string ?? ""
        check(styles.contains("\"dev_context\"") && styles.contains("\"repo\":\"meld\""), "elementRecord missing dev_context")

        if failures.isEmpty {
            print("dev-context-check: 6/6 passed")
            exit(0)
        } else {
            for f in failures { print("FAIL: \(f)") }
            exit(1)
        }
    }
}
