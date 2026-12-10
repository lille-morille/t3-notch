import SwiftUI

/// What the chat list needs besides its rows: the search, the highlighted row, and the
/// pointer. The island has one; select mode's comment card has its own.
@Observable
@MainActor
final class PickerState {
    var query = "" {
        // A new search on the projects ranks by the newest routing result (`offer`); on the
        // chats, by a prior that came while the user typed (`offerPrior`).
        didSet {
            guard query != oldValue else { return }
            if projects { touched = true; if let n = newest { ranking = n; newest = nil } }
            if let p = pendingPrior { prior = p; pendingPrior = nil }
        }
    }
    var index = 0
    /// How many rows the list shows after filtering, so key navigation stays in range.
    var count = 0
    /// Each row's frame, so the highlight can slide between them.
    var rowFrames: [Int: CGRect] = [:]
    /// The pointer chose the highlighted row, so the list must not scroll to it.
    @ObservationIgnored var byPointer = false
    /// The pointer's place in the list's own area, and how far the list is scrolled.
    @ObservationIgnored var pointer: CGPoint?
    @ObservationIgnored var scrollY: CGFloat = 0
    /// The list shows the projects to start a new chat in (⌘N, as T3's "New thread in..."),
    /// not the chats.
    var projects = false
    /// The projects came from the chat list, so Esc goes back there; else Esc closes the list.
    @ObservationIgnored var projectsFromList = false
    /// The projects' order (`NewChatRouting`). After the user's first key or pointer move it
    /// holds until the search changes; a later result waits in `newest`.
    var ranking = NewChatRanking()
    @ObservationIgnored var newest: NewChatRanking?
    @ObservationIgnored var touched = false
    /// The router's prior for the chats (`SearchPrior`): one more signal of the search's
    /// order. A prior that comes while a search is typed waits in `pendingPrior` for the next
    /// change of the text, so no row moves under the user.
    var prior: SearchPrior?
    @ObservationIgnored var pendingPrior: SearchPrior?
    /// Counts `clearPrior`, so a prior read for an earlier opening is dropped.
    @ObservationIgnored var priorGeneration = 0

    /// The list opens for a new place: no prior until one is offered.
    func clearPrior() {
        priorGeneration += 1
        prior = nil
        pendingPrior = nil
    }

    /// A new prior: used at once with no search, where the highlight stays on its chat; else
    /// at the next change of the search.
    func offerPrior(_ p: SearchPrior, store: Store) {
        guard !p.isEmpty, p.router != (pendingPrior ?? prior)?.router else { return }
        guard query.isEmpty, !projects else { pendingPrior = p; return }
        let key = store.pickerRows(self).indices.contains(index) ? store.pickerRows(self)[index]["key"].string : nil
        prior = p
        pendingPrior = nil
        if let key, let i = store.pickerRows(self).firstIndex(where: { $0["key"].string == key }) { index = i }
    }

    /// A routing result: the rows move and the top one is highlighted, unless the user has
    /// moved in the list or typed, so a row never jumps under the user.
    func offer(_ r: NewChatRanking) {
        if touched { newest = r } else if r != ranking { ranking = r; index = 0 }
    }

    /// Highlights the row under the pointer, so ⏎ opens the chat you point at.
    func pickUnderPointer() {
        guard let p = pointer else { return }
        let y = p.y + scrollY
        guard let i = rowFrames.first(where: { $0.value.minY <= y && y < $0.value.maxY })?.key,
              i < count, i != index else { return }
        byPointer = true
        touched = true
        index = i
    }

    /// ⌃J, ⌃K, ↑ and ↓: the highlight moves, and the list scrolls to it.
    func move(by step: Int) {
        byPointer = false
        touched = true
        index = min(max(index + step, 0), max(count - 1, 0)) // the highlight animates itself
    }

    /// The list opens (or closes) on this row, with no search.
    func reset(to row: Int) {
        byPointer = false
        projects = false
        index = row
        query = ""
    }

    /// The list opens (or goes back) on the focused chat's row (`Store.openRow`), with no search.
    func reset(on store: Store) {
        reset(to: 0)
        index = store.openRow(self)
    }

    /// The projects, on the first row: the likeliest project (`Store.newChatPickerRows`).
    func showProjects(fromList: Bool) {
        byPointer = false
        projects = false
        query = ""
        projects = true
        projectsFromList = fromList
        index = 0
        ranking = NewChatRanking()
        newest = nil
        touched = false
    }
}

/// The ⌘K chat list. Split so that moving the selection (spamming ⌃J/⌃K or arrows) only
/// redraws `PickerHighlight`: the rows never read the selected index, and the list is
/// cached in the store, so a keypress costs one rectangle move.
struct ChatPicker: View {
    let store: Store
    @Bindable var ui: PickerState
    let glass: Namespace.ID
    let onPick: (Int) -> Void
    /// Moves the island's draft to the row's chat; nil while there is no draft.
    var onMove: ((Int) -> Void)? = nil

    var body: some View {
        let rows = store.pickerRows(ui)
        VStack(alignment: .leading, spacing: 10) { // room between the search field and the list
            TextField("", text: $ui.query, prompt: ui.projects ? Text("New chat in…") : nil)
                .textFieldStyle(.plain).font(.system(size: 14))
                .padding(.horizontal, 14).padding(.vertical, 10)
                // T3's mark of its "New thread in..." level. An overlay, so the text never moves.
                .overlay(alignment: .trailing) {
                    if ui.projects {
                        Image(systemName: "square.and.pencil").font(.system(size: 12))
                            .foregroundStyle(.secondary).padding(.trailing, 14)
                            .transition(.blurReplace)
                    }
                }
                .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 16))
                .glassEffectID("field", in: glass)
                .onSubmit { onPick(ui.index) }
                .onChange(of: ui.query) { ui.index = 0 }
            ScrollViewReader { proxy in
                ScrollView {
                    ZStack(alignment: .topLeading) {
                        PickerHighlight(ui: ui, proxy: proxy)
                        PickerRows(rows: rows, projects: store.projects, shown: store.shownInIsland, ui: ui, onPick: onPick, onMove: onMove)
                        // ⌘N with no project to show: one line that says why, never a bare beep.
                        if ui.projects && rows.isEmpty {
                            Text(store.newChatEmptyReason(query: ui.query))
                                .font(.system(size: 12)).foregroundStyle(.secondary)
                                .padding(.horizontal, 10).padding(.vertical, 7)
                                .transition(.opacity)
                        }
                    }
                    .coordinateSpace(.named("pickerRows"))
                }
                .scrollIndicators(.never)
                .frame(maxHeight: .infinity, alignment: .top)
                .modifier(EdgeFade(length: 20))
                // The row under the pointer is the highlighted one, also while the list scrolls
                // under a pointer that is still. The keys take over until the pointer or the
                // list moves again.
                .onContinuousHover(coordinateSpace: .local) { phase in
                    switch phase {
                    case .active(let p):
                        ui.pointer = p
                        ui.pickUnderPointer()
                    case .ended:
                        ui.pointer = nil
                    }
                }
                .onScrollGeometryChange(for: CGFloat.self, of: { $0.contentOffset.y + $0.contentInsets.top }) { _, y in
                    ui.scrollY = y
                    if ui.byPointer { ui.pickUnderPointer() }
                }
                .onScrollPhaseChange { _, phase in
                    if phase == .interacting { ui.byPointer = true }
                }
            }
        }
        // A key gives the new rows at once: no animation, so no row slides or blurs as you type.
        .animation(Motion.content, value: ui.projects)
        .onChange(of: rows.count, initial: true) { _, n in ui.count = n }
    }
}

extension Store {
    /// The rows the island's list shows: the chats for its search, or the projects for a new chat.
    func pickerRows(_ ui: PickerState) -> [JSON] {
        ui.projects ? newChatPickerRows(query: ui.query, ranking: ui.ranking) : pickerRows(query: ui.query, prior: ui.prior)
    }
}

/// The rows. They do not read the selection, so moving it never rebuilds them.
private struct PickerRows: View {
    let rows: [JSON]
    let projects: [String: JSON]
    /// When the island last showed each chat (`Store.shownInIsland`).
    let shown: [String: Double]
    let ui: PickerState
    let onPick: (Int) -> Void
    let onMove: ((Int) -> Void)?

    var body: some View {
        let now = Date()
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(rows.enumerated()), id: \.element["key"].string) { i, t in
                ThreadRow(thread: t, project: projects[Store.projectKey(for: t)], now: now,
                          shownAt: shown[t["key"].string ?? ""])
                    .contentShape(Rectangle())
                    .onTapGesture { onPick(i) }
                    .contextMenu {
                        if let onMove {
                            Button("Move the draft here", systemImage: "arrow.turn.down.right") { onMove(i) }
                        }
                    }
                    .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named("pickerRows")) }) { frame in
                        if ui.rowFrames[i] != frame { ui.rowFrames[i] = frame }
                    }
                    .id(i)
                    .transition(.blurReplace)
            }
        }
    }
}

/// The one highlight that slides to the selected row, and keeps that row in view. The rows
/// sit in the coordinate space "pickerRows". The composer's list uses it too.
struct PickerHighlight: View {
    let ui: PickerState
    let proxy: ScrollViewProxy

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let f = ui.rowFrames[ui.index] {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(.white.opacity(0.12))
                    // As wide as the list, whatever width the row had when it was measured.
                    .frame(maxWidth: .infinity).frame(height: f.height)
                    .offset(y: f.minY)
                    .animation(Motion.select, value: f)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .allowsHitTesting(false)
        .onChange(of: ui.index) { _, i in if !ui.byPointer { proxy.scrollTo(i) } }
    }
}
