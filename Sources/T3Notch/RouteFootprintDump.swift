import CryptoKit
import Foundation
import NotchRouter
import SQLite3

/// `T3Notch --route-footprint-dump <statev2.sqlite> <out.json>`: the footprint marks of every chat
/// in T3's database, each with its time, for the route eval (`scripts/route-eval/generate.py`
/// gives each case's chats their key here, and `--route-check` builds each footprint from the
/// marks before the case). The same extraction as the app (`RouteFootprint.find`), on the same
/// texts (`RouteFootprintIndex.sources`). Keyed by a hash of the thread id; the file holds local
/// addresses, app names and strings from the user's work, so it is written with mode 600 into
/// the private eval folder. Each mark is `[kind, value, use, seconds, role]`.
enum RouteFootprintDump {
    static func runIfAsked() {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--route-footprint-dump"), args.indices.contains(i + 2) else { return }
        exit(run(db: args[i + 1], out: URL(fileURLWithPath: args[i + 2])))
    }

    /// The thread id's key in the dump: the first 12 hex digits of its SHA-256 (`footprint_key` in
    /// generate.py).
    static func key(_ thread: String) -> String {
        SHA256.hash(data: Data(thread.utf8)).map { String(format: "%02x", $0) }.joined().prefix(12).description
    }

    struct Row { var thread: String; var payload: String; var kind: String }

    static func run(db path: String, out: URL) -> Int32 {
        var db: OpaquePointer?
        guard sqlite3_open_v2("file:\(path)?mode=ro", &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else {
            print("route-footprint-dump: cannot open \(path)"); return 2
        }
        defer { sqlite3_close(db) }
        func rows(_ sql: String, _ each: (OpaquePointer) -> Void) {
            var st: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK, let st else { print("sql: \(sql.prefix(60))"); return }
            defer { sqlite3_finalize(st) }
            while sqlite3_step(st) == SQLITE_ROW { each(st) }
        }
        func text(_ st: OpaquePointer, _ i: Int32) -> String? {
            sqlite3_column_text(st, i).map { String(cString: $0) }
        }
        let started = Date()
        // Each chat's names.
        var projects: [String: (title: String?, root: String?)] = [:]
        rows("select project_id, title, workspace_root from projection_projects") { st in
            if let id = text(st, 0) { projects[id] = (text(st, 1), text(st, 2)) }
        }
        var names: [String: [String]] = [:]
        rows("select thread_id, project_id, payload_json from orchestration_v2_projection_threads") { st in
            guard let id = text(st, 0) else { return }
            let p = text(st, 2).flatMap { try? JSON.parse(Data($0.utf8)) } ?? .null
            let project = text(st, 1).flatMap { projects[$0] }
            let repos = (p["pullRequests"].array ?? []).compactMap { $0["repository"].string }
            names[id] = RouteFootprint.names(project: project?.title, folders: [project?.root, p["worktreePath"].string],
                                             branch: p["branch"].string, repositories: repos)
        }
        // The texts: messages and turn items of the last `days`.
        let days = Double(ProcessInfo.processInfo.environment["ROUTE_FOOTPRINT_DAYS"] ?? "") ?? 75
        let since = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-days * 86400))
        var work: [Row] = []
        rows("""
            select thread_id, payload_json from orchestration_v2_projection_messages
            where streaming = 0 and role in ('user', 'assistant') and created_at >= '\(since)'
            """) { st in
            if let t = text(st, 0), let p = text(st, 1) { work.append(Row(thread: t, payload: p, kind: "message")) }
        }
        rows("""
            select thread_id, payload_json from orchestration_v2_projection_turn_items
            where type in ('command_execution', 'dynamic_tool', 'file_change') and updated_at >= '\(since)'
            """) { st in
            if let t = text(st, 0), let p = text(st, 1) { work.append(Row(thread: t, payload: p, kind: "item")) }
        }
        print("route-footprint-dump: \(work.count) texts since \(since.prefix(10))")
        // The marks, on every core.
        let lanes = max(ProcessInfo.processInfo.activeProcessorCount, 1)
        let texts = work
        // Each lane writes only its own slot.
        nonisolated(unsafe) let parts = UnsafeMutableBufferPointer<[String: [[JSON]]]>.allocate(capacity: lanes)
        parts.initialize(repeating: [:])
        defer { parts.deallocate() }
        DispatchQueue.concurrentPerform(iterations: lanes) { lane in
            var mine: [String: [[JSON]]] = [:]
            for i in stride(from: lane, to: texts.count, by: lanes) {
                let r = texts[i]
                guard let p = try? JSON.parse(Data(r.payload.utf8)) else { continue }
                var sources: [RouteFootprint.Source] = []
                if r.kind == "message" {
                    if let s = p["text"].string, let at = p["createdAt"].epochMs { sources.append(.init(role: .message, text: s, at: at / 1000)) }
                } else if let at = p["startedAt"].epochMs ?? p["updatedAt"].epochMs {
                    sources = RouteFootprintIndex.sources(item: p, at: at / 1000)
                }
                for s in sources {
                    for f in RouteFootprint.find(in: s) {
                        mine[r.thread, default: []].append([.string(f.kind.rawValue), .string(f.value), .bool(f.use), .number(s.at.rounded()),
                                                           .string(s.role.rawValue)])
                    }
                }
            }
            parts[lane] = mine
        }
        var all: [String: JSON] = [:]
        var count = 0
        var threads: Set<String> = Set(names.keys)
        for part in parts { threads.formUnion(part.keys) }
        for t in threads {
            let found = parts.flatMap { $0[t] ?? [] }
            count += found.count
            all[key(t)] = ["names": .array((names[t] ?? []).map(JSON.string)), "found": .array(found.map(JSON.array))]
        }
        FileManager.default.createFile(atPath: out.path, contents: JSON.object(all).encoded(),
                                       attributes: [.posixPermissions: 0o600])
        print("route-footprint-dump: \(threads.count) chats, \(count) marks, \(Int(Date().timeIntervalSince(started))) s")
        return 0
    }
}
