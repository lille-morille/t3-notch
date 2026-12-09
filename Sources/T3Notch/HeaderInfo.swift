import SwiftUI

/// What the island's top row shows beside the notch. A hidden dev switch, read at launch: the
/// defaults key `headerInfo` (`defaults write <bundle id> headerInfo b`), or the launch argument
/// `-headerInfo b`. There is no setting for it in the app.
///
/// - a: as before: the chat's title in the left wing, its state and agent in the right wing.
/// - b: the other chats by state (`HeaderCounts`) in the right wing of the peek; open, in the
///   left wing, with the title on its own line.
/// - c: facts about this chat (`HeaderFacts`): its model, and its turn's time or the age of
///   its last reply. Right wing in the peek; open, the left wing, with the title on its own line.
/// - d: the chat's project in the left wing, the counts of b after it open and in the right
///   wing in the peek. The title is always on its own line, without the project.
enum HeaderInfo: String, CaseIterable {
    case a, b, c, d

    @MainActor static var current = HeaderInfo(rawValue: UserDefaults.standard.string(forKey: "headerInfo") ?? "") ?? .a
}

/// The other chats by state: a glyph of the status dot and a number for each state that has a
/// chat. A click opens the list of chats; hover says what the number counts.
struct HeaderCounts: View {
    let store: Store
    var onTap: () -> Void
    var onHover: (Bool) -> Void

    var body: some View {
        // Its own view: it reads every chat, so only it draws again when one changes.
        let c = store.otherCounts()
        let slots: [(Store.Indicator, Int, String)] = [
            (.needsYou, c.approve, c.approve == 1 ? "1 other chat waits for approval" : "\(c.approve) other chats wait for approval"),
            (.awaitingInput, c.question, c.question == 1 ? "1 other chat asks a question" : "\(c.question) other chats ask a question"),
            (.failed, c.failed, c.failed == 1 ? "1 other chat failed" : "\(c.failed) other chats failed"),
            (.running, c.working, c.working == 1 ? "1 other chat works" : "\(c.working) other chats work"),
            (.done, c.done, c.done == 1 ? "1 other chat is done, not seen" : "\(c.done) other chats are done, not seen"),
        ]
        HStack(spacing: 8) {
            ForEach(slots.filter { $0.1 > 0 }, id: \.2) { indicator, n, words in
                Button(action: onTap) {
                    HStack(spacing: 3) {
                        StatusDotGlyph(indicator: indicator, animate: false)
                        Text(n > 99 ? "99+" : "\(n)")
                            .font(.system(size: 12, weight: .medium)).monospacedDigit()
                            .foregroundStyle(.secondary)
                            // Two digits wide, so a number that changes moves nothing.
                            .frame(minWidth: 15, alignment: .leading)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(words)
                .accessibilityLabel(words)
                .transition(.blurReplace)
            }
        }
        .onHover(perform: onHover)
        .animation(Motion.content, value: c)
    }
}

/// Facts about the focused chat: its model's name and, while a turn runs, the turn's time; when
/// it is done, the age of its last reply. Then its agent's glyph.
struct HeaderFacts: View {
    let store: Store
    let thread: JSON
    /// The model names of the chat's server, by "instance/slug" (`ComposerSyntax.Vocabulary`).
    let models: [String: String]

    var body: some View {
        let row = ThreadRow(thread: thread, project: nil, now: Date())
        HStack(spacing: 7) {
            if let name = modelName {
                Text(name).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                    .help("Model")
            }
            if let since = store.nowLine?.since {
                RunClock(since: since).font(.system(size: 12)).foregroundStyle(.secondary)
                    .help("This turn has worked so long")
            } else if let ended = thread["latestRunCompletedAt"].epochMs {
                // The age, from the island's own redraws: it shows only while the island does.
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    Text(ThreadRow.elapsed(since: ended, now: context.date))
                        .font(.system(size: 12)).monospacedDigit().foregroundStyle(.secondary)
                }
                .help("The last reply came this long ago")
            }
            row.providerGlyph
        }
    }

    /// T3's name for the chat's model, without the provider's name that the glyph already
    /// shows ("Claude Opus 5.5" beside the Claude glyph is "Opus 5.5"). Nil until the server's
    /// models are loaded, which the island does when it opens.
    private var modelName: String? {
        guard let inst = thread["modelSelection"]["instanceId"].string, let slug = thread["modelSelection"]["model"].string,
              let name = models[inst + "/" + slug] else { return nil }
        let provider = (thread["providerInstanceId"].string ?? inst).lowercased()
        for word in ["Claude ", "Codex "] where provider.contains(word.trimmingCharacters(in: .whitespaces).lowercased()) && name.hasPrefix(word) {
            return String(name.dropFirst(word.count))
        }
        return name
    }
}

/// The focused chat's project: T3's icon and its name.
struct HeaderProject: View {
    let project: JSON?
    let title: String

    var body: some View {
        HStack(spacing: 6) {
            ProjectIcon(project: project)
            Text(title).font(.callout).foregroundStyle(.secondary).lineLimit(1)
        }
        .help("Project")
    }
}
