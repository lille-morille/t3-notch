import AppKit
import SwiftUI

/// `T3Notch --settings-check <dir>` opens the settings window on a store that never starts, at
/// its smallest, default and a large size. On each tab it points at each row in turn, as the
/// pointer does (`SettingsModel.focus`), and checks that the window frame and the settings list
/// stay exactly as they were. It saves a picture of each tab and of General with a shortcut row
/// pointed at to `<dir>`, prints the result and quits, with status 1 on a failure. It reads no
/// Keychain and changes no setting. `--settings-hold S` keeps the window open S seconds after.
@MainActor
enum SettingsCheck {
    static var dir: URL? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--settings-check"), args.indices.contains(i + 1) else { return nil }
        return URL(fileURLWithPath: args[i + 1])
    }

    /// The rows of each tab, as the pointer finds them.
    static let rows: [SettingsTab: [SettingsItem]] = [
        .general: [.launchAtLogin, .expandOnHover, .statusDot, .finishedChats, .dotKey, .welcomeTour, .commandLine],
        .island: [.islandKey, .showWhenFinished, .enterSteers, .syncDraft, .showThinking],
        .select: [.holdSelect, .holdKeys, .selectFreeze, .selectComment, .selectSends, .permissions, .browserExtension],
        .routing: [.routeSelections, .routeKey, .routeEndpoint, .routeModel, .routeRules, .routeReads],
        .shortcuts: [.islandKey, .dotKey, .holdKeys, .wrongRouteKey, .chatsKey, .openInT3Key],
        .connection: [.t3, .environment(""), .phoneApp, .phonePairing, .newToken, .logs],
        .about: [.updates, .quit],
    ]

    /// Starts the check when asked. True when it runs in place of the app.
    static func startIfAsked() -> Bool {
        guard let dir else { return false }
        DispatchQueue.main.async { Task { await run(dir) } }
        return true
    }

    private static func run(_ dir: URL) async {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let savedTab = UserDefaults.standard.string(forKey: "settingsTab")
        let controller = SettingsController(store: Store(), updater: Updater(), ui: OverlayUIState(), actions: .init(
            reconnect: {}, newToken: {}, openLogs: {}, quit: {}, rebind: { _, _ in false }, unbind: { _ in },
            pauseShortcuts: { _ in }, showWelcome: {}, grantPermissions: { _ in }))
        let (window, model) = controller.openForCheck()
        var failures: [String] = []
        let sizes = [("min", SettingsController.minSize), ("default", SettingsController.size),
                     ("large", CGSize(width: 1200, height: 800))]
        for (sizeName, size) in sizes {
            window.setContentSize(size)
            for tab in SettingsTab.allCases {
                model.focus = nil
                model.tab = tab
                await settle()
                let frame = window.frame
                guard let base = render(window) else { failures.append("no picture"); continue }
                let left = listWidth(window)
                save(base, dir.appendingPathComponent("\(tab.rawValue)-\(sizeName).png"))
                for item in rows[tab] ?? [] {
                    model.focus = item
                    await settle()
                    let name = "\(sizeName) \(tab.rawValue) \(item)"
                    if window.frame != frame {
                        failures.append("\(name): window \(frame) became \(window.frame)")
                    }
                    guard let now = render(window) else { failures.append("\(name): no picture"); continue }
                    if let moved = firstChange(base, now, width: left) {
                        failures.append("\(name): the settings list changed at \(moved)")
                    }
                    if tab == .general, item == .dotKey { save(now, dir.appendingPathComponent("general-\(sizeName)-pointed.png")) }
                }
                print("\(sizeName) \(tab.rawValue): window \(Int(window.frame.width))x\(Int(window.frame.height)), "
                      + "list \(Int(left)) wide, \(rows[tab]?.count ?? 0) rows")
            }
        }
        // Every explainer at the smallest size, on one sheet, to see that none is cut.
        window.setContentSize(SettingsController.minSize)
        var columns: [NSBitmapImageRep] = []
        var seen: Set<SettingsItem> = []
        for tab in SettingsTab.allCases {
            for item in rows[tab] ?? [] where seen.insert(item).inserted {
                model.focus = item
                await settle()
                if let rep = render(window), let column = explainerColumn(rep, window) { columns.append(column) }
            }
        }
        sheet(columns, dir.appendingPathComponent("explainers-min.png"))
        // Connection tab with the iPhone QR card open, at default and smallest sizes.
        model.tab = .connection
        model.focus = .phonePairing
        model.previewPhonePairingForCheck()
        for (sizeName, size) in [("default", SettingsController.size), ("min", SettingsController.minSize)] {
            window.setContentSize(size)
            await settle()
            if let rep = render(window) { save(rep, dir.appendingPathComponent("connection-qr-\(sizeName).png")) }
        }
        model.hidePhonePairing()
        model.focus = nil
        model.tab = .general
        // `--settings-hold S` keeps the window open S seconds at its default size, so a script
        // in another process can check what a window manager sees through Accessibility.
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--settings-hold"), args.indices.contains(i + 1), let s = Double(args[i + 1]) {
            window.setContentSize(SettingsController.size)
            window.center()
            print("holding \(getpid())")
            fflush(stdout)
            try? await Task.sleep(for: .seconds(s))
            print("window after hold: \(window.frame)")
        }
        UserDefaults.standard.set(savedTab, forKey: "settingsTab")
        UserDefaults.standard.removeObject(forKey: "NSWindow Frame T3NotchSettings")
        print(failures.isEmpty ? "PASS: hover never moved the window or the list" : failures.joined(separator: "\n"))
        exit(failures.isEmpty ? 0 : 1)
    }

    /// Lets SwiftUI lay out and the explainer's change animate to its end.
    private static func settle() async {
        try? await Task.sleep(for: .milliseconds(450))
    }

    /// The width of the settings list, in points, from the left edge.
    private static func listWidth(_ window: NSWindow) -> CGFloat {
        let width = window.contentLayoutRect.width
        return width - SettingsLayout.explainerWidth(for: width) - 1
    }

    private static func render(_ window: NSWindow) -> NSBitmapImageRep? {
        guard let view = window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    /// The first pixel row and column, left of `width` points, that differs.
    private static func firstChange(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep, width: CGFloat) -> String? {
        guard a.pixelsWide == b.pixelsWide, a.pixelsHigh == b.pixelsHigh else { return "size \(a.pixelsWide)x\(a.pixelsHigh) to \(b.pixelsWide)x\(b.pixelsHigh)" }
        let scale = CGFloat(a.pixelsWide) / max(1, a.size.width)
        let columns = min(a.pixelsWide, Int(width * scale))
        guard let pa = a.bitmapData, let pb = b.bitmapData, a.bitsPerPixel == b.bitsPerPixel,
              a.bytesPerRow == b.bytesPerRow else { return "pictures not comparable" }
        let bytes = columns * a.bitsPerPixel / 8
        for y in 0..<a.pixelsHigh where memcmp(pa + y * a.bytesPerRow, pb + y * b.bytesPerRow, bytes) != 0 {
            let x = (0..<columns).first { a.colorAt(x: $0, y: y) != b.colorAt(x: $0, y: y) } ?? 0
            return "x \(Int(CGFloat(x) / scale)) y \(Int(CGFloat(y) / scale))"
        }
        return nil
    }

    /// The explainer's column of a picture of the window.
    private static func explainerColumn(_ rep: NSBitmapImageRep, _ window: NSWindow) -> NSBitmapImageRep? {
        let scale = CGFloat(rep.pixelsWide) / max(1, rep.size.width)
        let x = Int((listWidth(window) + 1) * scale)
        guard let cg = rep.cgImage?.cropping(to: CGRect(x: x, y: 0, width: rep.pixelsWide - x, height: rep.pixelsHigh)) else { return nil }
        return NSBitmapImageRep(cgImage: cg)
    }

    /// Pictures side by side, six to a row, on the dark backdrop.
    private static func sheet(_ reps: [NSBitmapImageRep], _ url: URL) {
        guard let first = reps.first else { return }
        let w = first.pixelsWide, h = first.pixelsHigh, perRow = 6, gap = 8
        let rows = (reps.count + perRow - 1) / perRow
        guard let out = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: perRow * (w + gap), pixelsHigh: rows * (h + gap),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: out)
        NSColor.black.setFill()
        NSRect(x: 0, y: 0, width: out.pixelsWide, height: out.pixelsHigh).fill()
        for (i, rep) in reps.enumerated() {
            let rect = NSRect(x: (i % perRow) * (w + gap), y: (rows - 1 - i / perRow) * (h + gap), width: w, height: h)
            NSColor(white: 0.24, alpha: 1).setFill()
            rect.fill()
            rep.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
        }
        NSGraphicsContext.restoreGraphicsState()
        try? out.representation(using: .png, properties: [:])?.write(to: url)
    }

    /// Saves the picture on a dark backdrop, as the glass shows it over a dark desktop.
    private static func save(_ rep: NSBitmapImageRep, _ url: URL) {
        let out = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: rep.pixelsWide, pixelsHigh: rep.pixelsHigh,
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        guard let out else { return }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: out)
        let rect = NSRect(x: 0, y: 0, width: rep.pixelsWide, height: rep.pixelsHigh)
        NSColor(white: 0.24, alpha: 1).setFill()
        rect.fill()
        rep.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
        NSGraphicsContext.restoreGraphicsState()
        try? out.representation(using: .png, properties: [:])?.write(to: url)
    }
}
