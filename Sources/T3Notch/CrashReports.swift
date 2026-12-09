import Foundation
import os

/// The app's crash reports, which macOS writes to `~/Library/Logs/DiagnosticReports` as
/// `<process>-<date>.ips`. At start the app logs one short line (category `crash`) for each
/// report of its own bundle id since the last start: the file, the exception and the top frame
/// in the app. Nothing leaves the Mac. `scripts/crash-reports.sh [host]` prints the crashing
/// thread of each report; `T3Notch --crash-reports <dir>` prints the lines for a folder of
/// reports and quits, to check the reading.
enum CrashReports {
    nonisolated static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "dev.t3notch.app", category: "crash")
    private nonisolated static let checkedKey = "crashReportsCheckedAt"
    nonisolated static let folder = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/DiagnosticReports")

    struct Report: Sendable {
        let file: String
        let bundle: String?
        let exception: String
        let frame: String
        var line: String { "\(file): \(exception) at \(frame)" }
    }

    /// Logs the reports since the last start (the first start: the last 14 days), off the main thread.
    static func logNew() {
        let defaults = UserDefaults.standard
        let since = defaults.object(forKey: checkedKey) as? Date ?? Date().addingTimeInterval(-14 * 86_400)
        defaults.set(Date(), forKey: checkedKey)
        let bundle = Bundle.main.bundleIdentifier
        DispatchQueue.global(qos: .utility).async {
            let found = reports(in: folder, since: since).filter { $0.bundle == bundle }
            for r in found { log.error("crash report \(r.line, privacy: .public)") }
            log.notice("crash reports since \(since.formatted(.iso8601), privacy: .public): \(found.count, privacy: .public)")
        }
    }

    /// `--crash-reports <dir>`: the line for each report in the folder, of any bundle id.
    static func printIfAsked() {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--crash-reports"), args.indices.contains(i + 1) else { return }
        let found = reports(in: URL(fileURLWithPath: args[i + 1]), since: .distantPast)
        for r in found { print("\(r.line) (\(r.bundle ?? "no bundle id"))") }
        print("\(found.count) crash reports")
        exit(0)
    }

    /// This process's reports in `dir` changed after `since`, oldest first.
    nonisolated static func reports(in dir: URL, since: Date) -> [Report] {
        let name = ProcessInfo.processInfo.processName
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys)) ?? []
        return files
            .filter { $0.lastPathComponent.hasPrefix(name + "-") && $0.pathExtension == "ips" }
            .compactMap { url -> (Date, URL)? in
                guard let at = try? url.resourceValues(forKeys: Set(keys)).contentModificationDate, at > since else { return nil }
                return (at, url)
            }
            .sorted { $0.0 < $1.0 }
            .compactMap { _, url in (try? String(contentsOf: url, encoding: .utf8)).flatMap { read($0, file: url.lastPathComponent) } }
    }

    /// A report's header line and body are two JSON documents.
    nonisolated static func read(_ text: String, file: String) -> Report? {
        guard let cut = text.firstIndex(of: "\n"),
              let head = try? JSONSerialization.jsonObject(with: Data(text[..<cut].utf8)) as? [String: Any],
              let body = try? JSONSerialization.jsonObject(with: Data(text[cut...].utf8)) as? [String: Any]
        else { return nil }
        let exception = body["exception"] as? [String: Any]
        var kind = [exception?["type"] as? String, exception?["signal"] as? String].compactMap { $0 }.joined(separator: " ")
        if kind.isEmpty { kind = (body["termination"] as? [String: Any])?["indicator"] as? String ?? "unknown exception" }
        // The top frame of the crashed thread in the app's own binary, else its top frame.
        let images = body["usedImages"] as? [[String: Any]] ?? []
        let threads = body["threads"] as? [[String: Any]] ?? []
        let crashed = (body["faultingThread"] as? Int).flatMap { threads.indices.contains($0) ? threads[$0] : nil }
        let frames = crashed?["frames"] as? [[String: Any]] ?? []
        let process = body["procName"] as? String ?? ProcessInfo.processInfo.processName
        func image(_ f: [String: Any]) -> String? {
            (f["imageIndex"] as? Int).flatMap { images.indices.contains($0) ? images[$0]["name"] as? String : nil }
        }
        let top = frames.first { image($0) == process } ?? frames.first
        let symbol = top.map { f in "\(f["symbol"] as? String ?? "?") (\(image(f) ?? "?"))" } ?? "no frame"
        return Report(file: file, bundle: head["bundleID"] as? String, exception: kind, frame: symbol)
    }
}
