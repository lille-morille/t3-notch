import SwiftUI

/// The other chats by state, in the island's top row: a glyph of the status dot and a number
/// for each state that has a chat. A click opens the list of chats; hover says what the number
/// counts.
struct HeaderCounts: View {
    let store: Store
    /// The waiting chat the elsewhere row names: once is enough.
    var leaving: String?
    var onTap: () -> Void
    var onHover: (Bool) -> Void

    /// The counts it drew last, for `--ear-check`.
    @MainActor static var shownForCheck: Store.ChatCounts?

    var body: some View {
        // Its own view: it reads every chat, so only it draws again when one changes.
        let c = store.otherCounts(leaving: leaving)
        let slots: [(Store.Indicator, Int, String)] = [
            (.needsYou, c.approve, c.approve == 1 ? "1 other chat waits for approval" : "\(c.approve) other chats wait for approval"),
            (.awaitingInput, c.question, c.question == 1 ? "1 other chat asks a question" : "\(c.question) other chats ask a question"),
            (.failed, c.failed, c.failed == 1 ? "1 other chat failed" : "\(c.failed) other chats failed"),
            (.running, c.working, c.working == 1 ? "1 other chat works" : "\(c.working) other chats work"),
            (.done, c.done, c.done == 1 ? "1 other chat is done, not seen" : "\(c.done) other chats are done, not seen"),
        ]
        HStack(spacing: 8) {
            ForEach(slots.filter { $0.1 > 0 }, id: \.0) { indicator, n, words in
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
        .onAppear { if ShapeProbe.on { Self.shownForCheck = c } }
        .onChange(of: c) { if ShapeProbe.on { Self.shownForCheck = c } }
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
