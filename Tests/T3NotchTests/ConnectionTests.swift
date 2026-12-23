import Foundation
import Testing
@testable import T3Notch

@MainActor private func until(_ what: String, _ done: () -> Bool) async {
    for _ in 0..<1000 where !done() { try? await Task.sleep(for: .milliseconds(5)) }
    #expect(done(), "timed out: \(what)")
}

/// Lets an event that must change nothing arrive.
@MainActor private func settle() async { try? await Task.sleep(for: .milliseconds(100)) }

/// Overlapping connection attempts share one `RPCClient`: only the newest may own its socket.
@MainActor @Suite(.serialized) struct ConnectionTests {
    init() { Store.readOnly = true }

    /// Connects with the ticket answered at once.
    private func connect(_ client: RPCClient, _ server: FakeT3) async throws {
        let i = server.tickets.count, opened = server.sockets.count
        let attempt = Task { try await client.connect(httpBase: server.url, token: "t") }
        await until("a ticket request") { server.tickets.count > i }
        server.answerTicket(i)
        try await attempt.value
        await until("a socket") { server.sockets.count > opened }
    }

    @Test func aReplacedSocketDoesNotCloseTheNewOne() async throws {
        let server = try await FakeT3(), client = RPCClient()
        defer { server.stop() }
        var reasons: [String] = [], lost = false
        client.onClose = { reasons.append($0) }
        try await connect(client, server)
        try await connect(client, server)
        client.subscribe("alive", [:], onValue: { _ in }, onEnd: { _ in lost = true })
        server.drop(0)
        await settle()
        #expect(client.isOpen)
        #expect(!lost)
        #expect(reasons == ["closed"])
        #expect(server.sockets[0].closed)
        await until("the new socket got the request") { server.sockets[1].count("alive") == 1 }

        // The new socket's own end is still reported, once.
        server.drop(1)
        await until("the close is reported") { !client.isOpen }
        await settle()
        #expect(reasons.count == 2)
        #expect(lost)
    }

    @Test func anOlderAttemptThatEndsLastOpensNoSocket() async throws {
        let server = try await FakeT3(), client = RPCClient()
        defer { server.stop() }
        let old = Task { try await client.connect(httpBase: server.url, token: "t") }
        await until("the first ticket request") { server.tickets.count == 1 }
        try await connect(client, server)
        server.answerTicket(0)
        await #expect(throws: CancellationError.self) { try await old.value }
        await settle()
        #expect(server.sockets.count == 1)
        #expect(client.isOpen)
    }

    @Test func closingStopsAnAttemptThatWaits() async throws {
        let server = try await FakeT3(), client = RPCClient()
        defer { server.stop() }
        let old = Task { try await client.connect(httpBase: server.url, token: "t") }
        await until("the ticket request") { server.tickets.count == 1 }
        client.close()
        server.answerTicket(0)
        await #expect(throws: CancellationError.self) { try await old.value }
        #expect(!client.isOpen)
    }

    private func store(_ server: FakeT3) -> Store {
        let runtime = T3Runtime(pid: getpid(), port: server.port, origin: server.url.absoluteString, serverVersion: "test")
        let store = Store(runtime: runtime)
        store.localToken = { _ in "t" }
        return store
    }

    /// The store's first attempt fails after its second one connected.
    @Test(arguments: [500, 401]) func aLateFailureLeavesTheConnection(status: Int) async throws {
        let server = try await FakeT3(), store = store(server)
        defer { store.rpc.close(); server.stop() }
        var minted = 0
        store.localToken = { if $0 { minted += 1 }; return "t" }
        store.reconnectNow()
        await until("the first ticket request") { server.tickets.count == 1 }
        store.reconnectNow()
        await until("the second ticket request") { server.tickets.count == 2 }
        server.answerTicket(1)
        await until("connected") { store.connection == .connected }
        server.answerTicket(0, status: status)
        await settle()
        #expect(store.connection == .connected)
        #expect(minted == 0)
        #expect(server.tickets.count == 2)
        #expect(server.sockets.count == 1)
    }

    /// The first attempt has its socket and waits for the server's id when the second one starts.
    @Test func aLateAnswerOfAnOlderAttemptIsDropped() async throws {
        let server = try await FakeT3(), store = store(server)
        defer { store.rpc.close(); server.stop() }
        store.reconnectNow()
        await until("the first ticket request") { server.tickets.count == 1 }
        server.answerTicket(0)
        await until("the first id request") { server.environments.count == 1 }
        store.reconnectNow()
        await until("the second ticket request") { server.tickets.count == 2 }
        server.answerTicket(1)
        await until("the second id request") { server.environments.count == 2 }
        server.answerEnvironment(1, id: "new")
        await until("the shell stream") { server.sockets.last?.count("orchestration.subscribeShell") == 1 }
        server.answerEnvironment(0, id: "old")
        await settle()
        #expect(store.environmentId == "new")
        #expect(server.sockets.count == 2)
        #expect(server.sockets.last?.count("orchestration.subscribeShell") == 1)
        #expect(store.connection == .connected)
    }
}
