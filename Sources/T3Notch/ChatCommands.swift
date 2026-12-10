import Foundation

/// T3's `/` commands that act on a chat (`/model`, `/clear`, `/side` and `/btw`), with the
/// commands T3's own composer sends for them. Each one ends in a short notice in the island.
extension Store {
    /// The check (`--composer-menu`): takes each command in place of T3. Nothing leaves the app.
    nonisolated(unsafe) static var onDemoCommand: ((JSON) -> Void)?

    /// A short line the island shows for a moment, then drops. Nothing else moves.
    func showNotice(_ text: String) {
        notice = text
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            if self?.notice == text { self?.notice = nil }
        }
    }

    /// The chat's machine, its id there and an open connection.
    private func chatTarget(_ key: String) -> (environmentId: String, threadId: String, rpc: RPCClient)? {
        guard let t = threads[key], let env = t["environmentId"].string, let id = t["id"].string,
              let rpc = rpc(for: env), rpc.isOpen else { return nil }
        return (env, id, rpc)
    }

    /// `/model`: the chat answers with this model from now on (`thread.model-selection.set`).
    @discardableResult
    func setModel(of key: String, instance: String, slug: String, name: String) async -> Bool {
        if Store.demo, let id = threads[key]?["id"].string {
            Self.onDemoCommand?(["type": "thread.model-selection.set", "commandId": "check", "threadId": .string(id),
                                 "modelSelection": ["instanceId": .string(instance), "model": .string(slug)]])
            showNotice("Model: \(name)")
            return true
        }
        guard let target = chatTarget(key) else { lastSendError = "Not connected to the chat's environment"; return false }
        let command: JSON = ["type": "thread.model-selection.set", "commandId": .string(UUID().uuidString.lowercased()),
                             "threadId": .string(target.threadId),
                             "modelSelection": ["instanceId": .string(instance), "model": .string(slug)]]
        do {
            _ = try await target.rpc.call("orchestration.dispatchCommand", command)
            showNotice("Model: \(name)")
            return true
        } catch {
            lastSendError = String("T3 did not change the model: \(error)".prefix(300))
            return false
        }
    }

    /// `/clear`: the chat's next message starts a fresh session (`freshContext` on
    /// `message.dispatch`). The earlier messages stay in the chat.
    func armFreshSession(_ key: String) {
        freshArms.insert(key)
        showNotice("Next message starts a fresh session")
    }

    /// `/side` and `/btw`: T3's side chat (`useSideChat`). The chat is forked at its latest
    /// stable point into a hidden side chat, which gets the question with the parent's model
    /// and permission mode. A side chat that did not get its question is deleted again.
    func sendSideChat(_ prompt: String, from key: String, clips: [Clip]) async -> Bool {
        if Store.demo, let parent = threads[key], let id = parent["id"].string {
            Self.onDemoCommand?(["type": "thread.fork", "commandId": "check", "createdBy": "user", "creationSource": "web",
                                 "sourceThreadId": .string(id), "targetThreadId": "side", "sourcePoint": ["type": "latest_stable"],
                                 "sideChat": true, "title": "Side chat"])
            var command = messageCommand(prompt, steer: false, threadId: "side", id: "check")
            command["dispatchMode"] = ["type": "start_immediately"]
            command["titleSeed"] = .string(Self.titleSeed(prompt, clips: clips))
            if !parent["modelSelection"].isNull { command["modelSelection"] = parent["modelSelection"] }
            Self.onDemoCommand?(.object(command))
            showNotice("Side chat started in T3")
            return true
        }
        guard let parent = threads[key], let source = chatTarget(key) else {
            lastSendError = "Not connected to the chat's environment"
            return false
        }
        lastSendError = nil
        let rpc = source.rpc
        let sideId = UUID().uuidString.lowercased()
        let sideKey = ChatKey.make(source.environmentId, sideId)
        func discard() async {
            _ = try? await rpc.call("orchestration.dispatchCommand",
                                    ["type": "thread.delete", "commandId": .string(UUID().uuidString.lowercased()),
                                     "threadId": .string(sideId), "onlyIfUnused": true])
        }
        do {
            _ = try await rpc.call("orchestration.dispatchCommand", [
                "type": "thread.fork", "commandId": .string(UUID().uuidString.lowercased()),
                "createdBy": "user", "creationSource": "web",
                "sourceThreadId": .string(source.threadId), "targetThreadId": .string(sideId),
                "sourcePoint": ["type": "latest_stable"], "sideChat": true, "title": "Side chat",
            ])
        } catch {
            lastSendError = String("T3 did not start the side chat: \(error)".prefix(300))
            return false
        }
        // T3 lists the side chat a moment later, as a new chat.
        for _ in 0..<50 where threads[sideKey] == nil { try? await Task.sleep(for: .milliseconds(100)) }
        guard let side = threads[sideKey] else {
            await discard()
            lastSendError = "The side chat was created, but it did not reach the island."
            return false
        }
        let runtimeMode = parent["runtimeMode"]
        if !runtimeMode.isNull, side["runtimeMode"] != runtimeMode {
            do {
                _ = try await rpc.call("orchestration.dispatchCommand", [
                    "type": "thread.runtime-mode.set", "commandId": .string(UUID().uuidString.lowercased()),
                    "threadId": .string(sideId), "runtimeMode": runtimeMode,
                ])
            } catch {
                await discard()
                lastSendError = String("T3 did not set the side chat's permission mode: \(error)".prefix(300))
                return false
            }
        }
        let messageId = UUID().uuidString.lowercased()
        var command = messageCommand(prompt, steer: false, threadId: sideId, id: messageId)
        command["dispatchMode"] = ["type": "start_immediately"]
        command["titleSeed"] = .string(Self.titleSeed(prompt, clips: clips))
        if !parent["modelSelection"].isNull { command["modelSelection"] = parent["modelSelection"] }
        do {
            if !clips.isEmpty {
                let parts = try await messageParts(prompt, clips: clips, threadId: sideId, messageId: messageId, rpc: rpc)
                command["text"] = .string(parts.text)
                command["attachments"] = parts.attachments
                command["context"] = Self.mergedContext(command["context"], parts.context)
            }
            _ = try await rpc.call("orchestration.dispatchCommand", .object(command))
        } catch {
            await discard()
            lastSendError = String("T3 did not send the side chat message: \(error)".prefix(300))
            return false
        }
        showNotice("Side chat started in T3")
        return true
    }
}
