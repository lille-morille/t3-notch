import Foundation
@_spi(Checks) import NotchRouter

/// `T3Notch --route-origin-check <folder>`: checks content origin (`RouteOrigin`) on made-up cases,
/// with no key, no T3 and no call, and quits; exit 1 when a case fails. `<folder>` is
/// scripts/route-eval:
/// - `origin-tokens.json`: texts with their tokens and their number of word runs, which
///   generate.py's `--self-test` checks too, so the app and the eval read the same;
/// - `origin-cases.json`: a selected text, each chat's recent messages and the other signals,
///   and the local guess and evidence lines they must give; then notes and whether they carry a
///   route (`RouterIntent.carriesRoute`).
enum RouteOriginCheck {
    struct Token: Decodable { var text: String; var tokens: [String]; var runs: Int }
    struct Expect: Decodable { var key: String; var sure: Bool; var reason: String }
    struct Case: Decodable {
        var name: String
        var picked: String
        var chats: [String: [String]]
        var signals: RouteCaseSignals?
        var expect: Expect?
        var evidence: [String: String]
        /// `RouteOrigin.mediumCount` for this case (the medium line is off by default).
        var mediumCount: Int?
    }
    struct Note: Decodable { var note: String; var route: Bool }
    struct File: Decodable { var cases: [Case]; var notes: [Note] }

    static func runIfAsked() {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--route-origin-check"), args.indices.contains(i + 1) else { return }
        exit(run(URL(fileURLWithPath: args[i + 1])))
    }

    static func run(_ folder: URL) -> Int32 {
        guard let tokenData = try? Data(contentsOf: folder.appendingPathComponent("origin-tokens.json")),
              let tokens = try? JSONDecoder().decode([Token].self, from: tokenData),
              let caseData = try? Data(contentsOf: folder.appendingPathComponent("origin-cases.json")),
              let file = try? JSONDecoder().decode(File.self, from: caseData) else {
            print("route-origin-check: cannot read origin-tokens.json and origin-cases.json in \(folder.path)")
            return 2
        }
        var failed = 0, total = 0
        func check(_ ok: Bool, _ line: String) {
            total += 1
            if !ok { failed += 1 }
            print("\(ok ? "PASS" : "FAIL") \(line)")
        }
        for t in tokens {
            let got = RouteOrigin.tokens(in: t.text).sorted()
            let runs = RouteOrigin.runCount(in: t.text)
            let ok = got == t.tokens.sorted() && runs == t.runs
            check(ok, "tokens of \"\(t.text.prefix(40))\": \(got), runs \(runs)" + (ok ? "" : " (expected \(t.tokens.sorted()), runs \(t.runs))"))
        }
        for c in file.cases {
            var signals = c.signals ?? RouteCaseSignals()
            let index = c.chats.mapValues { msgs in
                msgs.reduce(into: RouteOrigin.Text()) { $0.tokens.formUnion(RouteOrigin.tokens(in: $1)); $0.runs.formUnion(RouteOrigin.runs(in: $1)) }
            }
            RouteOrigin.mediumCount = c.mediumCount
            let hits = RouteOrigin.match(picked: RouteOrigin.Text(c.picked), chats: index)
            RouteOrigin.mediumCount = nil
            signals.origin = hits.isEmpty ? nil : hits
            let guess = signals.localGuess()
            let guessOK = guess.map { g in c.expect.map { g.key == $0.key && g.sure == $0.sure && g.reason == $0.reason } ?? false }
                ?? (c.expect == nil)
            // Evidence lines: only the chats in `evidence`, each with an origin line of that level.
            var lines: [String: String] = [:]
            for key in c.chats.keys {
                guard let ev = signals.evidence(for: key, using: RouteCaseSignals.inApp),
                      ev.contains(where: { $0.contains("distinctive words") || $0.contains("runs of 4 words") || $0.contains("chat's id") }),
                      let level = hits[key]?.level else { continue }
                lines[key] = "\(level)"
            }
            let evidenceOK = lines == c.evidence
            let shown = guess.map { "\($0.key) sure=\($0.sure) \($0.reason)" } ?? "none"
            check(guessOK && evidenceOK, "\(c.name): guess \(shown), evidence \(lines.sorted { $0.key < $1.key })"
                  + (guessOK && evidenceOK ? "" : " (expected \(c.expect.map { "\($0.key) sure=\($0.sure) \($0.reason)" } ?? "none"), \(c.evidence.sorted { $0.key < $1.key }))"))
        }
        for n in file.notes {
            let got = RouterIntentCheck.carriesRoute(n.note)
            check(got == n.route, "note \"\(n.note)\" carries a route: \(got)")
        }
        // The match on a full index: 30 chats of 3000 tokens and 20000 runs each, and a selection
        // of 40 tokens and 600 runs.
        let chats = (0..<30).reduce(into: [String: RouteOrigin.Text]()) { out, c in
            out["local/chat\(c)"] = RouteOrigin.Text(tokens: Set((0..<RouteOrigin.maxChatTokens).map { "tok\(c)-\($0)" }),
                                                     runs: Set((0..<RouteOrigin.maxChatRuns).map { c * 1_000_000 + $0 }))
        }
        let picked = RouteOrigin.Text(tokens: Set((0..<40).map { "tok\($0 % 30)-\($0)" }), runs: Set((0..<600).map { ($0 % 30) * 1_000_000 + $0 }))
        var times: [Double] = []
        for _ in 0..<50 {
            let t = ContinuousClock.now
            _ = RouteOrigin.match(picked: picked, chats: chats)
            times.append((ContinuousClock.now - t).seconds * 1000)
        }
        times.sort()
        print(String(format: "match on 30 chats of %d tokens and %d runs: median %.3f ms, max %.3f ms",
                     RouteOrigin.maxChatTokens, RouteOrigin.maxChatRuns, times[times.count / 2], times.last ?? 0))
        print("route-origin-check: \(total - failed) of \(total) passed")
        return failed == 0 ? 0 : 1
    }
}
