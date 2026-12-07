import AppKit
import ApplicationServices
import os

/// The page elements under the point, from the browser extension (`BrowserBridge`), when the
/// chain is in a web page and a browser is connected. Leaves the chain as it is otherwise.
///
/// First choice: the web area in the accessibility chain and its URL tell the extension
/// which tab to ask. A Chromium browser shows the web area only while its page
/// accessibility tree is on, and it can turn the tree off. Then, or when the URL did not
/// lead to a tab, the extension gets the frames around the point and finds the tab whose
/// viewport has the size of one of them (`BrowserBridge.hit(at:frames:window:title:scale:browser:)`).
final class PageSource: ChainSource, @unchecked Sendable {
    /// Whether each app is a Chromium browser.
    private var chromium: [pid_t: Bool] = [:]
    /// The last page-hit outcome logged, and when each one was logged.
    private var lastPageNote: String?
    private var pageNoteTimes: [String: Date] = [:]
    private let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "dev.t3notch.app", category: "browser")

    func refine(_ result: ElementChain, at p: CGPoint) -> ElementChain {
        // Only a chain the accessibility hit test found: a bare window is not asked about.
        guard result.axHit else { return result }
        let bridge = BrowserBridge.shared
        var why: String
        var host: String?
        if let area = result.webAreaElement, !result.webArea.isNull {
            // A point outside the web area is in the browser's own controls.
            guard result.webArea.contains(p) else { return result }
            if let url = PickReader.urlValue(area, kAXURLAttribute) {
                host = URL(string: url).flatMap(\.host)
                guard bridge.isConnected else { notePage("not connected", app: result.pid, host: host); return result }
                switch bridge.hit(at: p, area: result.webArea, window: result.window, url: url) {
                case .success(let page):
                    notePage(nil, app: result.pid, host: host)
                    return result.merging(page)
                case .failure(let miss):
                    why = "web area hit failed: \(miss.reason)"
                    // A browser that did not answer in time gets no second request now: the
                    // highlight must not lag.
                    if miss.timedOut { notePage(why, app: result.pid, host: host); return result }
                }
            } else {
                why = "the web area has no URL"
            }
        } else {
            why = "no web area"
        }
        guard isChromium(result.pid) else { return result }
        guard bridge.isConnected else { notePage("\(why); not connected", app: result.pid, host: host); return result }
        var frames = result.frames
        for f in result.outerFrames where !frames.contains(where: { $0.isSame(as: f) }) { frames.append(f) }
        let title = AXSource.windowTitle(of: result.elements.lazy.compactMap { $0 }.first) ?? PickReader.windowTitle(result.windowID)
        switch bridge.hit(at: p, frames: frames, window: result.window, title: title,
                          scale: Self.backingScale(of: result.window), browser: result.pid) {
        case .success(let hit):
            var r = result
            r.webArea = frames[hit.area]
            r.webAreaElement = hit.area < r.elements.count ? r.elements[hit.area] : nil
            r.pageHost = hit.host
            notePage("\(why); found without it", app: result.pid, host: hit.host ?? host)
            return r.merging(hit.chain)
        case .failure(let miss):
            notePage("\(why); without it: \(miss.reason)", app: result.pid, host: host)
            return result
        }
    }

    /// The previous (−1) or next (+1) sibling of a page element, with the rest of `base`'s
    /// chain from the web area out.
    func sibling(of node: DOMNode, direction: Int, base: ElementChain) -> ElementChain? {
        BrowserBridge.shared.sibling(of: node, direction: direction, area: base.webArea).map { base.merging($0) }
    }

    /// Logs why a pick in a browser has no page element, at a level the system log keeps, so
    /// a failure can be found after the fact. Only a change of outcome is logged, and the same
    /// outcome at most every 30 s. The log has the host only, no page content.
    private func notePage(_ outcome: String?, app pid: pid_t, host: String?) {
        let key = outcome ?? "ok"
        guard key != lastPageNote else { return }
        lastPageNote = key
        if let last = pageNoteTimes[key], Date().timeIntervalSince(last) < 30 { return }
        pageNoteTimes[key] = Date()
        let name = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "pid \(pid)"
        if let outcome {
            log.notice("page hit: \(outcome, privacy: .public) app=\(name, privacy: .public) host=\(host ?? "-", privacy: .public)")
        } else {
            log.notice("page hit: ok app=\(name, privacy: .public) host=\(host ?? "-", privacy: .public)")
        }
    }

    /// Whether the app is a Chromium browser: its framework has a renderer helper. Electron
    /// apps keep their helpers outside the framework, so they are not.
    private func isChromium(_ pid: pid_t) -> Bool {
        if let known = chromium[pid] { return known }
        var found = false
        if let bundle = NSRunningApplication(processIdentifier: pid)?.bundleURL {
            let frameworks = bundle.appendingPathComponent("Contents/Frameworks")
            let fm = FileManager.default
            for name in (try? fm.contentsOfDirectory(atPath: frameworks.path)) ?? [] where name.hasSuffix(".framework") {
                let helpers = frameworks.appendingPathComponent(name).appendingPathComponent("Helpers")
                if ((try? fm.contentsOfDirectory(atPath: helpers.path)) ?? []).contains(where: { $0.hasSuffix("Helper (Renderer).app") }) {
                    found = true
                    break
                }
            }
        }
        chromium[pid] = found
        return found
    }

    /// The pixels per point of the display that shows most of `window` (global points).
    private static func backingScale(of window: CGRect) -> CGFloat {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return 2 }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return 2 }
        var best: (scale: CGFloat, area: CGFloat)?
        for id in ids.prefix(Int(count)) {
            let r = CGDisplayBounds(id).intersection(window)
            guard !r.isNull, let mode = CGDisplayCopyDisplayMode(id), mode.width > 0 else { continue }
            let area = r.width * r.height
            if best.map({ area > $0.area }) ?? true { best = (CGFloat(mode.pixelWidth) / CGFloat(mode.width), area) }
        }
        return best?.scale ?? 2
    }
}
