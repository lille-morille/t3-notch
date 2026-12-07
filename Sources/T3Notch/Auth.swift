import CryptoKit
import Foundation

/// Holds the overlay's T3 bearer token and mints a new one with the `t3` CLI when it is
/// missing or rejected. Revoke it in T3 under the label below.
///
/// The token lives in a 0600 file rather than the Keychain: the app is ad-hoc signed, so
/// every rebuild changes its signature and the Keychain would prompt for access each time.
/// T3 keeps its own secrets the same way, under ~/.t3/userdata/secrets.
enum Auth {
    static let label = "notch-overlay"

    private static var tokenFile: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/T3Notch/token")
    }

    /// What T3 granted the stored token, beside it: its session (to revoke it when a new token
    /// replaces it) and its scopes. A hash ties the record to the token, so a token another copy
    /// of the app wrote counts as one with unknown scopes.
    private static var infoFile: URL { tokenFile.deletingLastPathComponent().appendingPathComponent("token-info.json") }
    private struct Info: Codable { var fingerprint: String; var sessionId: String?; var scopes: [String] }

    /// The stored token, or nil when there is none or it lacks a scope the overlay now asks
    /// for (an older version minted it): then the caller mints a new one.
    static func storedToken() -> String? {
        guard let token = savedToken() else { return nil }
        guard let info = info(), info.fingerprint == fingerprint(token), Set(scopes).isSubset(of: info.scopes) else { return nil }
        return token
    }

    /// A token is saved, whatever its scopes: the app was used here before.
    static var hasToken: Bool { savedToken() != nil }

    /// The saved token whatever its scopes, or nil.
    static func savedToken() -> String? {
        guard let s = try? String(contentsOf: tokenFile, encoding: .utf8) else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// The scopes T3 granted the stored token, as recorded when it was minted.
    static var grantedScopes: [String] {
        guard let token = savedToken(), let info = info(), info.fingerprint == fingerprint(token) else { return [] }
        return info.scopes
    }

    private static func info() -> Info? {
        (try? Data(contentsOf: infoFile)).flatMap { try? JSONDecoder().decode(Info.self, from: $0) }
    }

    private static func fingerprint(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    static func store(_ token: String, sessionId: String? = nil, scopes granted: [String]) {
        guard !Store.readOnly else { return }
        let fm = FileManager.default
        let dir = tokenFile.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        fm.createFile(atPath: tokenFile.path, contents: Data(token.utf8), attributes: [.posixPermissions: 0o600])
        let info = Info(fingerprint: fingerprint(token), sessionId: sessionId, scopes: granted)
        fm.createFile(atPath: infoFile.path, contents: (try? JSONEncoder().encode(info)) ?? Data(), attributes: [.posixPermissions: 0o600])
    }

    /// What T3 says this token may do (`GET /api/auth/session`): the role scopes, then the
    /// finer permissions such as `filesystem:read` (newer servers list those apart), or nil when
    /// T3 does not say. Nothing but the names leaves this function.
    static func serverScopes(httpBase: URL, token: String) async -> [String]? {
        var req = URLRequest(url: httpBase.appendingPathComponent("api/auth/session"))
        req.timeoutInterval = 10
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200, let json = try? JSON.parse(data) else { return nil }
        if json["authenticated"].bool == false { return [] }
        guard let scopes = json["scopes"].array?.compactMap(\.string) else { return nil }
        let more = (json["permissions"].array ?? []).compactMap(\.string).filter { !scopes.contains($0) }
        return scopes + more
    }

    static func clear() {
        guard !Store.readOnly else { return }
        try? FileManager.default.removeItem(at: tokenFile)
        try? FileManager.default.removeItem(at: infoFile)
    }

    /// The scopes the overlay asks for. `access:write` is what T3 requires to ask a linked
    /// environment for a pairing for this client (`peerLinks.pairClient`); the linked
    /// environment then gives the overlay its own session there, see `LinkedEnvironments.swift`.
    /// `filesystem:read` lets the `@` list search a project's files (`projects.searchEntries`).
    /// A pairing carries no scope this token lacks, so a linked environment's token can have
    /// it only when this one does.
    static let scopes = ["orchestration:read", "orchestration:operate", "access:write", "filesystem:read"]

    /// Runs `t3 auth session issue` with the narrowest scopes the overlay needs, and revokes
    /// the session of the token it replaces, when this app minted that one.
    static func issueToken() async throws -> String {
        if Store.readOnly { throw AppError.auth("read-only check: no new token") }
        let replaced = info()?.sessionId
        let args = ["auth", "session", "issue"] + scopes.flatMap { ["--scope", $0] }
            + ["--ttl", "30d", "--label", label, "--json"]
        let out = try await runCLI(args)
        guard let issued = try? JSON.parse(Data(out.utf8)), let token = issued["token"].string,
              !token.isEmpty, !token.contains(" ") else {
            throw AppError.auth("t3 auth session issue printed no token")
        }
        let granted = issued["scopes"].array?.compactMap(\.string) ?? scopes
        let sessionId = issued["sessionId"].string
        store(token, sessionId: sessionId, scopes: granted)
        if let replaced, replaced != sessionId { _ = try? await runCLI(["auth", "session", "revoke", replaced]) }
        return token
    }

    static func runCLI(_ args: [String]) async throws -> String {
        try await withCheckedThrowingContinuation { cont in
            let p = Process()
            p.executableURL = T3Runtime.cli
            p.arguments = args
            let out = Pipe(), err = Pipe()
            p.standardOutput = out
            p.standardError = err
            p.terminationHandler = { proc in
                let o = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                let e = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                if proc.terminationStatus == 0 { cont.resume(returning: o) }
                else { cont.resume(throwing: AppError.auth("t3 \(args.prefix(3).joined(separator: " ")) failed: \(e.prefix(300))")) }
            }
            do { try p.run() } catch { cont.resume(throwing: error) }
        }
    }
}

enum AppError: Error, CustomStringConvertible {
    case auth(String)
    case rpc(String)
    case protocolMismatch(String)

    var description: String {
        switch self {
        case .auth(let s), .rpc(let s), .protocolMismatch(let s): return s
        }
    }
}
