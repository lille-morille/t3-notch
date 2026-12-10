import Foundation

/// A model and effort for a new chat, from the user's routing rules (`NewChatOptions.ruleModels`).
public struct NewChatModel: Sendable, Codable, Equatable {
    public var instanceId: String
    public var slug: String
    public var name: String
    /// The server's short name ("Opus 5.5"), for the card.
    public var shortName: String?
    /// The model's reasoning option (its id, such as `effort`), the value and its label.
    public var optionId: String?
    public var effort: String?
    public var effortLabel: String?

    public init(instanceId: String, slug: String, name: String, shortName: String? = nil, optionId: String? = nil,
                effort: String? = nil, effortLabel: String? = nil) {
        self.instanceId = instanceId; self.slug = slug; self.name = name; self.shortName = shortName
        self.optionId = optionId; self.effort = effort; self.effortLabel = effortLabel
    }

    /// As `orchestration.launchThread` takes it.
    public var selection: JSON {
        var o: [String: JSON] = ["instanceId": .string(instanceId), "model": .string(slug)]
        if let optionId, let effort { o["options"] = [["id": .string(optionId), "value": .string(effort)]] }
        return .object(o)
    }
    /// For the model's option line: "Opus 5.5, high effort".
    public var label: String { effortLabel.map { "\(name), \($0.lowercased()) effort" } ?? name }
    /// For the card: "Opus 5.5 · High".
    public var short: String { effortLabel.map { "\(shortName ?? name) · \($0)" } ?? shortName ?? name }
}

/// New chats as routing options: the projects the user's routing rules name, each with the models
/// the rules name.
public enum NewChatOptions {
    /// At most this many projects go to the decision model as new chats.
    public static let maxProjects = 8
    /// At most this many models (with an effort) the rules name, and new-chat options in all.
    public static let maxRuleModels = 3
    public static let maxOptions = 16

    /// The rules name this project title as a whole word. A regular expression each, so the
    /// store keeps the answers per title until the rules change (`rulesNameCache`).
    public static func rulesName(_ title: String, rules: String) -> Bool {
        !title.isEmpty && rules.range(of: "\\b\(NSRegularExpression.escapedPattern(for: title))\\b",
                                      options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// The models the rules name, from the providers `server.getConfig` gave. A model counts
    /// when its name, short name, slug or an alias is in the rules as a whole word; an effort
    /// when the same sentence says "<effort> effort" (or "effort <effort>"). Only ready providers
    /// and models that are not legacy. At most `maxRuleModels`.
    public static func ruleModels(_ providers: [JSON], rules: String) -> [NewChatModel] {
        func esc(_ s: String) -> String { NSRegularExpression.escapedPattern(for: s) }
        func has(_ text: String, _ pattern: String) -> Bool {
            text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
        func word(_ w: String) -> String { "(?<![\\w.-])\(esc(w))(?![\\w.-])" }
        // Sentences: a dot between digits ("5.5") does not end one; a dot after one does ("Opus 5.5.").
        let sentences = rules.components(separatedBy: CharacterSet(charactersIn: ";\n"))
            .flatMap { $0.replacingOccurrences(of: "\\.(?!\\d)|(?<!\\d)\\.", with: "\u{1E}", options: .regularExpression)
                .components(separatedBy: "\u{1E}") }
        var out: [NewChatModel] = []
        var seen = Set<String>()
        for p in providers where p["enabled"].bool != false && (p["status"].string ?? "ready") == "ready" {
            guard let instance = p["instanceId"].string else { continue }
            for m in p["models"].array ?? [] {
                guard let slug = m["slug"].string, m["isLegacy"].bool != true, m["isUnavailable"].bool != true,
                      !seen.contains(slug) else { continue }
                let name = m["name"].string ?? slug
                let words = ([name, m["shortName"].string ?? "", slug] + (m["aliases"].array?.compactMap(\.string) ?? []))
                    .filter { !$0.isEmpty }
                let mine = sentences.filter { s in words.contains { has(s, word($0)) } }
                guard !mine.isEmpty else { continue }
                seen.insert(slug)
                let option = m["capabilities"]["optionDescriptors"].array?.first { d in
                    d["type"].string == "select"
                        && (d["role"].string == "reasoning" || ["effort", "reasoningEffort", "thought_level"].contains(d["id"].string ?? ""))
                }
                let efforts = (option?["options"].array ?? []).filter { c in
                    [c["id"].string, c["label"].string].compactMap { $0 }.contains { w in
                        mine.contains { has($0, "\\b\(esc(w))\\s+(reasoning\\s+)?effort\\b|\\beffort[: ]+\(esc(w))\\b") }
                    }
                }
                let base = NewChatModel(instanceId: instance, slug: slug, name: name, shortName: m["shortName"].string)
                if efforts.isEmpty { out.append(base) }
                for c in efforts {
                    var v = base
                    v.optionId = option?["id"].string
                    v.effort = c["id"].string
                    v.effortLabel = c["label"].string ?? c["id"].string
                    out.append(v)
                }
            }
        }
        return Array(out.prefix(maxRuleModels))
    }

    /// The model, when this environment's server still offers it with that effort; else nil, and
    /// the new chat gets the project's default.
    public static func offered(_ m: NewChatModel, in providers: [JSON]) -> NewChatModel? {
        guard let p = providers.first(where: { $0["instanceId"].string == m.instanceId }),
              p["enabled"].bool != false, (p["status"].string ?? "ready") == "ready",
              let model = p["models"].array?.first(where: { $0["slug"].string == m.slug }),
              model["isUnavailable"].bool != true else { return nil }
        guard let optionId = m.optionId, let effort = m.effort else { return m }
        let option = model["capabilities"]["optionDescriptors"].array?.first { $0["id"].string == optionId }
        return option?["options"].array?.contains(where: { $0["id"].string == effort }) == true ? m : nil
    }

    /// The projects (new-chat key and name, most recent first) as new chats for routing: the ones
    /// the rules name as a whole word, at most `maxProjects`. Rules that ask for a new chat
    /// say in which project. Other projects stay out: a chat's own project as a new chat takes
    /// scores from that chat.
    ///
    /// When the rules name models (`ruleModels`), each project also gets one option per model,
    /// keyed `<new-chat key>~<n>`, after the one with the project's default model. The answer
    /// folds them back into one place and keeps the model (`RouteAnswer.foldingModels`).
    public static func make(_ projects: [(key: String, title: String)], rules: String,
                                          names: ((String) -> Bool)? = nil,
                                          models: (String) -> [NewChatModel] = { _ in [] }) -> [RouteChat] {
        let named = projects.filter { p in names?(p.title) ?? rulesName(p.title, rules: rules) }.prefix(maxProjects)
        var out = named.map { RouteChat(key: $0.key, title: $0.title, isNew: true) }
        for (n, p) in named.enumerated() {
            for (i, m) in models(p.key).enumerated() where out.count < maxOptions {
                out[n].defaultModel = true
                out.append(RouteChat(key: p.key + String(ChatKey.modelMark) + String(i), title: p.title, isNew: true, model: m))
            }
        }
        return out
    }
}
