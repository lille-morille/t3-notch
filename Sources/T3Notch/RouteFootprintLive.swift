import Foundation
import NotchRouter

/// `T3Notch --route-footprint-live <seconds>`: builds the footprints of routing's candidate chats
/// from the real servers (`RouteFootprintIndex`, as the app does after a change of the chats),
/// with the saved tokens and read-only (`Store.readOnly`), keeps them in memory only, and quits.
/// It waits at most `<seconds>` for the chats to load. Prints counts and times only: no title,
/// address, app name or string.
@MainActor
enum RouteFootprintLive {
    static func runIfAsked() {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--route-footprint-live") else { return }
        let seconds = args.indices.contains(i + 1) ? Double(args[i + 1]) ?? 20 : 20
        Store.readOnly = true
        Task { @MainActor in
            await run(seconds: seconds)
            exit(0)
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds + 240))
            say("gave up")
            exit(1)
        }
        RunLoop.main.run()
    }

    private static func kind(_ v: JSON) -> String {
        if v.string != nil { return "string" }
        if v.double != nil { return "number" }
        if v.bool != nil { return "bool" }
        if let a = v.array { return "array\(a.count)" }
        if let o = v.object { return "{" + o.keys.sorted().joined(separator: "|") + "}" }
        return "null"
    }

    private static func say(_ line: String) {
        print("route-footprint-live: \(line)")
        fflush(stdout)
    }

    private static func run(seconds: Double) async {
        guard T3Runtime.current() != nil else { say("T3 is not running here"); return }
        let store = Store()
        store.start()
        let end = Date().addingTimeInterval(seconds)
        var chats: [RouteChat] = []
        while Date() < end {
            chats = store.routeCandidates(lastOpened: store.targetThreadId ?? store.routeIndex.latest(1).first ?? "")
            if chats.count >= Router.maxChats { break }
            try? await Task.sleep(for: .milliseconds(300))
        }
        let real = chats.filter { !$0.isNew }
        // The chats may come from the cached lists before the servers are connected: wait for them.
        let envs = Set(real.compactMap { ChatKey.environment(of: $0.key) })
        while Date() < end, Set(store.routeServers(for: real).keys) != envs { try? await Task.sleep(for: .milliseconds(300)) }
        say("\(real.count) candidates on \(Set(real.compactMap { $0.key.split(separator: "/").first }).count) servers")
        // `--route-footprint-shape`: the projections' item types and key names. No values.
        if CommandLine.arguments.contains("--route-footprint-shape") {
            var types: [String: Int] = [:], keys: [String: Set<String>] = [:], items = 0, visible = 0, messages = 0
            for c in real {
                guard let i = c.key.firstIndex(of: "/"), let rpc = store.routeServers(for: [c])[String(c.key[..<i])] else { continue }
                let payload: JSON = ["threadId": .string(String(c.key[c.key.index(after: i)...])), "fields": ["messages", "turnItems"],
                                     "acceptPrunedOffWindowMessages": true, "omitCheckpointFiles": true]
                guard let p = try? await rpc.call("orchestration.getThreadProjection", payload) else { continue }
                let list = p["turnItems"].array ?? []
                items += list.count
                visible += p["visibleTurnItems"].array?.count ?? 0
                messages += p["messages"].array?.count ?? 0
                for it in list {
                    let t = it["type"].string ?? "?"
                    types[t, default: 0] += 1
                    if ["command_execution", "file_change"].contains(t) {
                        for (k, v) in it.object ?? [:] { keys[t, default: []].insert("\(k):\(Self.kind(v).prefix(40))") }
                    }
                }
            }
            say("turnItems \(items), visibleTurnItems \(visible), messages \(messages)")
            say("types: " + types.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
            for (t, k) in keys { say("\(t) keys: " + k.sorted().joined(separator: ",")) }
        }
        let index = RouteFootprintIndex(file: nil)
        var names: [String: [String]] = [:]
        for c in real {
            guard let t = store.threads[c.key] else { continue }
            let p = store.project(for: t)
            names[c.key] = RouteFootprint.names(
                project: p?["title"].string, folders: [p?["workspaceRoot"].string, t["worktreePath"].string],
                branch: t["branch"].string, repositories: (t["pullRequests"].array ?? []).compactMap { $0["repository"].string })
        }
        let started = ContinuousClock.now
        await index.refresh(real, names: names, servers: store.routeServers(for: real)).value
        let ms = Int(((ContinuousClock.now - started).seconds * 1000).rounded())
        let all = index.footprints.values
        var kinds: [String: Int] = [:]
        for f in all { for m in f.marks { kinds[m.kind.rawValue, default: 0] += 1 } }
        say("built \(index.footprints.count) of \(real.count) in \(ms) ms; marks by kind "
            + kinds.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
        // `--route-footprint-keys <file>`: each chat's dump key (`RouteFootprintDump.key`) and its
        // marks by kind, mode 600, to compare with the dump. Hashed ids and counts only.
        if let i = CommandLine.arguments.firstIndex(of: "--route-footprint-keys"), CommandLine.arguments.indices.contains(i + 1) {
            var rows: [String: [String: Int]] = [:]
            for (k, f) in index.footprints {
                let id = k.split(separator: "/").last.map(String.init) ?? k
                var by: [String: Int] = [:]
                for m in f.marks { by[m.kind.rawValue, default: 0] += 1 }
                rows[RouteFootprintDump.key(id)] = by
            }
            FileManager.default.createFile(atPath: CommandLine.arguments[i + 1], contents: try? JSONSerialization.data(withJSONObject: rows),
                                           attributes: [.posixPermissions: 0o600])
        }
        // A second refresh right after builds nothing: no chat changed, and each waits `minInterval`.
        let again = ContinuousClock.now
        await index.refresh(real, names: names, servers: store.routeServers(for: real)).value
        say("second refresh \(Int(((ContinuousClock.now - again).seconds * 1000).rounded())) ms")
        // The match at a pick, on these footprints, for a made-up page on a local server.
        let s = RouteSelection(appName: "Safari", windowTitle: "A page", host: "localhost:5173", path: "/", element: "button Save")
        var times: [Double] = []
        for _ in 0..<50 {
            let t = ContinuousClock.now
            _ = RouteFootprints.match(s, footprints: index.footprints, now: Date())
            times.append((ContinuousClock.now - t).seconds * 1000)
        }
        times.sort()
        say(String(format: "match on these footprints: median %.3f ms, max %.3f ms", times[times.count / 2], times.last ?? 0))
    }
}
