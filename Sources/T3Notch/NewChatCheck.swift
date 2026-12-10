import AppKit
import SwiftUI

/// Checks of the new-chat place, with nothing made in T3.
///
/// - `T3Notch --new-chat-payload "<project>" [--text "…"] [--with-picture]` reads the running
///   T3 (its projects, its settings and, for a project that starts chats in a worktree, the
///   branch) and prints what `orchestration.launchThread` would get for a new chat in that
///   project. It sends nothing and stores no picture: with `--with-picture` the message shows
///   the picture as it goes to `assets.persistChatAttachments`, which happens only at a send.
///   `--model "<name or slug>" [--effort <effort>]` sets the model as a routing rule would
///   (`Store.ruleModels`, from the server's `server.getConfig`); a model the server does not
///   offer gives the project's default.
/// - `T3Notch --picker-check "<search>"` prints the chat list's rows for a search, on fake chats
///   and projects.
/// - `--render-card <dir>` (CardCheck.swift) also draws the card, the notice and the list rows
///   for a new chat.
@MainActor
enum NewChatCheck {
    static func runIfAsked() {
        let args = CommandLine.arguments
        func value(_ flag: String) -> String? {
            args.firstIndex(of: flag).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
        }
        if let query = value("--picker-check") {
            pickerCheck(query.lowercased())
            exit(0)
        }
        guard let name = value("--new-chat-payload") else { return }
        let text = value("--text") ?? "Why does the build fail here?"
        let picture = args.contains("--with-picture")
        let model = value("--model").map { m in value("--effort").map { "\(m), \($0) effort" } ?? m }
        Task { @MainActor in
            let code = await payload(project: name, text: text, picture: picture, model: model)
            exit(code)
        }
        RunLoop.main.run()
    }

    // MARK: The list's rows

    static func pickerCheck(_ query: String) {
        Store.demo = true
        let store = Store()
        let now = ISO8601DateFormatter().string(from: Date())
        let chats: [JSON] = [("c1", "Fix checkout total rounding", "p-shop"), ("c2", "Dark mode for settings", "p-shop"),
                             ("c3", "Tidy the README", "p-home")].map { id, title, project in
            .object(["id": .string(id), "title": .string(title), "projectId": .string(project),
                     "lineage": ["parentThreadId": .null], "createdAt": .string(now), "updatedAt": .string(now),
                     "deletedAt": .null, "archivedAt": .null, "settledAt": .null, "pinnedAt": .null])
        }
        store.demoConnect()
        store.demoApply(["kind": "snapshot", "snapshot": [
            "snapshotSequence": .number(1), "threads": .array(chats),
            "projects": [["id": "p-shop", "title": "shop-web", "workspaceRoot": "/tmp/shop-web"],
                         ["id": "p-home", "title": "Home", "workspaceRoot": "/tmp/home"],
                         ["id": "p-work", "title": "Work Home", "workspaceRoot": "/tmp/work-home"],
                         ["id": "p-scratch", "title": "Scratch", "workspaceRoot": "/Users/x/.t3/scratch"]],
        ]])
        let rows = store.pickerRows(query: query)
        print("rows[\(rows.count)] for \"\(query)\"{key,title,project}:")
        for r in rows {
            print("  \(r["key"].string ?? "?"),\(r["title"].string ?? "?"),\(store.projectTitle(for: r) ?? "-")")
        }
        if let new = rows.first(where: { $0["newChat"].bool == true })?["key"].string {
            print("destination of \(new): title \(store.title(of: new) ?? "-"), reachable \(store.isDestination(new))")
        }
    }

    // MARK: The payload

    static func payload(project name: String, text: String, picture: Bool, model rule: String? = nil) async -> Int32 {
        guard let runtime = T3Runtime.current() else { print("new-chat-payload: T3 is not running"); return 1 }
        // The island's own session. No new one is made here.
        guard let token = Auth.storedToken() ?? Auth.savedToken() else { print("new-chat-payload: no session; start the island once"); return 1 }
        let rpc = RPCClient()
        do { try await rpc.connect(httpBase: runtime.httpBase, token: token) } catch {
            print("new-chat-payload: cannot connect: \(error)"); return 1
        }
        let projects: [JSON] = await withCheckedContinuation { cont in
            var done = false
            rpc.subscribe("orchestration.subscribeShell", ["requestCompletionMarker": true], onValue: { item in
                guard !done, item["kind"].string == "snapshot" else { return }
                done = true
                cont.resume(returning: item["snapshot"]["projects"].array ?? [])
            }, onEnd: { _ in if !done { done = true; cont.resume(returning: []) } })
        }
        guard let project = projects.first(where: { ($0["title"].string ?? "").lowercased() == name.lowercased() }) else {
            print("new-chat-payload: no project named \"\(name)\" (\(projects.count) projects)")
            return 1
        }
        do {
            let settings = try await rpc.call("server.getSettings", [:])
            let branch = await Store.worktreeBase(project, settings: settings, rpc: rpc)
            var message: [String: JSON] = ["messageId": "<new id>", "text": .string(text), "attachments": []]
            if picture {
                let clip = Clip(png: SelectRouteCheck.fakePicture.pngData ?? Data(), thumbnail: SelectRouteCheck.fakePicture)
                let images = Store.clipUploads([clip]).images.map { image -> JSON in
                    guard var o = image.object else { return image }
                    o["dataUrl"] = .string("data:image/png;base64,… (\(o["sizeBytes"]?.double.map { Int($0) } ?? 0) bytes)")
                    return .object(o)
                }
                message["attachments"] = .array(images)
                message["note"] = "stored by assets.persistChatAttachments at the send; the message then has the ids T3 gives back"
            }
            let payload = try Store.launchPayload(
                project: project, settings: settings, threadId: "<new id>", commandId: "<new id>",
                message: .object(message), title: Store.titleSeed(text, clips: []), branch: branch,
                model: try await chosenModel(rule, rpc: rpc)?.selection)
            print("orchestration.launchThread (not sent), server \(runtime.serverVersion):")
            print(pretty(payload))
            return 0
        } catch Store.LaunchError.noModel {
            print("new-chat-payload: the project has no default model")
            return 1
        } catch {
            print("new-chat-payload: \(error)")
            return 1
        }
    }
}

/// The model a rule names, as the island resolves it at a send; nil for the project's default.
@MainActor
private func chosenModel(_ rule: String?, rpc: RPCClient) async throws -> NewChatModel? {
    guard let rule else { return nil }
    let providers = try await rpc.call("server.getConfig", [:])["providers"].array ?? []
    let model = NewChatOptions.ruleModels(providers, rules: rule).first.flatMap { NewChatOptions.offered($0, in: providers) }
    print(model.map { "model: \($0.label) (\($0.instanceId)/\($0.slug)\($0.effort.map { " " + $0 } ?? ""))" }
          ?? "model: \"\(rule)\" is not offered: the project's default")
    return model
}

private func pretty(_ json: JSON) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return (try? encoder.encode(json)).flatMap { String(data: $0, encoding: .utf8) } ?? "?"
}

private extension NSImage {
    var pngData: Data? {
        tiffRepresentation.flatMap { NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) }
    }
}
