import SwiftUI

/// A chat in the ⌘K list, laid out like T3's sidebar row
/// (`apps/web/src/components/sidebar/SidebarThreadRow.tsx`):
/// 1. project icon, pin, project name, and the status, a check for a finished chat not seen
///    yet, or the time since the last activity
/// 2. title, with the provider glyph at the end when there is no third line
/// 3. branch, or the machine for chats without a project, with the provider glyph
///
/// A chat on a linked environment also names that machine on line 1, as T3's sidebar does.
/// A row for a new chat in a project (`Store.newChatRow`) has the project on line 1 with a
/// plus in place of the time, and "New chat" on line 2.
///
/// In the new-chat picker (⌘N) that row is a project, as in T3's "New thread in..." list
/// (`CommandPaletteProjectItems.tsx`): the project on line 1, and on line 2 "Current" for the
/// project of the chat in view, the linked machine and the folder.
struct ThreadRow: View {
    let thread: JSON
    let project: JSON?
    let now: Date
    /// When the island last showed this chat, for the check mark (`Store.finishedUnseen`).
    var shownAt: Double? = nil

    var body: some View {
        if thread["projectRow"].bool == true { projectBody } else { chatBody }
    }

    private var projectBody: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                projectIcon
                Text(project?["title"].string ?? "No project")
                    .font(.system(size: 13, weight: .medium)).lineLimit(1)
                Spacer(minLength: 6)
                // Routing is sure the new chat belongs here (the router's sure mark).
                if thread["sure"].bool == true {
                    Image(systemName: "arrow.turn.down.right").font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.tint).transition(.opacity)
                }
            }
            .frame(height: 18)
            HStack(spacing: 4) {
                if thread["current"].bool == true {
                    Text("Current").fixedSize()
                    Text("·")
                }
                if let machine = linkedMachine {
                    Label(machine, systemImage: "server.rack").labelStyle(.titleAndIcon).lineLimit(1).fixedSize()
                    Text("·")
                }
                Text(thread["title"].string ?? "").lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 6)
            }
            .font(.system(size: 12)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
    }

    private var chatBody: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                projectIcon
                if !thread["pinnedAt"].isNull {
                    Image(systemName: "pin.fill").font(.system(size: 9)).foregroundStyle(.tertiary)
                }
                Text(Self.marked(project?["title"].string ?? "No project", thread["hlProject"], bright: true))
                    .font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                if let machine = linkedMachine {
                    Label(machine, systemImage: "server.rack")
                        .labelStyle(.titleAndIcon)
                        .font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Capsule().fill(.white.opacity(0.08)))
                        .lineLimit(1).fixedSize()
                }
                Spacer(minLength: 6)
                trailingStatus
            }
            .frame(height: 18)
            HStack(spacing: 6) {
                Text(Self.marked(thread["title"].string ?? "Untitled", thread["hlTitle"], bright: false))
                    .font(.system(size: 13, weight: .medium)).lineLimit(1)
                    .foregroundStyle(isNewChat ? .secondary : .primary)
                Spacer(minLength: 6)
                if metaText == nil, !isNewChat { providerGlyph }
            }
            if let meta = metaText {
                HStack(spacing: 6) {
                    Image(systemName: branch != nil ? "arrow.triangle.branch" : "laptopcomputer")
                        .font(.system(size: 10))
                    Text(meta).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 6)
                    providerGlyph
                }
                .font(.system(size: 12)).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
    }

    // MARK: Pieces

    /// T3's icon for the project (`ProjectIcon`).
    private var projectIcon: some View { ProjectIcon(project: project) }

    @ViewBuilder private var trailingStatus: some View {
        if isNewChat {
            Image(systemName: "plus").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
        } else if let (label, color) = status {
            HStack(spacing: 3) {
                // The request is a child chat's (`ChildWaits`): a branch, and how many when more than one.
                if Store.waitsViaChild(thread) {
                    Image(systemName: "arrow.triangle.branch").font(.system(size: 10, weight: .semibold))
                    if let n = thread[ChildWaits.countField].double, n > 1 { Text("\(Int(n))").monospacedDigit() }
                }
                Text(label)
            }
            .font(.system(size: 12, weight: .medium)).foregroundStyle(color)
        } else if Store.finishedUnseen(thread, shownAt: shownAt) {
            // T3's "Done" in place of the time: a calm check, no word.
            Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                .accessibilityLabel("Done, not seen")
        } else if let ms = Store.activityMs(thread) {
            Text(Self.elapsed(since: ms, now: now)).font(.system(size: 12)).monospacedDigit()
                .foregroundStyle(.secondary)
        }
    }

    /// The chat's state in T3's words and colours (`Store.chatState`, the one rule).
    var status: (String, Color)? { Store.chatState(thread)?.label }

    /// T3's dark-theme indigo-300 and amber-300.
    static let indigo = Color(red: 0.65, green: 0.71, blue: 0.99)
    static let amber = Color(red: 0.99, green: 0.83, blue: 0.30)

    private var branch: String? { thread["branch"].string }

    private var isNewChat: Bool { thread["newChat"].bool == true }

    /// The linked environment the chat runs on; nil for chats on this Mac.
    private var linkedMachine: String? { thread["environmentLabel"].string }

    /// T3's "No project" is a scratch workspace under ~/.t3/scratch.
    private var isScratch: Bool {
        project == nil || (project?["workspaceRoot"].string ?? "").hasSuffix("/.t3/scratch")
    }

    /// The branch, or for a scratch chat, the machine it runs on.
    private var metaText: String? {
        if let branch { return branch }
        return isScratch ? (linkedMachine ?? Self.machineName) : nil
    }

    @ViewBuilder var providerGlyph: some View {
        let provider = (thread["providerInstanceId"].string ?? "").lowercased()
        if provider.contains("claude") {
            Image(systemName: "asterisk").font(.system(size: 12, weight: .bold)).foregroundStyle(.orange)
        } else if provider.contains("codex") {
            Image(systemName: "hexagon").font(.system(size: 11)).foregroundStyle(.secondary)
        } else {
            Image(systemName: "cpu").font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }

    // MARK: Helpers

    /// The text with the letters the ⌘K search matched set apart (`hlTitle`, `hlProject`:
    /// character ranges as pairs): bold in the title, and also bright in the dim project name.
    static func marked(_ text: String, _ ranges: JSON, bright: Bool) -> AttributedString {
        var a = AttributedString(text)
        guard let pairs = ranges.array, !pairs.isEmpty else { return a }
        let count = a.characters.count
        for pair in pairs {
            guard let lo = pair.array?.first?.double.map(Int.init), let hi = pair.array?.last?.double.map(Int.init),
                  lo >= 0, lo < hi, hi <= count else { continue }
            let start = a.characters.index(a.startIndex, offsetBy: lo)
            let end = a.characters.index(start, offsetBy: hi - lo)
            a[start..<end].font = .system(size: bright ? 12 : 13, weight: .bold)
            if bright { a[start..<end].foregroundColor = .primary }
        }
        return a
    }

    private static let machineName = Host.current().localizedName ?? "This Mac"

    /// T3's `formatElapsedDurationLabel`: just now, 12s, 5m, 3h, 2d.
    static func elapsed(since ms: Double, now: Date) -> String {
        let seconds = Int((now.timeIntervalSince1970 * 1000 - ms) / 1000)
        if seconds < 5 { return "just now" }
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3600 { return "\(seconds / 60)m" }
        if seconds < 86_400 { return "\(seconds / 3600)h" }
        return "\(seconds / 86_400)d"
    }
}

extension Store.ChatState {
    /// The row's words and colour, as T3's sidebar.
    var label: (String, Color) {
        switch self {
        case .approval: ("Pending Approval", ThreadRow.amber)
        case .input: ("Awaiting Input", ThreadRow.indigo)
        case .request: ("Guest Request", .secondary)
        case .waiting: ("Waiting", .secondary)
        case .preparing: ("Setting up", .blue)
        case .working: ("Working", .blue)
        case .limited: ("Limited", .orange)
        case .failed: ("Failed", .red)
        }
    }
}
