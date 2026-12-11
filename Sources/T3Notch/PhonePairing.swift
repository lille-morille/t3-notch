import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

/// One-time QR pairing for the T3 Notch iPhone app.
///
/// The iPhone connects directly to a reachable HTTPS T3 Code server: either a linked environment
/// (through `peerLinks.pairClient` on the local T3 server) or this Mac when Tailscale Serve
/// exposes the local T3 server over HTTPS (through `POST /api/auth/pairing-token`).
enum PhonePairing {
    /// A T3 Code server the iPhone can pair with.
    struct Target: Identifiable, Hashable, Sendable {
        enum Kind: Hashable, Sendable {
            case linked(environmentId: String, cachedBase: URL?)
            case local(localBase: URL, httpsOrigin: String)
        }

        let id: String
        let label: String
        let originHint: String?
        let kind: Kind
    }

    /// One machine's issued pairing credential.
    struct IssuedCode: Equatable, Sendable {
        let targetId: String
        let targetLabel: String
        let origin: String
        let credential: String
        let expiresAt: Date

        var hostLabel: String {
            URL(string: origin)?.host() ?? origin
        }
    }

    /// A single QR bundle covering all reachable machines (plus the routing key and rules when set).
    struct IssuedBundle: Equatable, Sendable {
        let codes: [IssuedCode]
        let skipped: [String]
        let includesRoutingKey: Bool
        let includesRoutingRules: Bool
        /// Full pairing link for Copy link (carries custom routing rules even when too long for QR).
        let payloadURL: String
        /// Compact pairing link encoded into the QR image so modules stay wide enough to scan.
        let qrPayloadURL: String
        /// True when custom routing rules were kept in `payloadURL` (Copy link) but omitted from the QR.
        let rulesInLinkOnly: Bool

        var expiresAt: Date {
            codes.map(\.expiresAt).min() ?? Date()
        }

        var title: String {
            codes.map(\.targetLabel).joined(separator: " · ")
        }

        var subtitle: String {
            let countLabel = codes.count == 1 ? (codes[0].hostLabel) : "\(codes.count) machines"
            switch (includesRoutingKey, includesRoutingRules) {
            case (true, true): return "\(countLabel) · Auto-routing & rules"
            case (true, false): return "\(countLabel) · Auto-routing ready"
            case (false, true): return "\(countLabel) · Routing rules"
            case (false, false): return countLabel
            }
        }
    }

    struct PairingError: LocalizedError, Sendable {
        let message: String
        var errorDescription: String? { message }
    }

    /// Public TestFlight beta invite link for T3 Notch on iPhone.
    static let testFlightURL = URL(string: "https://testflight.apple.com/join/RX3wj1H8")!

    /// Scopes requested for the iPhone companion app, matching `LinkedEnvironment.scopes`.
    static let scopes = ["orchestration:read", "orchestration:operate", "filesystem:read"]

    /// Maximum UTF-8 byte length encoded into the QR code (~QR Version 17 at level L).
    /// Larger payloads shrink modules below ~2 pt inside Settings and fail iPhone camera scans.
    static let maxQRBytes = 650

    /// True when the label matches the first hostname segment of `origin`, which iOS already
    /// derives automatically (`T3PairingExchange.defaultLabel(for:)`).
    private static func isDefaultLabel(_ label: String, for origin: String) -> Bool {
        guard let host = URL(string: origin)?.host(), !host.isEmpty else { return false }
        let first = host.split(separator: ".").first.map(String.init) ?? host
        return label.caseInsensitiveCompare(first) == .orderedSame
    }

    /// Builds a single `t3notch://pair` URL covering one or more machines plus optional routing key and rules.
    /// When `compact` is true (for QR encoding), extra machines use `peer=origin|code[|label]` and
    /// redundant labels that match the hostname prefix are omitted to keep the QR code low-density.
    static func pairingURL(codes: [IssuedCode], openRouterKey: String? = nil, routeRules: String? = nil, compact: Bool = false) -> String {
        guard let first = codes.first else { return "t3notch://pair" }
        var comps = URLComponents()
        comps.scheme = "t3notch"
        comps.host = "pair"
        var items: [URLQueryItem] = [
            URLQueryItem(name: "server", value: first.origin),
            URLQueryItem(name: "code", value: first.credential),
        ]
        if !first.targetLabel.isEmpty && !(compact && isDefaultLabel(first.targetLabel, for: first.origin)) {
            items.append(URLQueryItem(name: "name", value: first.targetLabel))
        }
        for (offset, extra) in codes.dropFirst().enumerated() {
            if compact {
                let includeLabel = !extra.targetLabel.isEmpty && !isDefaultLabel(extra.targetLabel, for: extra.origin)
                let packed = includeLabel
                    ? "\(extra.origin)|\(extra.credential)|\(extra.targetLabel)"
                    : "\(extra.origin)|\(extra.credential)"
                items.append(URLQueryItem(name: "peer", value: packed))
            } else {
                let n = offset + 2
                items.append(URLQueryItem(name: "server\(n)", value: extra.origin))
                items.append(URLQueryItem(name: "code\(n)", value: extra.credential))
                if !extra.targetLabel.isEmpty {
                    items.append(URLQueryItem(name: "name\(n)", value: extra.targetLabel))
                }
            }
        }
        if let key = openRouterKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            items.append(URLQueryItem(name: "openrouter", value: key))
        }
        if let rules = routeRules?.trimmingCharacters(in: .whitespacesAndNewlines), !rules.isEmpty {
            items.append(URLQueryItem(name: "routeRules", value: rules))
        }
        comps.queryItems = items
        return comps.string ?? "t3notch://pair?server=\(first.origin)&code=\(first.credential)"
    }

    /// Renders a crisp, integer-scaled monochrome QR code `CGImage` with an ISO 4-module white
    /// quiet zone, or nil if CoreImage fails. Integer scaling prevents uneven module widths from
    /// non-integer nearest-neighbor resampling in SwiftUI.
    static func qrImage(for payload: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(payload.utf8)
        filter.correctionLevel = payload.utf8.count > 220 ? "L" : "M"
        guard let output = filter.outputImage else { return nil }
        let quiet: CGFloat = 4
        let padded = output.extent.insetBy(dx: -quiet, dy: -quiet)
        let white = CIImage(color: .white).cropped(to: padded)
        let composed = output.composited(over: white)
        let scale = max(4, Int(ceil(512.0 / padded.width)))
        let scaled = composed
            .transformed(by: CGAffineTransform(translationX: -padded.minX, y: -padded.minY))
            .transformed(by: CGAffineTransform(scaleX: CGFloat(scale), y: CGFloat(scale)))
        return CIContext().createCGImage(scaled, from: scaled.extent)
    }

    /// The machines this Mac can currently pair an iPhone to.
    @MainActor
    static func targets(store: Store, localHTTPSOrigin: String?) -> [Target] {
        var list: [Target] = []
        if store.connection == .connected, let runtime = store.runtime, let origin = localHTTPSOrigin {
            let label = store.environmentLabel ?? "This Mac"
            list.append(Target(id: "local", label: label, originHint: origin,
                               kind: .local(localBase: runtime.httpBase, httpsOrigin: origin)))
        }
        let linked = store.linked.values
            .filter { $0.state == .connected }
            .sorted { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
        for env in linked {
            let hint = env.httpBase.flatMap { canonicalHTTPSOrigin($0.absoluteString) }
            list.append(Target(id: env.id, label: env.label, originHint: hint,
                               kind: .linked(environmentId: env.id, cachedBase: env.httpBase)))
        }
        return list
    }

    /// Issues one-time pairing codes for all `targets` in parallel and packs them into one bundle.
    @MainActor
    static func issueAll(targets: [Target], store: Store, openRouterKey: String?, routeRules: String? = nil) async throws -> IssuedBundle {
        guard !targets.isEmpty else {
            throw PairingError(message: "No reachable T3 Code machines found.")
        }
        let tasks: [Task<Result<IssuedCode, Error>, Never>] = targets.map { target in
            Task { @MainActor in
                do {
                    return .success(try await issue(for: target, store: store))
                } catch {
                    return .failure(error)
                }
            }
        }
        var codes: [IssuedCode] = []
        var skipped: [String] = []
        var firstError: Error?
        for (idx, task) in tasks.enumerated() {
            switch await task.value {
            case .success(let code):
                codes.append(code)
            case .failure(let err):
                skipped.append(targets[idx].label)
                if firstError == nil { firstError = err }
            }
        }
        guard !codes.isEmpty else {
            throw firstError ?? PairingError(message: "Could not issue a pairing code.")
        }
        let trimmedKey = openRouterKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let keyToInclude = (trimmedKey?.isEmpty == false) ? trimmedKey : nil
        let trimmedRules = routeRules?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rulesCandidate = (trimmedRules?.isEmpty == false) ? trimmedRules : nil
        let fullURL = pairingURL(codes: codes, openRouterKey: keyToInclude, routeRules: rulesCandidate, compact: false)
        var qrURL = pairingURL(codes: codes, openRouterKey: keyToInclude, routeRules: rulesCandidate, compact: true)
        var includesRulesInQR = rulesCandidate != nil
        if includesRulesInQR && (qrURL.utf8.count > maxQRBytes || qrImage(for: qrURL) == nil) {
            qrURL = pairingURL(codes: codes, openRouterKey: keyToInclude, routeRules: nil, compact: true)
            includesRulesInQR = false
        }
        return IssuedBundle(
            codes: codes,
            skipped: skipped,
            includesRoutingKey: keyToInclude != nil,
            includesRoutingRules: includesRulesInQR,
            payloadURL: fullURL,
            qrPayloadURL: qrURL,
            rulesInLinkOnly: rulesCandidate != nil && !includesRulesInQR
        )
    }

    /// Issues a one-time pairing code for `target`.
    @MainActor
    static func issue(for target: Target, store: Store) async throws -> IssuedCode {
        if Store.readOnly { throw PairingError(message: "Read-only check: no pairing code issued.") }
        if Store.demo {
            let origin = target.originHint ?? "https://fry.example.ts.net"
            return IssuedCode(targetId: target.id, targetLabel: target.label, origin: origin,
                              credential: "DEMOCODE1234", expiresAt: Date().addingTimeInterval(300))
        }
        switch target.kind {
        case .linked(let environmentId, let cachedBase):
            return try await issueLinked(environmentId: environmentId, label: target.label,
                                         cachedBase: cachedBase, store: store)
        case .local(let localBase, let httpsOrigin):
            return try await issueLocal(targetId: target.id, label: target.label,
                                        localBase: localBase, httpsOrigin: httpsOrigin)
        }
    }

    @MainActor
    private static func issueLinked(environmentId: String, label: String,
                                    cachedBase: URL?, store: Store) async throws -> IssuedCode {
        let pairing: JSON
        do {
            pairing = try await store.requestPairing(environmentId)
        } catch {
            throw PairingError(message: "\(error)")
        }
        guard pairing["type"].string == "credential",
              let credential = pairing["credential"].string, !credential.isEmpty else {
            let reason = pairing["reason"].string
            throw PairingError(message: describeUnsupported(reason, label: label))
        }
        let urls = (pairing["urls"].array ?? []).compactMap(\.string)
        let origin = cachedBase.flatMap { canonicalHTTPSOrigin($0.absoluteString) }
            ?? urls.compactMap(canonicalHTTPSOrigin).first
        guard let origin else {
            throw PairingError(message: "\(label) has no HTTPS address the iPhone can reach.")
        }
        let resolvedLabel = pairing["label"].string.flatMap { $0.isEmpty ? nil : $0 } ?? label
        let expiresAt = parseISO8601(pairing["expiresAt"].string) ?? Date().addingTimeInterval(180)
        return IssuedCode(targetId: environmentId, targetLabel: resolvedLabel, origin: origin,
                          credential: credential, expiresAt: expiresAt)
    }

    private static func issueLocal(targetId: String, label: String,
                                   localBase: URL, httpsOrigin: String) async throws -> IssuedCode {
        var token = Auth.storedToken() ?? Auth.savedToken()
        if token == nil {
            token = try await Auth.issueToken()
        }
        guard let currentToken = token else {
            throw PairingError(message: "No local T3 Code access token.")
        }

        do {
            return try await postPairingToken(token: currentToken, targetId: targetId, label: label,
                                              localBase: localBase, httpsOrigin: httpsOrigin)
        } catch let err as HTTPStatusError where err.status == 401 || err.status == 403 {
            // An older local token may lack `access:write`; mint one and retry once.
            let fresh = try await Auth.issueToken()
            return try await postPairingToken(token: fresh, targetId: targetId, label: label,
                                              localBase: localBase, httpsOrigin: httpsOrigin)
        }
    }

    private struct HTTPStatusError: Error {
        let status: Int
        let detail: String
    }

    private static func postPairingToken(token: String, targetId: String, label: String,
                                         localBase: URL, httpsOrigin: String) async throws -> IssuedCode {
        var req = URLRequest(url: localBase.appendingPathComponent("api/auth/pairing-token"))
        req.httpMethod = "POST"
        req.timeoutInterval = 12
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload = JSON.object([
            "label": .string("T3 Notch iOS"),
            "scopes": .array(scopes.map(JSON.string)),
        ])
        req.httpBody = payload.encoded()

        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let detail = (try? JSON.parse(data))?["message"].string
                ?? String(decoding: data.prefix(160), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if status == 401 || status == 403 {
                throw HTTPStatusError(status: status, detail: detail)
            }
            throw PairingError(message: "T3 Code refused the pairing code (HTTP \(status)).\(detail.isEmpty ? "" : " \(detail)")")
        }
        guard let json = try? JSON.parse(data),
              let credential = json["credential"].string, !credential.isEmpty else {
            throw PairingError(message: "T3 Code returned no pairing credential.")
        }
        let expiresAt = parseISO8601(json["expiresAt"].string) ?? Date().addingTimeInterval(300)
        return IssuedCode(targetId: targetId, targetLabel: label, origin: httpsOrigin,
                          credential: credential, expiresAt: expiresAt)
    }

    /// Finds an HTTPS Tailscale Serve origin on this Mac that proxies `port`, or nil if none.
    static func detectLocalHTTPSOrigin(port: Int, runtimeOrigin: String?) async -> String? {
        if let runtimeOrigin, let https = canonicalHTTPSOrigin(runtimeOrigin) {
            return https
        }
        guard !Store.readOnly, let binary = tailscaleBinary() else { return nil }
        return await Task.detached(priority: .utility) {
            guard let data = runProcess(binary, args: ["serve", "status", "--json"], timeout: 2.5) else { return nil }
            return parseTailscaleServeOrigin(data: data, targetPort: port)
        }.value
    }

    /// Parses `tailscale serve status --json` and returns the HTTPS origin proxying `targetPort`.
    static func parseTailscaleServeOrigin(data: Data, targetPort: Int) -> String? {
        guard let root = try? JSON.parse(data), let web = root["Web"].object else { return nil }
        for (hostPort, entry) in web.sorted(by: { $0.key < $1.key }) {
            guard let handlers = entry["Handlers"].object else { continue }
            for (path, handler) in handlers where path == "/" || path.isEmpty {
                guard let proxy = handler["Proxy"].string,
                      let proxyURL = URL(string: proxy),
                      proxyURL.port == targetPort,
                      let proxyHost = proxyURL.host()?.lowercased(),
                      proxyHost == "127.0.0.1" || proxyHost == "localhost" || proxyHost == "::1"
                else { continue }
                if let origin = httpsOrigin(fromHostPort: hostPort) {
                    return origin
                }
            }
        }
        return nil
    }

    static func canonicalHTTPSOrigin(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              comps.scheme?.lowercased() == "https",
              let host = comps.host?.lowercased(), !host.isEmpty,
              host != "localhost", host != "127.0.0.1", host != "::1"
        else { return nil }
        if let port = comps.port, port != 443 {
            return "https://\(host):\(port)"
        }
        return "https://\(host)"
    }

    private static func httpsOrigin(fromHostPort hostPort: String) -> String? {
        let trimmed = hostPort.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let colon = trimmed.lastIndex(of: ":"),
           let port = Int(trimmed[trimmed.index(after: colon)...]) {
            let host = String(trimmed[..<colon]).trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            return canonicalHTTPSOrigin(port == 443 ? "https://\(host)" : "https://\(host):\(port)")
        }
        return canonicalHTTPSOrigin("https://\(trimmed)")
    }

    private static func tailscaleBinary() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
            "/usr/local/bin/tailscale",
            "/opt/homebrew/bin/tailscale",
            "\(home)/.nix-profile/bin/tailscale",
            "/etc/profiles/per-user/\(NSUserName())/bin/tailscale",
            "/run/current-system/sw/bin/tailscale",
        ]
        let fm = FileManager.default
        for path in candidates where fm.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    private static func runProcess(_ executable: URL, args: [String], timeout: TimeInterval) -> Data? {
        let proc = Process()
        proc.executableURL = executable
        proc.arguments = args
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in done.signal() }
        do { try proc.run() } catch { return nil }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            proc.terminate()
            return nil
        }
        guard proc.terminationStatus == 0 else { return nil }
        return out.fileHandleForReading.readDataToEndOfFile()
    }

    private static func parseISO8601(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = withFrac.date(from: raw) { return d }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: raw)
    }

    private static func describeUnsupported(_ reason: String?, label: String) -> String {
        switch reason {
        case "link_access": return "\(label) is linked below full access, so it can't pair iPhone."
        case "version": return "\(label) runs an older T3 version that can't pair iPhone."
        case "refused": return "\(label) refused to issue a pairing code."
        case "unreachable": return "T3 Code can't reach \(label) right now."
        default: return "Can't pair \(label) (\(reason ?? "unknown"))."
        }
    }
}
