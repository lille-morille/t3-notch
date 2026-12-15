import Darwin
import Foundation
import Network
import os

/// A page element that the browser extension knows by handle, in one tab of one browser.
struct DOMNode: Sendable, Equatable {
    let client: Int
    let tab: Int
    let handle: Int
    /// The extension already reports the HTML tag with each hit.
    let tag: String?
}

/// Talks to the T3 Notch browser extension (`Extension/`), so clip mode can pick page
/// elements and not only the boxes that a browser's accessibility tree shows.
///
/// The app is the WebSocket server, on 127.0.0.1 only: port 47823 for the release app and
/// 47824 for the dev build, so both can run. It accepts only connections whose `Origin` is
/// the extension (a web page cannot set that header). Each browser with the extension holds
/// one connection; requests go to every connection and the first useful answer wins.
///
/// Requests block the caller with a short timeout, so call them off the main thread (the
/// element probe's queue).
final class BrowserBridge: @unchecked Sendable {
    static let shared = BrowserBridge()

    static let extensionID = "aaialiblkjbkniojpbiclkenpbainplf"
    static let port: UInt16 = (Bundle.main.bundleIdentifier ?? "").hasSuffix(".dev") ? 47824 : 47823

    private let queue = DispatchQueue(label: "t3notch.browser-bridge")
    private let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "dev.t3notch.app", category: "browser")
    private var listener: NWListener?
    // Touched only on `queue`.
    private var clients: [Int: NWConnection] = [:]
    /// Each client's port on 127.0.0.1, and the browser process it belongs to once known.
    private var clientPorts: [Int: UInt16] = [:]
    private var clientBrowsers: [Int: pid_t] = [:]
    private var nextClient = 1
    private var pending: [Int: Pending] = [:]
    private var nextRequest = 1

    private final class Pending {
        var waiting: Set<Int>
        var result: [String: Any]?
        /// Every useful answer, and the reason of every failed one.
        var results: [[String: Any]] = []
        var reasons: [String] = []
        /// Wait for every browser and keep the answer with the lowest `score`, instead of
        /// taking the first answer.
        let closest: Bool
        let done = DispatchSemaphore(value: 0)
        init(waiting: Set<Int>, closest: Bool) { self.waiting = waiting; self.closest = closest }
    }

    /// True while at least one browser is connected. Read from any thread.
    var isConnected: Bool { queue.sync { !clients.isEmpty } }

    /// Called on the main thread when a browser connects or goes away. Set it once at launch.
    nonisolated(unsafe) var onChange: (@MainActor () -> Void)?

    func start() {
        queue.async { [self] in
            guard listener == nil else { return }
            let ws = NWProtocolWebSocket.Options()
            ws.autoReplyPing = true
            ws.maximumMessageSize = 4 * 1024 * 1024
            ws.setClientRequestHandler(queue) { _, headers in
                let origin = headers.first { $0.name.lowercased() == "origin" }?.value
                let ok = origin == "chrome-extension://\(Self.extensionID)"
                return NWProtocolWebSocket.Response(status: ok ? .accept : .reject, subprotocol: nil, additionalHeaders: nil)
            }
            let params = NWParameters.tcp
            params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: Self.port)!)
            params.allowLocalEndpointReuse = true
            do {
                let l = try NWListener(using: params)
                l.newConnectionHandler = { [weak self] c in self?.accept(c) }
                l.stateUpdateHandler = { [weak self] state in
                    guard let self, case .failed(let e) = state else { return }
                    log.error("browser bridge failed: \(e.localizedDescription, privacy: .public)")
                    listener?.cancel()
                    listener = nil
                    // The port may be busy for a moment (a previous instance): try again.
                    queue.asyncAfter(deadline: .now() + 5) { [weak self] in self?.start() }
                }
                l.start(queue: queue)
                listener = l
            } catch {
                log.error("browser bridge did not start: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func accept(_ c: NWConnection) {
        let id = nextClient
        nextClient += 1
        c.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                clients[id] = c
                if case .hostPort(_, let port) = c.endpoint { clientPorts[id] = port.rawValue }
                log.notice("browser connected (\(id, privacy: .public))")
                changed()
                receive(id, c)
            case .failed, .cancelled:
                drop(id)
            default: break
            }
        }
        c.start(queue: queue)
    }

    private func drop(_ id: Int) {
        guard let c = clients.removeValue(forKey: id) else { return }
        clientPorts[id] = nil
        clientBrowsers[id] = nil
        c.cancel()
        log.notice("browser disconnected (\(id, privacy: .public))")
        for p in pending.values where p.waiting.remove(id) != nil && p.waiting.isEmpty { p.done.signal() }
        changed()
    }

    private func changed() {
        let handler = onChange
        DispatchQueue.main.async { MainActor.assumeIsolated { handler?() } }
    }

    private func receive(_ id: Int, _ c: NWConnection) {
        c.receiveMessage { [weak self] data, context, _, error in
            guard let self else { return }
            if error != nil { drop(id); return }
            let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            if meta?.opcode == .close { drop(id); return }
            if let data, meta?.opcode == .text,
               let msg = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let rid = msg["id"] as? Int, let p = pending[rid], p.waiting.remove(id) != nil {
                if msg["ok"] as? Bool == true, var result = msg["result"] as? [String: Any] {
                    result["client"] = id
                    p.results.append(result)
                    let score = { (r: [String: Any]?) in r?["score"] as? Double ?? .infinity }
                    if p.result == nil || (p.closest && score(result) < score(p.result)) { p.result = result }
                } else {
                    // An extension from before the reasons sends none.
                    p.reasons.append(msg["reason"] as? String ?? "no reason given")
                }
                if p.waiting.isEmpty || (p.result != nil && !p.closest) { p.done.signal() }
            }
            receive(id, c)
        }
    }

    /// What came back for a request.
    struct Answer {
        /// The first useful answer, or with `closest` the one with the lowest `score`.
        var best: [String: Any]?
        /// Every useful answer.
        var results: [[String: Any]] = []
        /// The reason of every failed answer.
        var reasons: [String] = []
        var timedOut = false
        var connected = true

        /// Why there is no useful answer, short enough for the log.
        var miss: Miss {
            if !connected { return Miss(reason: "no browser is connected") }
            let why = reasons.isEmpty ? nil : reasons.joined(separator: "; ")
            if timedOut { return Miss(reason: "no answer in time" + (why.map { " (\($0))" } ?? ""), timedOut: true) }
            return Miss(reason: why ?? "no answer")
        }
    }

    /// Why a request found no page element.
    struct Miss: Error {
        let reason: String
        var timedOut = false
    }

    /// Sends a request to one client (or all) and waits for the first useful answer.
    /// Returns nil on timeout, when no browser is connected, or when none had an answer.
    func request(_ body: [String: Any], to client: Int? = nil, closest: Bool = false, timeout: TimeInterval) -> [String: Any]? {
        exchange(body, to: client.map { [$0] }, closest: closest, timeout: timeout).best
    }

    /// Sends a request to some clients (or all) and waits for the answers: the first useful
    /// one, or with `closest` all of them.
    func exchange(_ body: [String: Any], to some: [Int]? = nil, closest: Bool = false, timeout: TimeInterval) -> Answer {
        let (p, rid): (Pending?, Int) = queue.sync {
            let targets = some.map { $0.filter { clients[$0] != nil } } ?? Array(clients.keys)
            guard !targets.isEmpty else { return (nil, 0) }
            let rid = nextRequest
            nextRequest += 1
            var msg = body
            msg["id"] = rid
            guard let data = try? JSONSerialization.data(withJSONObject: msg) else { return (nil, 0) }
            let p = Pending(waiting: Set(targets), closest: closest)
            pending[rid] = p
            for t in targets {
                let meta = NWProtocolWebSocket.Metadata(opcode: .text)
                let ctx = NWConnection.ContentContext(identifier: "t3n", metadata: [meta])
                clients[t]?.send(content: data, contentContext: ctx, isComplete: true, completion: .contentProcessed { _ in })
            }
            return (p, rid)
        }
        guard let p else { return Answer(connected: false) }
        let started = Date()
        let timedOut = p.done.wait(timeout: .now() + timeout) == .timedOut
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        log.debug("\(body["type"] as? String ?? "?", privacy: .public) answered=\(p.result != nil, privacy: .public) in \(ms, privacy: .public) ms")
        return queue.sync {
            pending[rid] = nil
            return Answer(best: p.result, results: p.results, reasons: p.reasons, timedOut: timedOut && p.result == nil)
        }
    }

    // MARK: - Requests

    /// A page's element chain in global points, smallest first.
    struct Chain {
        var nodes: [DOMNode]
        var frames: [CGRect]
        var labels: [String]
        var preferred: Int?
    }

    /// The elements under a point in the page shown in `area` (the AXWebArea frame).
    func hit(at p: CGPoint, area: CGRect, window: CGRect, url: String) -> Result<Chain, Miss> {
        guard area.width > 0 else { return .failure(Miss(reason: "the web area has no size")) }
        let a = exchange(["type": "hit", "x": p.x, "y": p.y, "url": url, "area": Self.json(area), "window": Self.json(window)],
                         closest: true, timeout: 0.25)
        guard let r = a.best else { return .failure(a.miss) }
        guard let chain = Self.chain(r, area: area) else { return .failure(Miss(reason: "the elements at the point are too small")) }
        return .success(chain)
    }

    /// A hit found without the web area (see `hit(at:frames:window:title:scale:browser:)`).
    struct PageHit {
        var chain: Chain
        /// The index in `frames` of the page's viewport.
        var area: Int
        /// The page's host (and port), for the agent.
        var host: String?
    }

    /// The elements under a point when the browser shows no web area (its page accessibility
    /// tree is off) or the web area did not lead to a tab. Only the extension in `browser` (the
    /// process of the window under the pointer) is asked. It finds the active tab whose viewport
    /// has the size of one of `frames` (global points, around the point) at the screen's
    /// `scale`, and fails when that is not sure; `title` (the window's) helps it choose between
    /// windows. When two profiles of the browser answer, only one whose window title or frame
    /// matched may win.
    func hit(at p: CGPoint, frames: [CGRect], window: CGRect, title: String?, scale: CGFloat, browser: pid_t) -> Result<PageHit, Miss> {
        guard !frames.isEmpty, scale > 0 else { return .failure(Miss(reason: "no frames to look in")) }
        // Only the extension in the browser under the pointer: another browser can have a tab
        // of the same size.
        let targets = clients(of: browser)
        guard !targets.isEmpty else { return .failure(Miss(reason: "the extension in this browser is not connected")) }
        var body: [String: Any] = ["type": "hit", "x": p.x, "y": p.y, "frames": frames.map(Self.json),
                                   "window": Self.json(window), "scale": scale]
        body["title"] = title
        let a = exchange(body, to: targets, closest: true, timeout: 0.25)
        let answers = a.results.filter { ($0["area"] as? Int).map(frames.indices.contains) ?? false }
        guard !answers.isEmpty else { return .failure(a.results.isEmpty ? a.miss : Miss(reason: "the answer has no viewport")) }
        let exact = answers.filter { $0["exact"] as? Bool == true }
        guard let r = answers.count == 1 ? answers[0] : (exact.count == 1 ? exact[0] : nil) else {
            return .failure(Miss(reason: "several profiles have a tab of this size"))
        }
        let i = r["area"] as! Int
        guard let chain = Self.chain(r, area: frames[i]) else { return .failure(Miss(reason: "the elements at the point are too small")) }
        return .success(PageHit(chain: chain, area: i, host: r["host"] as? String))
    }

    /// The clients in the browser with process `pid`. A browser connects from one of its
    /// child processes (the network service) or from itself: find which one holds the other
    /// end of each client's connection.
    private func clients(of pid: pid_t) -> [Int] {
        queue.sync {
            let unknown = clientPorts.filter { clientBrowsers[$0.key] == nil }
            if !unknown.isEmpty {
                let ports = Set(Self.connectedPorts(of: [pid] + Self.children(of: pid), to: Self.port))
                for (id, port) in unknown where ports.contains(port) { clientBrowsers[id] = pid }
            }
            return clientBrowsers.filter { $0.value == pid }.map(\.key)
        }
    }

    private static func children(of pid: pid_t) -> [pid_t] {
        let n = proc_listchildpids(pid, nil, 0)
        guard n > 0 else { return [] }
        var buf = [pid_t](repeating: 0, count: Int(n) * 2)
        let got = proc_listchildpids(pid, &buf, Int32(buf.count * MemoryLayout<pid_t>.size))
        return Array(buf.prefix(Int(max(got, 0))))
    }

    /// The local ports of the processes' TCP sockets that connect to `port` on this Mac.
    private static func connectedPorts(of pids: [pid_t], to port: UInt16) -> [UInt16] {
        var out: [UInt16] = []
        for pid in pids {
            let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard size > 0 else { continue }
            let stride = MemoryLayout<proc_fdinfo>.stride
            var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 16)
            let got = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * stride))
            guard got > 0 else { continue }
            for fd in fds.prefix(Int(got) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
                var info = socket_fdinfo()
                let size = Int32(MemoryLayout<socket_fdinfo>.size)
                guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size,
                      info.psi.soi_kind == Int32(SOCKINFO_TCP) else { continue }
                let ini = info.psi.soi_proto.pri_tcp.tcpsi_ini
                if UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_fport)) == port {
                    out.append(UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_lport)))
                }
            }
        }
        return out
    }

    private static func json(_ r: CGRect) -> [String: Double] {
        ["x": r.minX, "y": r.minY, "w": r.width, "h": r.height]
    }

    /// The previous (−1) or next (+1) visible sibling of a node, with its chain.
    func sibling(of node: DOMNode, direction: Int, area: CGRect) -> Chain? {
        let r = request(["type": "sibling", "tab": node.tab, "handle": node.handle, "dir": direction],
                        to: node.client, timeout: 0.3)
        return r.flatMap { Self.chain($0, area: area) }
    }

    /// What the agent learns about a picked node.
    func describe(_ node: DOMNode) -> [String: Any]? {
        request(["type": "describe", "tab": node.tab, "handle": node.handle], to: node.client, timeout: 0.4)
    }

    /// Converts the page's CSS-pixel viewport rects to global points.
    static func chain(_ r: [String: Any], area: CGRect) -> Chain? {
        guard let client = r["client"] as? Int, let tab = r["tab"] as? Int,
              let nodes = r["nodes"] as? [[String: Any]], let width = r["innerWidth"] as? Double, width > 0
        else { return nil }
        let ptPerCSS = area.width / width
        var out = Chain(nodes: [], frames: [], labels: [], preferred: nil)
        let preferred = r["preferred"] as? Int
        for (i, n) in nodes.enumerated() {
            guard let h = n["id"] as? Int, let x = n["x"] as? Double, let y = n["y"] as? Double,
                  let w = n["w"] as? Double, let hh = n["h"] as? Double else { continue }
            let f = CGRect(x: area.minX + x * ptPerCSS, y: area.minY + y * ptPerCSS,
                           width: w * ptPerCSS, height: hh * ptPerCSS).intersection(area)
            guard !f.isNull, f.width >= 4, f.height >= 4 else { continue }
            if i == preferred { out.preferred = out.frames.count }
            out.nodes.append(DOMNode(client: client, tab: tab, handle: h, tag: n["tag"] as? String))
            out.frames.append(f)
            out.labels.append(n["label"] as? String ?? "")
        }
        return out.frames.isEmpty ? nil : out
    }
}
