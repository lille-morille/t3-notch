import Foundation

/// T3's composer formats, ported so a reference typed in the island reaches the agent as one
/// typed in T3. Each reference is text in the message: T3 keeps no other record of a file, a
/// skill or a model. A chat or a machine also has a record in `command.context`
/// (see `Store.contextRecords`). The sources:
/// - `packages/shared/src/composerTrigger.ts`: the trigger and the file link
/// - `packages/shared/src/composerInlineTokens.ts`: the tokens T3's field shows as chips
/// - `packages/shared/src/composerContextReferences.ts`: context ids, labels and links
enum ComposerSyntax {

    // MARK: The trigger

    /// What the word before the caret asks for: `@` a file, project, chat, machine or model,
    /// `$` a skill, `/` a command.
    struct Trigger: Equatable {
        enum Kind: Equatable { case path, skill, slash }
        var kind: Kind
        var query: String
        /// The word, in UTF-16 units of the draft text. A pick replaces it.
        var range: NSRange
        /// The word starts the message. T3 offers an agent's own commands only there.
        var atPromptStart: Bool { range.location == 0 }
    }

    /// T3's `detectComposerTrigger`, without `#` (pull requests are not built here).
    static func trigger(in text: String, caret: Int) -> Trigger? {
        let s = text as NSString
        let cursor = min(max(caret, 0), s.length)
        var start = cursor
        while start > 0, !isSpace(s.character(at: start - 1)) { start -= 1 }
        let token = s.substring(with: NSRange(location: start, length: cursor - start))
        let range = NSRange(location: start, length: cursor - start)
        if token.hasPrefix("/") {
            // A second slash makes the word a path (`/src/a.ts`), also after the caret.
            var end = cursor
            while end < s.length, !isSpace(s.character(at: end)) { end += 1 }
            let word = s.substring(with: NSRange(location: start + 1, length: end - start - 1))
            if word.contains("/") || word.contains("\\") { return nil }
            return Trigger(kind: .slash, query: String(token.dropFirst()), range: range)
        }
        if let first = token.unicodeScalars.first, first.properties.generalCategory == .currencySymbol {
            let query = String(token.unicodeScalars.dropFirst())
            if isCurrencyAmount(query) { return nil } // `$5`, `€9.99`, `$10k` are money
            return Trigger(kind: .skill, query: query, range: range)
        }
        if token.hasPrefix("@") { return Trigger(kind: .path, query: String(token.dropFirst()), range: range) }
        return nil
    }

    /// T3's `isCurrencyAmountQuery`.
    static func isCurrencyAmount(_ query: String) -> Bool {
        query.range(of: #"^\.?[0-9][0-9,._]*(?:[kKmMbBtT]|[eE][0-9]+)?[.,;:!?)]*$"#, options: .regularExpression) != nil
    }

    static func isSpace(_ unit: unichar) -> Bool {
        guard let scalar = Unicode.Scalar(unit) else { return false }
        return CharacterSet.whitespacesAndNewlines.contains(scalar)
    }

    // MARK: What a pick writes

    /// T3's `serializeComposerFileLink`: `[name](path)`. The path is relative to the chat's
    /// folder, or absolute for a project.
    static func fileLink(_ path: String) -> String {
        let base = path.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? path
        let destination = encodeDestination(path)
        return "[\(escapeLabel(base))](\(needsDotSlash(path) ? "./" + destination : destination))"
    }

    /// `model:<instance>/<slug>`, as T3's `formatComposerModelMention`.
    static func modelMention(instance: String, slug: String) -> String { "model:\(instance)/\(slug)" }

    /// `[label](t3-context://v1/<kind>/<id>)`, T3's `formatComposerContextReference`.
    static func contextLink(kind: String, contextId: String, label: String) -> String {
        "[\(contextLabel(label, kind: kind))](t3-context://v1/\(kind)/\(contextId))"
    }

    /// T3's `escapeMarkdownLinkLabel`.
    private static func escapeLabel(_ label: String) -> String {
        var out = ""
        for c in label {
            switch c {
            case "[": out += "&#91;"
            case "]": out += "&#93;"
            case "\\", "*", "_", "~", "&", "`", "<": out += "\\" + String(c)
            default: out.append(c)
            }
        }
        return out
    }

    private static func unescapeLabel(_ label: String) -> String {
        var out = label.replacingOccurrences(of: "&#91;", with: "[").replacingOccurrences(of: "&#93;", with: "]")
        out = out.replacingOccurrences(of: #"\\([\\*_~&`<])"#, with: "$1", options: .regularExpression)
        return out
    }

    /// T3's `encodeMarkdownLinkDestination`: JavaScript's `encodeURI`, then the characters a
    /// markdown link or a URL would read.
    static func encodeDestination(_ path: String) -> String {
        var allowed = CharacterSet.alphanumerics.intersection(CharacterSet(charactersIn: Unicode.Scalar(0)..<Unicode.Scalar(128)))
        allowed.insert(charactersIn: ";,/?:@&=+$-_.!~*'()#")
        let encoded = path.addingPercentEncoding(withAllowedCharacters: allowed) ?? path
        return encoded.replacingOccurrences(of: "(", with: "%28").replacingOccurrences(of: ")", with: "%29")
            .replacingOccurrences(of: "&", with: "%26").replacingOccurrences(of: "#", with: "%23")
            .replacingOccurrences(of: "?", with: "%3F").replacingOccurrences(of: "\\", with: "%5C")
    }

    /// T3 adds `./` to a relative path that would read as a URI scheme, or that its link
    /// parser does not take for a file (a bare folder name, such as `src`).
    private static func needsDotSlash(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/") else { return false }
        if path.range(of: #"^[a-z][a-z\d+.-]*:"#, options: [.regularExpression, .caseInsensitive]) != nil { return true }
        return !looksLikeRelativeFile(path)
    }

    /// The relative paths T3's `looksLikeFilePath` takes.
    private static func looksLikeRelativeFile(_ path: String) -> Bool {
        if path.range(of: #"^(~/|\.{1,2}/)"#, options: .regularExpression) != nil { return true }
        if extensionless.contains(path) { return true }
        let name = #"[\p{L}\p{M}\p{N}._$+@()\[\]-]+(?: +[\p{L}\p{M}\p{N}._$+@()\[\]-]+)*"#
        let filePath = "^(?:\(name)/)+(?:\(name)(?::\\d+(?::\\d+|-\\d+)?)?)?$"
        let fileName = #"^[\p{L}\p{M}\p{N}._$+()\[\]-]+(?: +[\p{L}\p{M}\p{N}._$+()\[\]-]+)*\.[\p{L}\p{M}\p{N}_-]+(?::\d+(?::\d+|-\d+)?)?$"#
        return path.range(of: filePath, options: .regularExpression) != nil
            || path.range(of: fileName, options: .regularExpression) != nil
    }

    /// T3's `EXTENSIONLESS_FILE_NAMES`.
    static let extensionless: Set<String> = [
        "Makefile", "makefile", "GNUmakefile", "Dockerfile", "Containerfile", "Justfile", "justfile", "Rakefile",
        "Gemfile", "Procfile", "Brewfile", "Caddyfile", "Vagrantfile", "Jenkinsfile", "Podfile", "Fastfile",
        "BUILD", "WORKSPACE", "LICENSE", "LICENCE", "COPYING", "NOTICE", "AUTHORS", "CONTRIBUTORS", "CHANGELOG",
        "README", "CODEOWNERS",
    ]

    // MARK: Context ids and labels

    /// T3's `toKindScopedComposerContextId`: `<kind>_<id>` when that is a plain id, else a
    /// slug of it and its hash.
    static func contextId(kind: String, id: String) -> String {
        let producer = kind + "_" + id
        if producer.range(of: "^[a-z0-9_-]{1,128}$", options: [.regularExpression, .caseInsensitive]) != nil { return producer }
        var slug = producer.replacingOccurrences(of: "[^a-zA-Z0-9_-]+", with: "-", options: .regularExpression)
        slug = slug.replacingOccurrences(of: "^-+|-+$", with: "", options: .regularExpression)
        slug = String(slug.prefix(48))
        return (slug.isEmpty ? "ctx" : slug) + "-" + fnv1a64(producer)
    }

    /// Two 32-bit FNV-1a hashes, over the UTF-16 units forward and backward.
    static func fnv1a64(_ value: String) -> String {
        let units = Array(value.utf16)
        var forward: UInt32 = 0x811c9dc5, reverse: UInt32 = 0x9dc5811c
        for i in units.indices {
            forward = (forward ^ UInt32(units[i])) &* 0x01000193
            reverse = (reverse ^ UInt32(units[units.count - 1 - i])) &* 0x01000193
        }
        return String(format: "%08x%08x", forward, reverse)
    }

    /// T3's `sanitizeComposerContextLabel`: no brackets, backslashes or line breaks, one
    /// space between words, at most 200 UTF-16 units.
    static func contextLabel(_ label: String, kind: String) -> String {
        var s = label.replacingOccurrences(of: "[\\[\\]\\\\\r\n]", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        let units = Array(s.utf16)
        if units.count > 200 {
            var end = 200
            if UTF16.isLeadSurrogate(units[end - 1]) { end -= 1 }
            s = String(decoding: units[..<end], as: UTF16.self)
        }
        return s.isEmpty ? kind : s
    }

    // MARK: The references in a text

    /// What the field shows as one chip.
    struct Token: Equatable {
        enum Kind: Equatable {
            case file(path: String)
            case context(kind: String, contextId: String)
            case skill(name: String)
            case model(instance: String, slug: String)
        }
        var kind: Kind
        /// The token's text in the draft, in UTF-16 units.
        var range: NSRange
        /// What the chip says.
        var label: String
    }

    /// The names the field knows for the destination chat: a `$name` is a skill chip only
    /// when the chat's agent has that skill, as in T3.
    struct Vocabulary: Equatable {
        /// Skill name → the name T3 shows.
        var skills: [String: String] = [:]
        /// `instance/slug` → the model's name.
        var models: [String: String] = [:]
        /// Paths the list knows as folders.
        var folders: Set<String> = []
    }

    private static let contextPattern = try! NSRegularExpression(
        pattern: #"(!?)\[([^\[\]\n]{0,512})\]\((t3-context://v1/([a-z][a-z0-9-]{0,39})/([A-Za-z0-9_-]{1,128}))\)"#)
    private static let filePattern = try! NSRegularExpression(pattern: #"\[([^\[\]\n]+)\]\(([^\s()]+)\)(?=\s)"#)
    private static let skillPattern = try! NSRegularExpression(
        pattern: #"(?<=^|\s)\p{Sc}(?![0-9][0-9_]*(?:[kKmMbBtT]|[eE][0-9]+)?(?:\s|$))(?=[a-zA-Z0-9:_-]*[a-zA-Z])([a-zA-Z0-9][a-zA-Z0-9:_-]*)(?=\s)"#)
    /// The same without the space after: for a chip that is in the field already.
    private static let looseFilePattern = try! NSRegularExpression(pattern: #"\[([^\[\]\n]+)\]\(([^\s()]+)\)"#)
    private static let looseSkillPattern = try! NSRegularExpression(
        pattern: #"(?<=^|\s)\p{Sc}(?![0-9][0-9_]*(?:[kKmMbBtT]|[eE][0-9]+)?(?:\s|$))(?=[a-zA-Z0-9:_-]*[a-zA-Z])([a-zA-Z0-9][a-zA-Z0-9:_-]*)(?![a-zA-Z0-9:_-])"#)
    /// T3's older file mention, `@path` or `@"a path"`, which its field still shows as a chip.
    private static let mentionPattern = try! NSRegularExpression(pattern: #"(?<=^|\s)@(?:"((?:\\.|[^"\\])*)"|([^\s@"]+))(?=\s)"#)
    private static let looseMentionPattern = try! NSRegularExpression(pattern: #"(?<=^|\s)@(?:"((?:\\.|[^"\\])*)"|([^\s@"]+))"#)
    /// What T3 leaves as text after an unquoted `@`: a package (`@scope/name`) or a decorator call.
    private static let scopedPackage = try! NSRegularExpression(pattern: #"^[a-z0-9][a-z0-9._-]*/[a-z0-9][a-z0-9._-]*(?:/[^\s@"]+)*$"#)
    private static let decoratorCall = try! NSRegularExpression(pattern: #"^[\p{ID_Start}_$][\p{ID_Continue}.$\u200c\u200d]*\("#)
    private static let modelPattern = try! NSRegularExpression(
        pattern: #"(?<![^\s,(\["'])model:([a-zA-Z][a-zA-Z0-9_-]*)/([^\s,"']+)"#)

    /// The chips in a text, in order and never overlapping. Like T3's field, a file or skill
    /// is a chip only with white space after it, which a pick always writes. `loose` drops
    /// that need, for chips the field has already: ⌫ on the space after a chip leaves it whole.
    static func tokens(in text: String, vocabulary: Vocabulary, loose: Bool = false) -> [Token] {
        let s = text as NSString
        let all = NSRange(location: 0, length: s.length)
        guard s.length > 0, text.contains("[") || text.contains("@") || text.contains("model:") || text.unicodeScalars.contains(where: {
            $0.properties.generalCategory == .currencySymbol
        }) else { return [] }
        var found: [Token] = []
        for m in contextPattern.matches(in: text, range: all) where m.range(at: 1).length == 0 {
            let kind = s.substring(with: m.range(at: 4)), id = s.substring(with: m.range(at: 5))
            // Pictures and what an app knows are the island's own chips, made when it sends.
            guard kind != "image", kind != "element" else { continue }
            let label = s.substring(with: m.range(at: 2))
            found.append(Token(kind: .context(kind: kind, contextId: id), range: m.range, label: label.isEmpty ? kind : label))
        }
        for m in (loose ? looseFilePattern : filePattern).matches(in: text, range: all) {
            let label = unescapeLabel(s.substring(with: m.range(at: 1)))
            let destination = s.substring(with: m.range(at: 2))
            guard !destination.hasPrefix("t3-context:"), let path = filePath(destination),
                  path.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) == label else { continue }
            found.append(Token(kind: .file(path: path), range: m.range, label: label))
        }
        for m in (loose ? looseMentionPattern : mentionPattern).matches(in: text, range: all) {
            let path: String
            if m.range(at: 1).location != NSNotFound {
                path = s.substring(with: m.range(at: 1)).replacingOccurrences(of: #"\\(["\\])"#, with: "$1", options: .regularExpression)
            } else {
                path = s.substring(with: m.range(at: 2))
                let whole = NSRange(location: 0, length: (path as NSString).length)
                if scopedPackage.firstMatch(in: path, range: whole) != nil || decoratorCall.firstMatch(in: path, range: whole) != nil { continue }
            }
            guard !path.isEmpty else { continue }
            let name = path.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? path
            found.append(Token(kind: .file(path: path), range: m.range, label: name.isEmpty ? path : name))
        }
        for m in (loose ? looseSkillPattern : skillPattern).matches(in: text, range: all) {
            let name = s.substring(with: m.range(at: 1))
            guard let shown = vocabulary.skills[name] else { continue }
            found.append(Token(kind: .skill(name: name), range: m.range, label: shown))
        }
        for m in modelPattern.matches(in: text, range: all) {
            let instance = s.substring(with: m.range(at: 1)), slug = s.substring(with: m.range(at: 2))
            guard let name = vocabulary.models[instance + "/" + slug] else { continue }
            found.append(Token(kind: .model(instance: instance, slug: slug), range: m.range, label: name))
        }
        found.sort { $0.range.location < $1.range.location }
        var kept: [Token] = []
        for token in found where kept.last.map({ NSMaxRange($0.range) <= token.range.location }) ?? true {
            kept.append(token)
        }
        return kept
    }

    /// The path a file link names: decoded, with the `./` that `fileLink` adds taken off.
    /// Nil for a web or other external link.
    private static func filePath(_ destination: String) -> String? {
        let decoded = destination.removingPercentEncoding ?? destination
        if let scheme = decoded.range(of: #"^[A-Za-z][A-Za-z0-9+.-]*:"#, options: .regularExpression) {
            let rest = decoded[scheme.upperBound...]
            if rest.hasPrefix("//") || rest.range(of: #"^\d+(?::\d+|-\d+)?$"#, options: .regularExpression) == nil { return nil }
        }
        if destination.hasPrefix("./") {
            let bare = String(decoded.dropFirst(2))
            if needsDotSlash(bare), encodeDestination(bare) == String(destination.dropFirst(2)) { return bare }
        }
        return decoded
    }
}
