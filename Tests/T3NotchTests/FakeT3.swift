import CryptoKit
import Foundation
import Network

/// A T3 server for the connection tests: the ticket route, the environment route and `/ws`, on a
/// free port of this Mac. Every HTTP request waits for `answer`, so a test says which attempt
/// goes on first. Sockets stay open and answer nothing; `frames` keeps what each one got.
@MainActor
final class FakeT3 {
    struct Request { let path: String; fileprivate let connection: NWConnection }
    @MainActor final class Socket {
        fileprivate let connection: NWConnection
        fileprivate var buffer = Data()
        /// The text frames from the client.
        var frames: [String] = []
        /// The client closed it.
        var closed = false
        fileprivate init(_ c: NWConnection) { connection = c }
        func count(_ text: String) -> Int { frames.filter { $0.contains(text) }.count }
    }

    /// Requests that wait for an answer, in order.
    private(set) var tickets: [Request] = []
    private(set) var environments: [Request] = []
    private(set) var sockets: [Socket] = []
    private(set) var port = 0
    private let listener: NWListener
    var url: URL { URL(string: "http://127.0.0.1:\(port)")! }

    init() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] c in
            MainActor.assumeIsolated {
                c.start(queue: .main)
                self?.readHead(c, Data())
            }
        }
        let listener = self.listener
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready, .failed: listener.stateUpdateHandler = nil; cont.resume()
                default: break
                }
            }
            listener.start(queue: .main)
        }
        port = Int(listener.port?.rawValue ?? 0)
    }

    func stop() {
        listener.cancel()
        sockets.forEach { $0.connection.forceCancel() }
        (tickets + environments).forEach { $0.connection.forceCancel() }
    }

    /// Answers the ticket request at `i`.
    func answerTicket(_ i: Int, status: Int = 200) { answer(tickets[i], status: status, #"{"ticket":"x"}"#) }
    func answerEnvironment(_ i: Int, id: String) { answer(environments[i], status: 200, #"{"environmentId":"\#(id)","label":"\#(id)"}"#) }

    /// Drops a socket without a close frame, as a server that died.
    func drop(_ i: Int) { sockets[i].connection.forceCancel() }

    private func answer(_ r: Request, status: Int, _ body: String) {
        let head = "HTTP/1.1 \(status) X\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
        r.connection.send(content: Data((head + body).utf8), isComplete: true, completion: .contentProcessed { _ in })
    }

    private func readHead(_ c: NWConnection, _ got: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            MainActor.assumeIsolated {
                guard let self, let data else { return }
                let all = got + data
                guard let end = all.range(of: Data("\r\n\r\n".utf8)) else {
                    if !done, error == nil { self.readHead(c, all) }
                    return
                }
                let lines = String(decoding: all[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
                let path = String(lines[0].split(separator: " ")[1].prefix { $0 != "?" })
                let key = lines.first { $0.lowercased().hasPrefix("sec-websocket-key:") }
                    .map { $0.split(separator: ":", maxSplits: 1)[1].trimmingCharacters(in: .whitespaces) }
                if let key { self.open(c, key: key) } else if path.hasSuffix("/rpc") { self.tickets.append(Request(path: path, connection: c)) }
                else if path.hasSuffix("/environment") { self.environments.append(Request(path: path, connection: c)) }
                else { self.answer(Request(path: path, connection: c), status: 404, "{}") }
            }
        }
    }

    private func open(_ c: NWConnection, key: String) {
        let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
        c.send(content: Data("HTTP/1.1 101 X\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n".utf8),
               completion: .contentProcessed { _ in })
        let socket = Socket(c)
        sockets.append(socket)
        read(socket)
    }

    private func read(_ socket: Socket) {
        socket.connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            MainActor.assumeIsolated {
                if let data { socket.buffer += data; Self.takeFrames(socket) }
                if done || error != nil { socket.closed = true } else { self?.read(socket) }
            }
        }
    }

    /// Reads the whole client frames in the buffer: masked, under 64 KB.
    private static func takeFrames(_ socket: Socket) {
        while true {
            let b = [UInt8](socket.buffer)
            guard b.count >= 2 else { return }
            var length = Int(b[1] & 0x7f), start = 2
            if length == 126 {
                guard b.count >= 4 else { return }
                length = Int(b[2]) << 8 | Int(b[3]); start = 4
            }
            guard b.count >= start + 4 + length else { return }
            let mask = b[start..<start + 4].map { $0 }
            let body = b[(start + 4)..<(start + 4 + length)].enumerated().map { $1 ^ mask[$0 % 4] }
            socket.buffer = Data(b[(start + 4 + length)...])
            switch b[0] & 0x0f {
            case 1: socket.frames.append(String(decoding: body, as: UTF8.self))
            case 8: socket.closed = true
            default: break
            }
        }
    }
}
