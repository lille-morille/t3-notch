import Foundation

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
