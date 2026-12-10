import Foundation
@_spi(Eval) import NotchRouter

/// The footprints of an eval case's chats, from `T3Notch --route-footprint-dump` (the file
/// `footprints.json` next to the cases, or `--route-footprints <file>`): each chat's marks from
/// before the case, with their times moved to the eval's clock, built as the app builds them
/// (`RouteFootprint.make`). `--route-check` matches them when `--route-signals` names
/// `footprint`; `--route-local-guess` always does when the file is there.
struct RouteFootprintDumpFile {
    struct Entry {
        var names: [String]
        /// `[kind, value, use, seconds, role]`.
        var found: [[JSON]]
    }
    let entries: [String: Entry]

    /// The file named by `--route-footprints`, else `footprints.json` next to `cases`; nil when
    /// there is none.
    static func load(next cases: URL) -> RouteFootprintDumpFile? {
        let args = CommandLine.arguments
        let named = args.firstIndex(of: "--route-footprints").flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
        let url = named.map(URL.init(fileURLWithPath:)) ?? cases.deletingLastPathComponent().appendingPathComponent("footprints.json")
        guard let data = try? Data(contentsOf: url), let all = (try? JSON.parse(data))?.object else { return nil }
        return RouteFootprintDumpFile(entries: all.mapValues { e in
            Entry(names: (e["names"].array ?? []).compactMap(\.string), found: (e["found"].array ?? []).compactMap(\.array))
        })
    }

    /// The case's chats' footprints by chat key: marks from before `at` (the case's time, in
    /// seconds), moved so that `at` is `now`.
    func footprints(chats: [(key: String, footprint: String?)], at: Double, now: Date) -> [String: RouteFootprint] {
        let shift = now.timeIntervalSince1970 - at
        var out: [String: RouteFootprint] = [:]
        for c in chats {
            guard let k = c.footprint, let e = entries[k] else { continue }
            var found: [(RouteFootprint.Found, Double)] = []
            for f in e.found {
                guard f.count >= 4, let kind = f[0].string.flatMap(RouteFootprint.Kind.init(rawValue:)),
                      let value = f[1].string, let s = f[3].double, s < at else { continue }
                found.append((RouteFootprint.Found(kind: kind, value: value, use: f[2].bool ?? false), s + shift))
            }
            out[c.key] = RouteFootprint.make(found, names: e.names, stamp: now.timeIntervalSince1970)
        }
        return out
    }

    /// The case's footprint hits, as the app finds them at the pick.
    func hits(_ s: RouteSelection, chats: [(key: String, footprint: String?)], at: Double?, now: Date) -> [String: FootprintHit]? {
        guard let at else { return nil }
        let hits = RouteFootprints.match(s, footprints: footprints(chats: chats, at: at, now: now), now: now)
        return hits.isEmpty ? nil : hits
    }
}

/// `T3Notch --route-footprint-check <cases.json>`: made-up chats and apps against the footprint
/// match and the local guess, with no model and no T3. Each case gives its chats' texts (as a
/// footprint build reads them), a selection and the chat routing must name (`expect`, or `none`
/// for no footprint guess), and whether the guess must be sure. Also times the match with 30 full
/// footprints. Exit 1 on a failed case.
enum RouteFootprintCheck {
    struct Text: Decodable { var role: String; var text: String; var hoursAgo: Double }
    struct Chat: Decodable { var key: String; var names: [String]?; var texts: [Text] }
    struct Case: Decodable {
        var name: String
        var app: String?, window: String?, host: String?, path: String?, element: String?, screenText: String?
        var bundle: String?, scheme: String?
        var chats: [Chat]
        var lastPick: String?, linked: [String]?, corrected: String?
        /// The chat the local guess names, or `none`.
        var expect: String
        var sure: Bool?
        /// The chats that must have no strong hit.
        var notStrong: [String]?
        var reason: String?
        /// Each chat's hit as `level.reason` (`none` for no hit).
        var hits: [String: String]?
    }

    static func runIfAsked() {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--route-footprint-check"), args.indices.contains(i + 1) else { return }
        exit(run(URL(fileURLWithPath: args[i + 1])))
    }

    static func footprint(_ c: Chat, now: Date) -> RouteFootprint {
        var found: [(RouteFootprint.Found, Double)] = []
        for t in c.texts {
            guard let role = RouteFootprint.Source.Role(rawValue: t.role) else { continue }
            let at = now.timeIntervalSince1970 - t.hoursAgo * 3600
            found += RouteFootprint.find(in: .init(role: role, text: t.text, at: at)).map { ($0, at) }
        }
        return RouteFootprint.make(found, names: c.names ?? [], stamp: now.timeIntervalSince1970)
    }

    static func run(_ url: URL) -> Int32 {
        guard let data = try? Data(contentsOf: url), let cases = try? JSONDecoder().decode([Case].self, from: data) else {
            print("route-footprint-check: cannot read \(url.path)"); return 2
        }
        let now = Date()
        var failed = 0
        for c in cases {
            let marks = Dictionary(uniqueKeysWithValues: c.chats.map { ($0.key, footprint($0, now: now)) })
            let s = RouteSelection(appName: c.app, windowTitle: c.window, host: c.host, path: c.path, element: c.element,
                                   screenText: c.screenText)
            let hits = RouteFootprints.match(s, bundle: c.bundle, scheme: c.scheme, footprints: marks, now: now)
            var signals = RouteCaseSignals()
            signals.footprint = hits.isEmpty ? nil : hits
            if let l = c.lastPick { signals.lastPick = .init(kind: "page", chats: [l]) }
            if let k = c.corrected { signals.corrected = .init(kind: "page", chats: [k]) }
            signals.linked = c.linked
            let g = signals.localGuess()
            var why: [String] = []
            if (g?.key ?? "none") != c.expect { why.append("guess \(g?.key ?? "none"), want \(c.expect)") }
            if let sure = c.sure, (g?.sure ?? false) != sure { why.append("sure \(g?.sure ?? false), want \(sure)") }
            if let r = c.reason, g?.reason != r { why.append("reason \(g?.reason ?? "-"), want \(r)") }
            for k in c.notStrong ?? [] where hits[k]?.level == .strong { why.append("\(k) has a strong hit") }
            for (k, want) in c.hits ?? [:] {
                let got = hits[k].map { "\($0.level).\($0.reason)" } ?? "none"
                if got != want { why.append("\(k) hit \(got), want \(want)") }
            }
            let shown = hits.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value.level).\($0.value.reason)" }.joined(separator: " ")
            print("\(why.isEmpty ? "ok  " : "FAIL") \(c.name): guess=\(g?.key ?? "none") sure=\(g?.sure ?? false) "
                  + "reason=\(g?.reason ?? "-") hits [\(shown)]" + (why.isEmpty ? "" : " - " + why.joined(separator: "; ")))
            failed += why.isEmpty ? 0 : 1
        }
        // A changed file as T3 sends it over RPC (`diffStr`, no `newStr`): its added lines count.
        let diff: JSON = ["type": "file_change", "fileName": "src/Plan.tsx",
                          "diffStr": "--- a/src/Plan.tsx\n+++ b/src/Plan.tsx\n@@ -1,2 +1,2 @@\n-<h2>Old title here</h2>\n+<h2>Weekly harvest plan</h2>"]
        let strings = RouteFootprintIndex.sources(item: diff, at: now.timeIntervalSince1970).flatMap { RouteFootprint.find(in: $0) }
            .filter { $0.kind == .string }.map(\.value)
        let diffOK = strings == ["weekly harvest plan"]
        print("\(diffOK ? "ok  " : "FAIL") a diff's added lines: \(strings)")
        failed += diffOK ? 0 : 1
        // The time at a pick: 30 chats, each with full footprints. `worst`: every string starts with
        // a word on the screen, so none is skipped by the first test.
        for worst in [false, true] {
        var big: [String: RouteFootprint] = [:]
        for n in 0..<30 {
            var marks: [RouteFootprint.Mark] = []
            for kind in RouteFootprint.Kind.allCases {
                let count = kind == .string ? RouteFootprint.maxStrings : RouteFootprint.maxMarks
                for j in 0..<count {
                    let v: String
                    switch kind {
                    case .address: v = "localhost:\(3000 + n * 40 + j)"
                    case .string: v = (worst ? "made up label" : "label\(n)x\(j) made up") + " \(n) \(j) for timing"
                    default: v = "\(kind.rawValue)-\(n)-\(j)"
                    }
                    marks.append(.init(kind: kind, value: v, uses: 2, mentions: 1, last: now.timeIntervalSince1970 - Double(j) * 3600))
                }
            }
            big["c\(n)"] = RouteFootprint(stamp: now.timeIntervalSince1970, marks: marks)
        }
        let s = RouteSelection(appName: "Example Browser", windowTitle: "Made up label 7 3 for timing - a page",
                               host: "fry:3123", path: "/settings", element: "button Save; file src/App.tsx",
                               screenText: "made up label 7 3 for timing and made up label 7 4 for timing")
        var times: [Double] = []
        for _ in 0..<50 {
            let t = ContinuousClock.now
            _ = RouteFootprints.match(s, footprints: big, now: now)
            times.append((ContinuousClock.now - t).seconds * 1000)
        }
        times.sort()
        print(String(format: "match with 30 full footprints (%d marks each%@): median %.2f ms, max %.2f ms",
                     big.values.first?.marks.count ?? 0, worst ? ", every string on screen by its first word" : "",
                     times[times.count / 2], times.last ?? 0))
        }
        print(failed == 0 ? "route-footprint-check: \(cases.count) of \(cases.count) passed" : "route-footprint-check: \(failed) failed")
        return failed == 0 ? 0 : 1
    }
}
