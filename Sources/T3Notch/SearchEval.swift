import AppKit
import SwiftUI
@_spi(Eval) import NotchRouter

/// The ⌘K search's eval (see scripts/search-eval/README.md).
///
/// `T3Notch --search-snapshot` saves the real chat list, as the search sees it
/// (`ChatSearch.Doc`: titles, project and machine names, times, states, keys), from the T3
/// servers to `~/.local/share/t3-notch/search-eval/snapshot.json`. It runs read-only
/// (`Store.readOnly`), the folder is mode 700 and the file 600, and it prints counts only.
///
/// `T3Notch --search-eval` scores the ranker on the cases: the made-up ones in the repo
/// (`scripts/search-eval/`), the private ones on the snapshot, and the context cases made from
/// the private route-eval cases. `--search-tune` tunes the weights on the tuning split.
@MainActor
enum SearchEval {
    nonisolated static let folder = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".local/share/t3-notch/search-eval")

    static func runIfAsked() {
        let args = CommandLine.arguments
        if args.contains("--search-snapshot") {
            Store.readOnly = true
            Task { @MainActor in await snapshot(); exit(0) }
            Task { @MainActor in try? await Task.sleep(for: .seconds(90)); say("gave up after 90 s"); exit(1) }
            RunLoop.main.run()
        }
        if let i = args.firstIndex(of: "--search-shots"), args.indices.contains(i + 1) {
            shots(to: URL(fileURLWithPath: args[i + 1]))
            exit(0)
        }
        if args.contains("--search-eval") || args.contains("--search-tune") {
            let ok = SearchEvalRun(args: args).run()
            exit(ok ? 0 : 1)
        }
    }

    nonisolated static func say(_ line: String) {
        print("search-eval: \(line)")
        fflush(stdout)
    }

    // MARK: - The snapshot

    struct Snapshot: Codable {
        var savedAt: Double
        var current: String?
        var docs: [ChatSearch.Doc]
    }

    private static func snapshot() async {
        guard T3Runtime.current() != nil else { say("T3 is not running here"); return }
        let store = Store()
        store.start()
        let start = Date()
        // Wait for this Mac and the linked machines, and for the list to stop growing.
        var last = -1, still = Date()
        while Date().timeIntervalSince(start) < 60 {
            try? await Task.sleep(for: .milliseconds(250))
            let n = store.threads.count
            if n != last { last = n; still = Date() }
            let linkedDone = store.linked.values.allSatisfy { $0.state != .connecting }
            if store.connection == .connected, linkedDone, n > 0, Date().timeIntervalSince(still) > 3 { break }
        }
        let docs = store.searchDocs()
        let snap = Snapshot(savedAt: Date().timeIntervalSince1970 * 1000, current: nil, docs: docs)
        do {
            try writePrivate(JSONEncoder.sorted.encode(snap), to: folder.appendingPathComponent("snapshot.json"))
        } catch { say("could not write the snapshot: \(error.localizedDescription)"); return }
        var sections: [String: Int] = [:]
        for d in docs { sections[d.section.rawValue, default: 0] += 1 }
        say("saved \(docs.count) chats (\(sections.sorted { $0.key < $1.key }.map { "\($0.value) \($0.key)" }.joined(separator: ", "))), "
            + "\(Set(docs.map(\.project)).count) projects, \(Set(docs.map(\.machine)).count) machines, to \(folder.path)")
    }

    // MARK: - Pictures

    /// `--search-shots <dir>`: the ⌘K list for a few searches on the made-up chats
    /// (`scripts/search-eval/cases.json`), as PNG files. The rows come from `Store.pickerRows` on a
    /// demo store and are drawn with `ThreadRow`, the first row highlighted as the list opens.
    private static func shots(to dir: URL) {
        let file = URL(fileURLWithPath: "scripts/search-eval/cases.json")
        guard let data = try? Data(contentsOf: file), let synth = try? JSONDecoder().decode(SearchEvalRun.TextFile.self, from: data),
              let chats = synth.chats else { say("no made-up chats at \(file.path); run from the repo"); return }
        Store.demo = true
        let store = Store()
        let iso = ISO8601DateFormatter()
        var projectIds: [String: String] = [:]
        for c in chats where projectIds[c.project] == nil && c.project != "No project" { projectIds[c.project] = "p\(projectIds.count + 1)" }
        let threads: [JSON] = chats.map { c in
            let at = iso.string(from: Date().addingTimeInterval(-c.ago * 60))
            var t: [String: JSON] = [
                "id": .string(c.key), "title": .string(c.title), "lineage": ["parentThreadId": .null],
                "createdAt": .string(at), "updatedAt": .string(at), "deletedAt": .null, "archivedAt": .null,
                "settledAt": .null, "pinnedAt": .null, "providerInstanceId": .string("claudeAgent"),
            ]
            t["projectId"] = projectIds[c.project].map(JSON.string) ?? .null
            if c.section != "active" { t["settledOverride"] = "settled" }
            return .object(t)
        }
        let projects: [JSON] = projectIds.sorted { $0.value < $1.value }.map { name, id in
            ["id": .string(id), "title": .string(name), "workspaceRoot": .string("/tmp/\(id)")]
        }
        store.demoConnect()
        store.demoApply(["kind": "snapshot", "snapshot": ["snapshotSequence": .number(1), "threads": .array(threads), "projects": .array(projects)]])
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let projectRows = Dictionary(store.newChatProjects.compactMap { p in p["key"].string.map { ($0, p) } }, uniquingKeysWith: { a, _ in a })
        for query in ["app", "aproval matrix", "orchard app"] {
            let rows = Array(store.pickerRows(query: query).prefix(6))
            let view = VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    Text(query).font(.system(size: 14))
                    Spacer()
                }
                .padding(.horizontal, 10).padding(.vertical, 8)
                ForEach(Array(rows.enumerated()), id: \.offset) { i, r in
                    ThreadRow(thread: r, project: projectRows[Store.projectKey(for: r)], now: Date())
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.white.opacity(i == 0 ? 0.12 : 0)))
                }
            }
            .padding(10).frame(width: 400).background(.black, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .environment(\.colorScheme, .dark)
            let renderer = ImageRenderer(content: view.padding(24).background(Color(white: 0.55)))
            renderer.scale = 2
            let name = "search-" + query.replacingOccurrences(of: " ", with: "-") + ".png"
            guard let image = renderer.nsImage, let tiff = image.tiffRepresentation,
                  let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { continue }
            try? png.write(to: dir.appendingPathComponent(name))
            say("\(name): \(rows.prefix(3).map { $0["title"].string ?? "?" }.joined(separator: " | "))")
        }
    }

    /// Writes a file only the user can read, in a folder only the user can open.
    static func writePrivate(_ data: Data, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

extension JSONEncoder {
    static var sorted: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        return e
    }
}
