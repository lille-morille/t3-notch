import Foundation

/// The settings of T3's own window (`client-settings.json` in T3's state folder), for the few
/// the island follows. A missing file or key means T3's default. The file is read again only
/// when it changes.
@MainActor
enum T3ClientSettings {
    static let file = T3Runtime.home.appendingPathComponent("userdata/client-settings.json")
    private static var cached: (modified: Date, settings: JSON)?

    /// Skills also show in the `/` list, as `/skill:name`. On by default.
    static var showSkillsInSlashMenu: Bool { read()["showSkillsInSlashMenu"].bool ?? true }

    private static func read() -> JSON {
        guard let modified = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date else {
            return .object([:])
        }
        if let cached, cached.modified == modified { return cached.settings }
        let settings = (try? Data(contentsOf: file)).flatMap { try? JSON.parse($0) } ?? .object([:])
        cached = (modified, settings)
        return settings
    }
}
