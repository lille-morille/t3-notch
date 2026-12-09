import AppKit
import CryptoKit
import SwiftUI

/// A project's icon, as T3 Code draws it (`apps/web/src/components/ProjectFavicon.tsx`). Every
/// place that shows a project uses this view, so the island and T3 can not differ:
/// - the icon set in T3: a monogram, an emoji or a Lucide icon, in its colour;
/// - else the project's favicon, which T3 finds in the project's folder and serves through
///   `assets.createUrl` (`ProjectIcons`);
/// - else, and while the favicon loads, T3's monogram of the name in the colour the name gives.
///
/// The frame is always 16 by 16 points, so a row keeps its layout while an icon loads.
struct ProjectIcon: View {
    let project: JSON?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let look = Self.look(project)
        content(look)
            .frame(width: 16, height: 16)
            .task(id: look) { await ProjectIcons.shared.load(look) }
    }

    @ViewBuilder private func content(_ look: Look) -> some View {
        switch look {
        case .monogram(let text, let color):
            ProjectMonogram(text: text, color: ProjectColor.color(color, scheme))
        case .emoji(let emoji):
            Text(emoji).font(.system(size: 11.2)).frame(width: 14, height: 14)
        case .lucide(let name, let color):
            lucide(name, ProjectColor.color(color, scheme))
        case .favicon(let favicon):
            if let image = ProjectIcons.shared.favicons[favicon.key] {
                Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
                    .frame(width: 14, height: 14).clipShape(RoundedRectangle(cornerRadius: 3.5))
            } else if let text = favicon.monogram {
                ProjectMonogram(text: text, color: ProjectColor.color(favicon.color, scheme))
            } else {
                lucide(LucideIcons.fallback, .secondary)
            }
        }
    }

    /// Lucide icons draw at 14 points in a 16-point frame, as T3's `size-3.5`.
    @ViewBuilder private func lucide(_ name: String, _ color: Color) -> some View {
        if let image = ProjectIcons.shared.lucide[name] {
            Image(nsImage: image).resizable().renderingMode(.template).foregroundStyle(color)
                .frame(width: 14, height: 14)
        } else {
            Color.clear.frame(width: 14, height: 14)
        }
    }

    // MARK: What to draw

    struct Favicon: Hashable, Sendable {
        let environmentId: String
        let workspaceRoot: String
        let path: String?
        /// T3's monogram and colour for the name, shown without a favicon; nil for no name.
        let monogram: String?
        let color: String

        /// T3's `getProjectFaviconResourceKey`.
        var key: String { "\(environmentId)\u{1F}\(workspaceRoot)\u{1F}\(path ?? "")" }
    }

    enum Look: Hashable, Sendable {
        case monogram(String, color: String)
        case emoji(String)
        case lucide(String, color: String)
        case favicon(Favicon)
    }

    /// T3's `ProjectFavicon`: the icon set in T3, else the favicon. A project the island does
    /// not have (a chat whose project is gone) gets T3's folder icon.
    static func look(_ project: JSON?) -> Look {
        guard let project else { return .lucide(LucideIcons.fallback, color: "") }
        let icon = project["projectIcon"]
        switch icon["kind"].string {
        case "monogram":
            if let text = icon["text"].string { return .monogram(text, color: icon["color"].string ?? "") }
        case "emoji":
            if let emoji = icon["emoji"].string { return .emoji(emoji) }
        case "lucide":
            if let name = icon["name"].string {
                // An old icon setting kept a monogram in the Lucide shape (`fromLegacyMonogram`).
                if let text = icon["monogramText"].string ?? icon["monogram"].string {
                    return .monogram(text, color: icon["color"].string ?? "")
                }
                return .lucide(name, color: icon["color"].string ?? "")
            }
        default: break
        }
        let title = (project["title"].string ?? "").precomposedStringWithCompatibilityMapping
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return .favicon(Favicon(environmentId: project["environmentId"].string ?? "",
                                workspaceRoot: project["workspaceRoot"].string ?? "",
                                path: project["faviconPath"].string,
                                monogram: title.isEmpty ? nil : monogram(title), color: ProjectColor.name(for: title)))
    }

    /// T3's `projectMonogram` (`packages/shared/src/projectMonogram.ts`): the first letter, then
    /// a digit of the first word, else the first letter of the last word, else the last letter
    /// of the only word. One Han, kana or Hangul character stands alone.
    static func monogram(_ name: String) -> String {
        let text = name.precomposedStringWithCompatibilityMapping.trimmingCharacters(in: .whitespacesAndNewlines)
        var words: [[Unicode.Scalar]] = [[]]
        for u in text.unicodeScalars {
            if isLetterOrNumber(u) { words[words.count - 1].append(u) } else if !words[words.count - 1].isEmpty { words.append([]) }
        }
        words.removeAll { $0.isEmpty }
        guard let firstWord = words.first, let first = firstWord.first else { return "PR" }
        if isSingleGlyph(first) { return String(first) }
        let second = firstWord.dropFirst().first(where: isNumber)
            ?? (words.count > 1 ? words[words.count - 1].first : firstWord.last) ?? first
        let upper = (String(first) + String(second)).uppercased()
        return String(String.UnicodeScalarView(upper.unicodeScalars.prefix(2)))
    }

    private static func isNumber(_ u: Unicode.Scalar) -> Bool {
        switch u.properties.generalCategory {
        case .decimalNumber, .letterNumber, .otherNumber: return true
        default: return false
        }
    }

    private static func isLetterOrNumber(_ u: Unicode.Scalar) -> Bool {
        switch u.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter: return true
        default: return isNumber(u)
        }
    }

    /// Han, Hiragana, Katakana and Hangul, by block.
    private static func isSingleGlyph(_ u: Unicode.Scalar) -> Bool {
        switch u.value {
        case 0x1100...0x11FF, 0x2E80...0x2FDF, 0x3005...0x3007, 0x3021...0x3029, 0x3038...0x303B,
             0x3040...0x30FF, 0x3130...0x318F, 0x31F0...0x31FF, 0x3400...0x4DBF, 0x4E00...0x9FFF,
             0xA960...0xA97F, 0xAC00...0xD7FF, 0xF900...0xFAFF, 0xFF66...0xFFDC, 0x20000...0x3FFFF: return true
        default: return false
        }
    }
}

/// T3's monogram tile (`apps/web/src/components/ProjectMonogram.tsx`): bold monospaced text
/// stretched to 6 points (one character) or 12 points wide, on the colour at 14 %, with corners
/// at a quarter of the side.
struct ProjectMonogram: View {
    let text: String
    let color: Color

    private static let font = NSFont.monospacedSystemFont(ofSize: 8.25, weight: .bold)

    var body: some View {
        let natural = max(1, (text as NSString).size(withAttributes: [.font: Self.font]).width)
        let target: CGFloat = text.count == 1 ? 6 : 12
        ZStack(alignment: Alignment(horizontal: .center, vertical: .firstTextBaseline)) {
            RoundedRectangle(cornerRadius: 4).fill(color.opacity(0.14))
                .frame(width: 16, height: 16)
                .alignmentGuide(.firstTextBaseline) { _ in 10.8 }
            Text(text).font(Font(Self.font)).foregroundStyle(color).fixedSize()
                .scaleEffect(x: target / natural, y: 1)
        }
        .frame(width: 16, height: 16)
    }
}

/// T3's project icon colours (`apps/web/src/projectIconColors.ts`): Tailwind's 600 shade in
/// light mode, 400 in dark mode, from Tailwind 4's oklch values in Display P3.
enum ProjectColor {
    /// In T3's order, which the name's colour counts in.
    static let names = ["gray", "red", "orange", "amber", "yellow", "lime", "green", "emerald", "teal",
                        "cyan", "sky", "blue", "indigo", "violet", "purple", "fuchsia", "pink", "rose"]

    private typealias RGB = (Double, Double, Double)
    private static let shades: [String: (dark: RGB, light: RGB)] = [
        "gray": ((0.606, 0.63, 0.68), (0.297, 0.332, 0.39)),
        "red": ((0.934, 0.432, 0.423), (0.83, 0.14, 0.133)),
        "orange": ((0.95, 0.562, 0.211), (0.888, 0.342, 0.021)),
        "amber": ((0.959, 0.738, 0.117), (0.827, 0.467, 0.033)),
        "yellow": ((0.96, 0.79, 0.057), (0.776, 0.542, 0.041)),
        "lime": ((0.669, 0.894, 0.208), (0.435, 0.641, 0.09)),
        "green": ((0.4, 0.862, 0.493), (0.244, 0.641, 0.295)),
        "emerald": ((0.335, 0.82, 0.591), (0.207, 0.589, 0.414)),
        "teal": ((0.323, 0.822, 0.744), (0.207, 0.58, 0.537)),
        "cyan": ((0.295, 0.814, 0.935), (0.193, 0.565, 0.707)),
        "sky": ((0.306, 0.725, 0.98), (0.163, 0.509, 0.796)),
        "blue": ((0.398, 0.628, 0.992), (0.175, 0.359, 0.95)),
        "indigo": ((0.495, 0.525, 0.985), (0.298, 0.228, 0.929)),
        "violet": ((0.631, 0.522, 0.99), (0.46, 0.163, 0.958)),
        "purple": ((0.72, 0.493, 0.995), (0.547, 0.13, 0.944)),
        "fuchsia": ((0.867, 0.448, 0.979), (0.717, 0.084, 0.841)),
        "pink": ((0.916, 0.43, 0.702), (0.826, 0.141, 0.459)),
        "rose": ((0.943, 0.431, 0.503), (0.849, 0.102, 0.269)),
    ]

    /// An unknown name (a newer T3) draws in the muted text colour.
    static func color(_ name: String, _ scheme: ColorScheme) -> Color {
        guard let shade = shades[name] else { return .secondary }
        let c = scheme == .dark ? shade.dark : shade.light
        return Color(.displayP3, red: c.0, green: c.1, blue: c.2)
    }

    /// T3's `projectColor` (`apps/web/src/projectIdentity.ts`): a hash of the lowercased name.
    static func name(for title: String) -> String {
        let seed = title.precomposedStringWithCompatibilityMapping.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var index = 0
        for u in (seed.isEmpty ? "project" : seed).unicodeScalars { index = (index * 31 + Int(u.value)) % names.count }
        return names[index]
    }
}

/// The icons `ProjectIcon` draws, made off the main thread and kept for the app's life: Lucide
/// icons by name, favicons by project. A favicon is also kept on disk with T3's revision of it,
/// so the next start shows it at once. Work starts only when a row with the project shows: no
/// timer, nothing while the island is closed. A favicon is checked with T3 again after 30
/// minutes, as T3's web app does, when a row shows it then.
@MainActor
@Observable
final class ProjectIcons {
    static let shared = ProjectIcons()

    private(set) var lucide: [String: NSImage] = [:]
    /// Absent: no favicon (yet), so the row shows the monogram.
    private(set) var favicons: [String: NSImage] = [:]

    /// What a project shows now, for the live check: "favicon", "monogram", "lucide" or "emoji".
    func shown(_ project: JSON?) -> String {
        switch ProjectIcon.look(project) {
        case .favicon(let f): return favicons[f.key] != nil ? "favicon" : f.monogram == nil ? "folder" : "monogram"
        case .lucide(let name, _): return LucideIcons.svg(named: name) == nil ? "lucide (unknown name: folder-code)" : "lucide"
        case .monogram: return "monogram (set in T3)"
        case .emoji: return "emoji"
        }
    }

    /// The store whose sockets ask T3 for favicons (`Store.start`).
    @ObservationIgnored weak var store: Store?
    @ObservationIgnored private var lucideLoading = Set<String>()
    @ObservationIgnored private var faviconLoading = Set<String>()
    @ObservationIgnored private var checked: [String: Date] = [:]
    /// T3's revision of each favicon shown: the last part of its address.
    @ObservationIgnored private var revisions: [String: String] = [:]

    nonisolated static let recheckAfter: TimeInterval = 30 * 60
    /// T3's `PROJECT_FAVICON_FALLBACK_MARKER`: the project has no favicon.
    nonisolated static let missing = "project-favicon-missing"

    func load(_ look: ProjectIcon.Look) async {
        switch look {
        case .lucide(let name, _): await loadLucide(name)
        case .favicon(let favicon):
            if favicon.monogram == nil { await loadLucide(LucideIcons.fallback) }
            await loadFavicon(favicon)
        case .monogram, .emoji: break
        }
    }

    private func loadLucide(_ name: String) async {
        guard lucide[name] == nil, !lucideLoading.contains(name) else { return }
        lucideLoading.insert(name)
        defer { lucideLoading.remove(name) }
        let bitmap = await Task.detached(priority: .userInitiated) {
            (LucideIcons.svg(named: name) ?? LucideIcons.svg(named: LucideIcons.fallback)).flatMap { Bitmap.render(svg: $0) }
        }.value
        guard let bitmap else { return }
        let image = bitmap.image
        image.isTemplate = true
        lucide[name] = image
    }

    private func loadFavicon(_ favicon: ProjectIcon.Favicon) async {
        let key = favicon.key
        guard !favicon.workspaceRoot.isEmpty, !faviconLoading.contains(key) else { return }
        if let at = checked[key], Date().timeIntervalSince(at) < Self.recheckAfter { return }
        faviconLoading.insert(key)
        defer { faviconLoading.remove(key) }
        let file = Self.cacheFile(key)
        if revisions[key] == nil, let cached = await Task.detached(priority: .userInitiated, operation: { Bitmap.readCache(file) }).value {
            revisions[key] = cached.revision
            if let bitmap = cached.bitmap { favicons[key] = bitmap.image }
        }
        guard !Store.demo, let store else { return }
        let request: FaviconRequest
        switch await store.projectFavicon(favicon) {
        case nil: return // not connected to that machine: the cached icon stays, the next showing asks
        case .absent(let said)?:
            // T3 shows the monogram when the server has no favicon or can not make the address.
            favicons[key] = nil
            checked[key] = Date()
            if said, !Store.readOnly {
                revisions[key] = Self.missing
                Task.detached(priority: .utility) { Bitmap.writeCache(file, revision: Self.missing, bitmap: nil) }
            }
            return
        case .url(let r)?: request = r
        }
        if request.revision == revisions[key], favicons[key] != nil { checked[key] = Date(); return }
        // A signed address can expire between the answer and the load: one fresh one, as T3.
        var bitmap = await Task.detached(priority: .userInitiated) { await Bitmap.fetch(request) }.value
        if bitmap == nil, case .url(let again)? = await store.projectFavicon(favicon) {
            bitmap = await Task.detached(priority: .userInitiated) { await Bitmap.fetch(again) }.value
        }
        checked[key] = Date()
        guard let bitmap else { favicons[key] = nil; return }
        favicons[key] = bitmap.image
        revisions[key] = request.revision
        if !Store.readOnly { Task.detached(priority: .utility) { Bitmap.writeCache(file, revision: request.revision, bitmap: bitmap) } }
    }

    nonisolated private static func cacheFile(_ key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches.appendingPathComponent(Bundle.main.bundleIdentifier ?? "dev.t3notch.app")
            .appendingPathComponent("project-icons").appendingPathComponent(digest)
    }
}

/// Where T3 serves a project's favicon, and its revision (the address's last part).
struct FaviconRequest: Sendable {
    let url: URL
    let token: String?
    let revision: String
}

/// T3's answer for a project's favicon.
enum FaviconAnswer: Sendable {
    case url(FaviconRequest)
    /// No favicon. `said`: T3 answered so (`project-favicon-missing`), not with an error such
    /// as a folder that is gone.
    case absent(said: Bool)
}

extension Store {
    /// T3's `assets.createUrl` for a project's favicon (`project-favicon`, read scope). Nil:
    /// not connected to the project's machine.
    func projectFavicon(_ favicon: ProjectIcon.Favicon) async -> FaviconAnswer? {
        guard let rpc = rpc(for: favicon.environmentId), let (base, token) = http(for: favicon.environmentId) else { return nil }
        var resource: [String: JSON] = ["_tag": .string("project-favicon"), "cwd": .string(favicon.workspaceRoot)]
        if let path = favicon.path { resource["path"] = .string(path) }
        guard let result = try? await rpc.call("assets.createUrl", ["resource": .object(resource)]),
              let relative = result["relativeUrl"].string, let url = URL(string: relative, relativeTo: base) else {
            return rpc.isOpen ? .absent(said: false) : nil
        }
        if url.lastPathComponent == ProjectIcons.missing { return .absent(said: true) }
        return .url(FaviconRequest(url: url.absoluteURL, token: token, revision: url.lastPathComponent))
    }
}

/// A drawn icon at twice its 14-point size, made and written off the main thread.
struct Bitmap: @unchecked Sendable {
    let cg: CGImage
    static let pixels = 28

    @MainActor var image: NSImage { NSImage(cgImage: cg, size: NSSize(width: 14, height: 14)) }

    /// Draws an image (SVG, PNG, ICO, ICNS...) to fit the square, centred.
    static func render(_ image: NSImage) -> Bitmap? {
        let side = CGFloat(pixels)
        guard let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let size = image.size.width > 0 && image.size.height > 0 ? image.size : NSSize(width: 1, height: 1)
        let scale = min(side / size.width, side / size.height)
        let w = size.width * scale, h = size.height * scale
        ctx.interpolationQuality = .high
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        image.draw(in: NSRect(x: (side - w) / 2, y: (side - h) / 2, width: w, height: h))
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage().map(Bitmap.init(cg:))
    }

    static func render(svg: String) -> Bitmap? {
        NSImage(data: Data(svg.utf8)).flatMap(render)
    }

    static func fetch(_ request: FaviconRequest) async -> Bitmap? {
        var r = URLRequest(url: request.url, timeoutInterval: 15)
        if let token = request.token { r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        guard let (data, response) = try? await URLSession.shared.data(for: r),
              (response as? HTTPURLResponse)?.statusCode == 200, let image = NSImage(data: data) else { return nil }
        return render(image)
    }

    /// The cached favicon and its revision. The revision alone: T3 said there is none.
    static func readCache(_ file: URL) -> (revision: String, bitmap: Bitmap?)? {
        guard let revision = try? String(contentsOf: file.appendingPathExtension("rev"), encoding: .utf8) else { return nil }
        let bitmap = (try? Data(contentsOf: file.appendingPathExtension("png")))
            .flatMap { NSBitmapImageRep(data: $0)?.cgImage }.map(Bitmap.init(cg:))
        return (revision, bitmap)
    }

    static func writeCache(_ file: URL, revision: String, bitmap: Bitmap?) {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let png = file.appendingPathExtension("png")
        if let bitmap, let data = NSBitmapImageRep(cgImage: bitmap.cg).representation(using: .png, properties: [:]) {
            try? data.write(to: png, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: png)
        }
        try? Data(revision.utf8).write(to: file.appendingPathExtension("rev"), options: .atomic)
    }
}

/// The Lucide icons T3 Code ships (`LucideIcons.swift`, made by `scripts/lucide-icons.mjs`), by
/// T3's name for them, such as "house" or "building-2".
enum LucideIcons {
    /// T3's icon for a project with nothing else to show, and for an unknown icon name.
    static let fallback = "folder-code"

    /// The table read once, on the first icon asked for (off the main thread).
    private static let byExport: [Substring: Substring] = {
        var out: [Substring: Substring] = [:]
        for line in table.split(separator: "\n") {
            guard let bar = line.firstIndex(of: "|") else { continue }
            let markup = line[line.index(after: bar)...]
            for name in line[..<bar].split(separator: " ") { out[name] = markup }
        }
        return out
    }()

    /// The whole svg for a name, drawn black for a template image. T3 resolves a name by its
    /// export name (`lucideIconByName`): "building-2" is `Building2`, and old names still work.
    nonisolated static func svg(named name: String) -> String? {
        var export = name.split(separator: "-").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
        if byExport[Substring(export)] == nil, export.hasPrefix("Lucide") { export.removeFirst(6) }
        if byExport[Substring(export)] == nil, export.hasSuffix("Icon") { export.removeLast(4) }
        guard let markup = byExport[Substring(export)] else { return nil }
        return #"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="black" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">"#
            + markup + "</svg>"
    }
}
