import SwiftUI

@Observable
@MainActor
final class OverlayUIState {
    var mode: PanelController.Mode = .hidden
    /// The mode the island's content lays out for. It takes an open's mode before the open's
    /// spring starts and keeps it through the close, so the island's frame does not change size
    /// while the shape grows or shrinks in it: the shape's progress is the only thing that moves.
    var layoutMode: PanelController.Mode = .expanded
    var notchSize = CGSize(width: 190, height: 32)
    var hasRealNotch = false
    var maxReplyHeight: CGFloat = 360
    var pickerOpen = false
    /// The ⌘K list's search, highlight and pointer.
    let picker = PickerState()
    /// The list for `@`, `$` and `/` in the message field.
    let composer = ComposerMenu()
    /// Where the caret is in the draft's text (UTF-16), so T3's field can show it there too.
    @ObservationIgnored var draftCaret: Int?
    var hovering = false
    /// A selection is on its way to the island: its place in the row is kept free.
    var landing = false
    /// That place in the island's window, top-left origin.
    var landingSlot: CGRect?
    /// The peek came from the pointer on the notch: it shows the chat's row only, as T3's
    /// sidebar does, and so covers little. A chat that needs you shows the full peek.
    var peekCompact = false
    /// The selection whose comment is open under the row.
    var editingClip: UUID?
    /// The selection whose chip the pointer is on: its picture shows above the field.
    var hoveredClip: UUID?
    /// The island stays open when you click or go to another app.
    var pinned = false
    /// The pointer is on a button in the island's top row.
    var overHeaderButton = false
    /// The peek is for a request and stays until the request is handled.
    var peekSticky = false
    /// A message did not go out after the island closed: its peek stays until you look.
    var sendFailed = false
    /// ⏎ in the message field.
    var onSend: (() -> Void)?
    var onRetrySend: (() -> Void)?
    /// Chats, other than the focused one, that have unsent work waiting.
    var draftChats: Set<String> = []
    var draft = ""
    /// Messages on their way to T3. They left the draft, but the focused chat must stay until
    /// each one has its chat (see `Store.holdsTarget`).
    var sending = 0
    /// The input bar shows: there is text or a selection, or the chat has nothing to show yet.
    var inputShows = false
    /// Screen clips waiting to go with the next message.
    var clips: [Clip] = []
    /// The element level picked while clipping; kept across clipping until the message is sent.
    var clipDepth = 0
    /// Permissions clipping still needs; each shows as a button that opens its settings.
    var missingPermissions: [Permission] = []
    var onOpenPermission: ((Permission) -> Void)?
    /// Answers being composed, keyed by request and question id, so a new request or another
    /// chat never inherits them.
    var answerDrafts: [String: AnswerDraft] = [:]
    /// The answers are on their way to T3: a second send waits.
    var answersSending = false
    /// The answers did not go out. They stay in the card.
    var answersFailed = false
    /// The question each request's card shows, by request id. The card shows one at a time,
    /// as T3 does.
    var questionStep: [String: Int] = [:]
    /// Where the keys are in the question card: on an option, in the answer field, or out of
    /// the card (in the message field).
    enum CardFocus: Equatable { case none, option(Int), field }
    var cardFocus = CardFocus.none
    /// The card's Next or Send button, and ⏎.
    var onAdvanceQuestion: (() -> Void)?
    /// Back to the question before.
    var onPreviousQuestion: (() -> Void)?
    /// A click on an option of the shown question.
    var onPickOption: ((Int) -> Void)?
    /// Work just moved here from this chat (a draft from the list, or a routed selection).
    /// A mark beside the chat's name takes it back.
    var moveBack: String?
    var onMoveBack: (() -> Void)?
    /// Routing just sent a selection to this chat: for about 2 s the title shows the accent
    /// arrow in place of the chat's dot, so you see where it went.
    var routedTo: String?
    /// A selection was just sent to a chat while the island was closed: for about 2 s the
    /// closed notch widens and shows its picture and the chat (see `SentNoticeView`).
    var sentNotice: SentNotice?
    /// The list's second action: the whole draft goes to that row's chat.
    var onMoveDraft: ((Int) -> Void)?
    /// The island's frame in the hosting view (top-left origin), for click-through.
    var islandFrame: CGRect = .zero
    /// An app is fullscreen on the notch screen; the status dot hides.
    var notchScreenFullscreen = false
    /// Select mode runs (the hold, or a selection being made).
    var selecting = false
    /// The island's window is on screen. Off screen the island holds no content, so a chat's
    /// changes do not make it draw. The window comes on screen a run loop turn before the
    /// island opens, so the content is in place, unseen, when the open animation starts.
    var canvasOnScreen = false
    /// The closed notch's ear on the dot's screen (`StatusDotController`), which the island
    /// grows out of when it opens on that screen.
    let ear = DotLayout()
    /// The island is on the dot's screen.
    var islandOnDotScreen = false
    /// What the top row shows beside the notch (`HeaderInfo`).
    var headerInfo = HeaderInfo.current
    /// Hidden with ⌥⇧Space (or the menu); remembered across launches.
    var dotHiddenByUser = UserDefaults.standard.bool(forKey: "statusDotHidden") {
        didSet { if Self.remembersDot { UserDefaults.standard.set(dotHiddenByUser, forKey: "statusDotHidden") } }
    }
    /// False in `--ear-check`, which hides and shows the dot: a check that stops part way must
    /// not leave the dot hidden for the next launch.
    @ObservationIgnored static var remembersDot = true
    /// Where the reply's scroll view must go next. The position itself is view state (see
    /// `ReplyScroller`): SwiftUI redraws from inside the write of an observed position, reads
    /// the old value, and asks for the same scroll again, without end.
    enum ScrollTarget: Equatable { case y(CGFloat), bottom }
    struct ScrollOrder: Equatable {
        var seq = 0
        var target = ScrollTarget.y(0)
        var animation: Animation?
    }
    private(set) var scrollOrder = ScrollOrder()
    func scrollReply(to target: ScrollTarget, animation: Animation? = nil) {
        scrollOrder = ScrollOrder(seq: scrollOrder.seq &+ 1, target: target, animation: animation)
    }
    // Read by key handling only, so a scroll redraws nothing.
    @ObservationIgnored var replyOffset: CGFloat = 0
    @ObservationIgnored var replyMaxOffset: CGFloat = 0
    /// The reply text's laid-out height; the scroll area is sized to it (up to a cap).
    var replyTextHeight: CGFloat = 0

    // MARK: The history above the reply

    /// How many older entries are in the reply area, above the reply. None while it peeks.
    var historyShown = 0
    /// The history shows only when the reply is in its place under it.
    var historyVisible = false
    /// How far up in the history you are, in points. The island grows by it.
    var reveal: CGFloat = 0
    @ObservationIgnored var historyHeight: CGFloat = 0
    @ObservationIgnored var historyTotal = 0
    /// You are at the end of the chat, where the open island rests.
    @ObservationIgnored private var atEnd = true
    /// Your hand moves the scroll now (not an order of ours).
    @ObservationIgnored var replyUserScroll = false
    @ObservationIgnored private var lastHistoryHeight: CGFloat = 0
    /// More history was asked for: the height it had, to keep your place when it comes.
    @ObservationIgnored private var growingFrom: CGFloat?

    /// Puts the view where it rests: open, at the end of the chat, as a chat does. A peek
    /// has no history and shows its reply from the top.
    func anchorReply() {
        atEnd = true
        if reveal != 0 { reveal = 0 }
        scrollReply(to: mode == .expanded ? .bottom : .y(0))
    }

    /// Back from the history to the end, in view of the eye.
    func returnToReply() {
        atEnd = true
        scrollReply(to: .bottom, animation: Motion.content)
    }

    /// A scroll from the keyboard leaves the end, as a scroll by hand does.
    func leaveEnd() { atEnd = false }

    /// The scroll offset or the history's height changed.
    func replyGeometryChanged() {
        guard mode == .expanded else { return }
        let top = historyHeight
        if top != lastHistoryHeight {
            lastHistoryHeight = top
            if let from = growingFrom {
                // Older entries came in above: stay on what you were reading.
                growingFrom = nil
                scrollReply(to: .y(replyOffset + (top - from)))
                return
            }
        }
        let up = max(0, (replyMaxOffset - replyOffset).rounded())
        if up < 2 {
            atEnd = true
        } else if replyUserScroll {
            atEnd = false
        } else if atEnd {
            // The chat grew or the view changed size while you were at the end: stay there.
            scrollReply(to: .bottom)
            return
        }
        let shown = atEnd ? 0 : up
        if reveal != shown { reveal = shown }
        // At the top of what is here: bring more.
        if !atEnd, replyOffset <= 1, replyMaxOffset > 1, historyShown < historyTotal, growingFrom == nil {
            growingFrom = top
            historyShown += 12
        }
    }

    /// The history comes with the open island and goes with it.
    func historyFollows(_ mode: PanelController.Mode) {
        let wanted = mode == .expanded ? max(historyShown, 8) : 0
        if historyShown != wanted { historyShown = wanted }
        if historyVisible != (wanted > 0) { historyVisible = wanted > 0 }
        growingFrom = nil
        anchorReply()
    }

    var onClose: (() -> Void)?
    /// Set at launch; shows the update button when a newer release exists.
    var updater: Updater?
    var onOpenInT3: (() -> Void)?
    /// Opens the settings window, from the header's gear.
    var onOpenSettings: (() -> Void)?
    /// The chat's title was clicked: opens or closes the list of chats.
    var onTitleTap: (() -> Void)?
    var onRequestFocus: (() -> Void)?
    /// Typing started or stopped; the controller shows or hides the text cursor.
    var onTypingChange: ((Bool) -> Void)?
    var onIslandFrameChange: (() -> Void)?

    /// The welcome tour's step while it shows, else nil.
    var onboarding: OnboardingStep?
    /// The tour's keycaps glow: the shortcut was just pressed.
    var onboardingKeysLit = false
    /// Keys held down right now, by keycap symbol, so the tour's keycaps go down with them.
    var onboardingHeld: Set<String> = []
    /// The tour's Select step: a scroll changed the level, so the step stops asking for one.
    var onboardingScrolled = false
    /// The keys card's shortcuts tried so far.
    var onboardingTried: Set<OnboardingTip> = []
    /// Counts the tour's successes; each change plays the success moment.
    var onboardingSuccess = 0
    var onOnboardingStep: ((OnboardingStep) -> Void)?
    var onOnboardingPickerClosed: (() -> Void)?
}

/// The open island's body and its message field's glass, in the window.
@Observable
final class ComposerFrames {
    var body: CGRect = .zero
    var field: CGRect = .zero
}

/// The composer's list, above the message field, its left edge at the start of the word it is
/// for (kept inside the island). The gap is the glass container's spacing, so the list's glass
/// and the field's do not run together.
private struct ComposerMenuPlacement: View {
    let ui: OverlayUIState
    let frames: ComposerFrames
    let open: Bool

    var body: some View {
        let anchor = ui.composer.anchor ?? .zero
        let x = min(max(anchor.minX - frames.body.minX - 9, 0), max(frames.body.width - ComposerMenuView.width, 0))
        let bottom = frames.field.minY - frames.body.minY - 14
        ZStack(alignment: .bottomLeading) {
            if open {
                ComposerMenuView(menu: ui.composer)
                    .transition(.blurReplace.combined(with: .scale(0.97, anchor: .bottomLeading)))
            }
        }
        .alignmentGuide(.top) { d in d.height - bottom }
        .alignmentGuide(.leading) { _ in -x }
        .animation(Motion.snappy, value: open)
    }
}

/// The island: a black shape that grows out of the notch, with glass controls inside.
struct OverlayView: View {
    let store: Store
    @Bindable var ui: OverlayUIState
    @Namespace private var glass
    /// The pointer is on the chat's title, which opens the list of chats.
    @State private var titleHovered = false
    /// Where the composer's list goes. Only the list reads it: the frames change on each frame
    /// of the island's open and close, and this view's body must not run for each.
    @State private var frames = ComposerFrames()
    /// The clip thumbnail under the pointer, which shows a preview and a remove mark.

    private var shown: Bool { ui.mode != .hidden }
    /// The closed notch shows where a selection was just sent.
    private var noticing: Bool { !shown && ui.sentNotice != nil }
    private var compact: Bool { ui.layoutMode == .peek && ui.peekCompact && store.pendingRequest == nil }
    /// The small peek under the pointer comes and goes with less motion than a full open.
    private var calm: Bool { ui.peekCompact && ui.mode != .expanded }
    private var openWidth: CGFloat { ui.layoutMode == .peek ? 520 : 680 }
    /// The real notch's bottom corners are about this round.
    private var notchRadius: CGFloat { ui.hasRealNotch ? 10 : 12 }

    var body: some View {
        let _ = IdleCheck.islandBodies &+= 1
        island
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .environment(\.colorScheme, .dark)
    }

    // MARK: Island

    /// The ear's shape and content while the island is on screen on the dot's screen, so the
    /// island opens out of the ear and closes into it. Off screen it reads nothing, so the
    /// ear's changes do not make the island draw. An open can draw its first frame before the
    /// window says it is on screen: from then on it reads the ear too, or that frame is the
    /// bare notch.
    private var liveEar: EarSpec? {
        guard ui.canvasOnScreen || shown, ui.islandOnDotScreen, ui.ear.realNotch else { return nil }
        return EarView.spec(store: store, ui: ui)
    }

    /// The ear the island opened from, kept while the island is closed. The open drops a
    /// finished chat's title from the ear in its own update: the shape holds the wider ear
    /// (`NotchShape.hold`) while the island is shown, so the body takes it in as it grows and
    /// the title fades where it was. The close shrinks into the ear as it is then.
    @State private var heldEar: EarSpec?

    /// The black shape: the closed notch with the ear it has (and the room a sent selection's
    /// notice takes), grown into the open island by `progress` alone.
    private func shape(_ ear: EarSpec?, held: EarSpec?) -> NotchShape {
        let n = ui.notchSize
        let wing = noticing ? SentNoticeView.wing : 0
        return NotchShape(notch: n.width, band: n.height, left: max(ear?.left ?? 0, wing), right: max(ear?.right ?? 0, wing),
                          chin: ear?.chinWidth ?? n.width, depth: ear?.chinDepth ?? 0, radius: notchRadius,
                          shoulder: ui.hasRealNotch ? EarSpec.shoulder : 0, bandRadius: notchRadius, openRadius: 26,
                          progress: shown ? 1 : 0,
                          hold: held.map { .init(left: $0.left, right: $0.right, chin: $0.chinWidth, depth: $0.chinDepth) },
                          probe: .island)
    }

    private var island: some View {
        let ear = liveEar
        let held = shown ? heldEar : nil
        let shape = shape(ear, held: held)
        // The ear's content: the one the island opened from while it is shown, so a title fades
        // where it was.
        let face = held ?? ear
        // Closed and off screen, the frame holds the whole shape, centred on the notch.
        let closedWidth = ui.notchSize.width + 2 * (max(shape.left, shape.right) + shape.shoulder)
        return Group { if ui.canvasOnScreen { content } }
            .frame(width: openWidth, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            // Content rides the shape: it fades, sharpens and grows into place in the last part
            // of the open, and leaves first on the close.
            .opacity(shown ? 1 : 0)
            .blur(radius: shown ? 0 : (calm ? 4 : 8))
            .scaleEffect(shown ? 1 : (calm ? 0.98 : 0.95), anchor: .top)
.animation(shown ? (calm ? Motion.hoverContentIn : Motion.contentIn) : Motion.contentOut, value: shown)
            // While the window is on screen, the frame keeps the open island's size, open or
            // closed: the shape grows and shrinks inside it by its progress, and the content
            // never changes size or place while it does.
            .frame(width: ui.canvasOnScreen ? openWidth : max(closedWidth, shape.chin),
                   height: ui.canvasOnScreen ? nil : ui.notchSize.height + (ear?.chinDepth ?? 0), alignment: .top)
            .overlay(alignment: .top) {
                if noticing, let notice = ui.sentNotice {
                    SentNoticeView(notice: notice, notchWidth: ui.notchSize.width, height: ui.notchSize.height)
                        .transition(.blurReplace)
                }
            }
            .animation(Motion.snappy, value: ui.sentNotice)
            .overlay(alignment: .top) {
                // The ear's content, over the ear's own (which the island covers): it fades as
                // the island opens and comes back as it closes into the ear.
                if let face {
                    EarFace(spec: face, canvas: EarSpec.canvas(notch: face.notch))
                        .animation(Motion.ear, value: face)
                        .opacity(shown ? 0 : 1)
                        .animation(shown ? Motion.faceOut : Motion.faceIn, value: shown)
                        .allowsHitTesting(false)
                }
            }
            .background { shape.fill(.black) }
            .clipShape(shape)
            .shadow(color: .black.opacity(shown ? 0.45 : 0), radius: shown ? 24 : 0, y: shown ? 10 : 0)
            // The tour's successes stretch the island a little and let it spring back.
            .modifier(IslandBreath(trigger: ui.onboardingSuccess, big: ui.onboarding == .done))
            // A drawn notch on screens without one fades rather than sitting there black.
            .opacity(shown || noticing || ui.hasRealNotch ? 1 : 0)
            .animation(Motion.content, value: ui.canvasOnScreen ? layoutKey : [])
            .onChange(of: shown ? heldEar : ear, initial: true) { _, live in if !shown { heldEar = live } }
            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { frame in
                ui.islandFrame = frame
                ui.onIslandFrameChange?()
            }
    }

    /// Changes inside the open island that should animate its size.
    private var layoutKey: [AnyHashable] {
        [store.connection.hashValue, store.protocolBreak?.reason, store.pendingRequest?.id,
         store.pendingRequest?.item != nil, store.pendingRequest.flatMap { ui.questionStep[$0.id] }, ui.pickerOpen, ui.picker.query, store.lastSendError,
         store.latestReply?.text.count, store.latestReply?.images.count, store.latestReply?.thinking, store.nowLine != nil, store.destination, ui.clips.count, ui.missingPermissions.count, ui.editingClip, ui.hoveredClip,
ui.onboarding, ui.onboardingKeysLit, ui.onboardingTried, store.waitingElsewhere.count, titleBelow]
    }

    private var content: some View {
        GlassEffectContainer(spacing: 14) {
            VStack(alignment: .leading, spacing: 10) {
                if onChat {
                    // The chat's name and the buttons sit beside the notch, not under it.
                    wings
                    if titleBelow {
                        chatTitle.frame(maxWidth: .infinity, alignment: .leading).frame(height: 20)
                            .transition(.blurReplace)
                    }
                } else {
                    Color.clear.frame(height: max(ui.notchSize.height - 6, 0))
                }
                if let b = store.protocolBreak {
                    protocolBanner(b).transition(.blurReplace.combined(with: .move(edge: .top)))
                }

                if let step = ui.onboarding, !(step == .chats && ui.pickerOpen && store.connection == .connected) {
                    OnboardingView(store: store, ui: ui, step: step) { ui.onOnboardingStep?($0) }
                        .transition(.blurReplace)
                } else if store.connection != .connected {
                    connectionLine.transition(.blurReplace)
                    // What you wrote stays in view and can be changed while T3 is away.
                    if ui.layoutMode == .expanded && (!ui.draft.isEmpty || !ui.clips.isEmpty) {
                        input.transition(.blurReplace)
                    }
                } else if compact {
                    VStack(alignment: .leading, spacing: 10) {
                        elsewhere
                        compactLine.transition(.blurReplace)
                    }
                } else if ui.pickerOpen && ui.layoutMode == .expanded {
                    VStack(alignment: .leading, spacing: 10) {
                        if ui.onboarding == .chats {
                            Text("Move with ↑ and ↓, pick with ⏎.").font(.callout).foregroundStyle(.secondary)
                                .transition(.blurReplace)
                        }
                        picker.transition(.blurReplace)
                    }
                    .frame(height: bodyHeight, alignment: .top)
                } else {
                    VStack(alignment: .leading, spacing: 0) {
                        VStack(alignment: .leading, spacing: 10) {
                            elsewhere
                            reply.transition(.blurReplace)
                            if !Settings.showThinking, let now = store.nowLine {
                                nowRow(now).transition(.blurReplace)
                            }
                            if let req = store.pendingRequest {
                                requestCard(req)
                                    .transition(.blurReplace.combined(with: .scale(0.96, anchor: .top)))
                            }
                        }
                        // The input takes no space, spacing included, until you type.
                        if ui.layoutMode == .expanded && !ui.missingPermissions.isEmpty {
                            permissionRow.padding(.top, 10).transition(.blurReplace)
                        }
                        if ui.layoutMode == .expanded && ui.clips.contains(where: { $0.id == ui.editingClip }) {
                            clipRow.padding(.top, 10).transition(.blurReplace)
                        }
                        if ui.layoutMode == .expanded {
                            input.padding(.top, ui.inputShows ? 10 : 0).transition(.blurReplace)
                        }
                    }
                    // Open, the island keeps one size: a new step or a longer reply moves nothing.
                    .frame(height: ui.layoutMode == .expanded ? bodyHeight : nil, alignment: .top)
                    // The composer's list floats over the reply, so nothing else moves.
                    .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { frames.body = $0 }
                    .overlay(alignment: .topLeading) {
                        ComposerMenuPlacement(ui: ui, frames: frames,
                                              open: ui.composer.isOpen && ui.mode == .expanded && !ui.pickerOpen)
                    }
                    .overlay(alignment: .topTrailing) { composerNotice }
                    .animation(Motion.content, value: store.notice)
                }
                if case .failed(let message) = ui.updater?.state {
                    Text(message).font(.caption).foregroundStyle(.red.opacity(0.9)).lineLimit(3)
                        .transition(.blurReplace)
                }
                if let err = store.lastSendError {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(err).font(.caption).foregroundStyle(.red.opacity(0.9)).lineLimit(3)
                        if ui.sendFailed {
                            Spacer(minLength: 8)
                            Button("Retry") { ui.onRetrySend?() }.buttonStyle(.glass).controlSize(.small)
                        }
                    }
                    .transition(.blurReplace)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 14)
        }
        .onChange(of: ui.pickerOpen) { was, open in
            if was && !open { ui.onOnboardingPickerClosed?() }
        }
    }

    // MARK: Pieces

    private var connectionLine: some View {
        HStack(spacing: 8) {
            StatusDotGlyph(indicator: .idle)
            Text(connectionText).foregroundStyle(.secondary).lineLimit(2)
                .contentTransition(.opacity)
        }
        .font(.callout)
        .animation(Motion.content, value: connectionText)
    }

    private var connectionText: String {
        switch store.connection {
        case .t3NotRunning: return "T3 Code isn't running"
        case .connecting: return "Connecting to T3…"
        case .failed(let r): return "Can't reach T3: \(r)"
        case .connected: return ""
        }
    }

    /// The island shows a chat (or the list of chats), not the tour or a connection problem.
    private var onChat: Bool {
        store.connection == .connected
            && (ui.onboarding == nil || (ui.onboarding == .chats && ui.pickerOpen))
    }

    /// The fixed height of the open island under the notch, less the title's own line when it
    /// has one, so the open island keeps one size whatever the chat's title.
    private var bodyHeight: CGFloat { min(440, ui.maxReplyHeight + 60) - (onChat ? titleLineHeight : 0) }

    /// The room on one side of the notch, inside the island's padding.
    private var wingWidth: CGFloat { max(0, (openWidth - ui.notchSize.width) / 2 - 16 - 8) }

    /// The header's chat: its title, the project's title for a new chat, and the project and
    /// machine, or nil for none.
    private var headerTitle: (title: String?, newChat: JSON?, project: String) {
        let thread = store.targetThread
        // A new chat waiting to be made shows its project's name, with a plus for the dot.
        let newChat = thread == nil ? store.newChatProject(store.destination) : nil
        let title = thread?["title"].string ?? newChat?["title"].string
        let machine = newChat?["environmentLabel"].string ?? store.environmentLabel(for: thread)
        let project = newChat != nil ? machine ?? ""
            : [store.projectTitle(for: thread), machine].compactMap { $0 }.joined(separator: " · ")
        return (title, newChat, project)
    }

    /// The chat's title does not fit beside the notch: it takes its own line under it, the
    /// island's whole width, so a normal title shows whole. Measured, not laid out twice: the
    /// glyph, the title and, open, the chevron and the way back.
    private var titleBelow: Bool {
        guard let title = headerTitle.title else { return false }
        // The top row holds other facts: the project always (d), the counts or the chat's
        // facts in the open island (b, c), where the right wing has the buttons.
        switch ui.headerInfo {
        case .a: break
        case .b, .c: if ui.layoutMode == .expanded { return true }
        case .d: return true
        }
        let font = NSFont.systemFont(ofSize: NSFont.preferredFont(forTextStyle: .callout).pointSize, weight: .semibold)
        var need = 14 + 7 + EarSpec.textWidth(title, font)
        if ui.layoutMode == .expanded { need += 7 + 9 + (ui.moveBack != nil ? 7 + 18 : 0) }
        return need > wingWidth
    }

    /// The height the title's own line takes, with the space above it.
    private var titleLineHeight: CGFloat { titleBelow ? 20 + 10 : 0 }

    /// The chat's glyph, title and, open, the way to the list of chats and its project.
    private var chatTitle: some View {
        let (title, newChat, project) = headerTitle
        return HStack(spacing: 7) {
            if let title {
                if newChat != nil {
                    Image(systemName: "plus").font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(ui.routedTo == store.destination ? Color.accentColor : .secondary)
                        .transition(.blurReplace)
                } else if ui.routedTo != nil, ui.routedTo == store.targetThreadId {
                    Image(systemName: "arrow.turn.down.right").font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                        .transition(.blurReplace)
                } else {
                    // This chat's own state: a "!" here is this chat's request, not another's.
                    StatusDotGlyph(indicator: store.targetIndicator)
                        .transition(.blurReplace)
                }
                Text(title).font(.callout.weight(.semibold)).lineLimit(1)
                    .id(store.destination) // a new thread blurs in instead of morphing letters
                    .transition(.blurReplace)
                    .layoutPriority(1)
                if ui.layoutMode == .expanded {
                    // The title opens the list of chats: a way in without ⌘K.
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(titleHovered ? .primary : .secondary)
                        .rotationEffect(.degrees(ui.pickerOpen ? 180 : 0))
                        .transition(.blurReplace)
                }
                if let from = ui.moveBack, ui.layoutMode == .expanded {
                    // Calm: the accent arrow says the work came from another chat; a click
                    // sends it back there.
                    Button { ui.onMoveBack?() } label: {
                        Image(systemName: "arrow.uturn.backward").font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 18, height: 18).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Back to \(store.threads[from]?["title"].string ?? "the chat before")")
                    .transition(.blurReplace.combined(with: .scale(0.6)))
                }
                // In d the project is in the top row: once is enough.
                if ui.layoutMode == .expanded, !project.isEmpty, ui.headerInfo != .d {
                    Text(project).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                        .transition(.blurReplace)
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { ui.onTitleTap?() }
        .onHover { inside in
            withAnimation(Motion.snappy) { titleHovered = inside }
            // A click here is the title's: it must not also count as a click on the peek.
            ui.overHeaderButton = inside
        }
        .help("Switch chat  \(Settings.showChatsKey.label)")
        .animation(Motion.snappy, value: ui.pickerOpen)
        .animation(Motion.snappy, value: ui.routedTo)

    }

    /// The top row, as tall as the notch: the chat on the left of it, the buttons or the
    /// chat's state on the right.
    private var wings: some View {
        let title = headerTitle.title, thread = store.targetThread
        return HStack(spacing: 0) {
            // The chat beside the notch, or on its own line under it when it does not fit.
            Group { if !titleBelow { chatTitle } else { leftInfo } }
            .frame(width: wingWidth, alignment: .leading)
            Spacer(minLength: 0)
            Group {
                if ui.layoutMode == .expanded {
                    // Own container with no merge distance, so the circles stay apart.
                    GlassEffectContainer(spacing: 0) {
                        // Negative spacing keeps the circles 6pt apart while their larger hit areas touch.
                        HStack(spacing: -6) {
                            if let updater = ui.updater, updater.availableVersion != nil {
                                updateButton(updater).transition(.blurReplace.combined(with: .scale(0.6)))
                            }
                            // Settings, for those who don't know ⌘, or have the status dot hidden.
                            headerButton("gearshape") { ui.onOpenSettings?() }
                                .help("Settings  ⌘,")
                            headerButton(ui.pinned ? "pin.fill" : "pin") { ui.pinned.toggle() }
                                .help(ui.pinned ? "Close when you click outside" : "Keep open")
                            headerButton("minus") { ui.onClose?() }
                            headerButton("arrow.up.forward") { ui.onOpenInT3?() }
                        }
                    }
                    // Lay out as the 22pt circles; the extra hit area overhangs without moving anything.
                    .padding(.vertical, -6)
                    .padding(.trailing, -6)
                } else if let thread {
                    switch ui.headerInfo {
                    case .a: wingState(thread)
                    case .b, .d:
                        HStack(spacing: 8) {
                            counts
                            ThreadRow(thread: thread, project: nil, now: Date()).providerGlyph
                        }
                    case .c: HeaderFacts(store: store, thread: thread, models: ui.composer.vocabulary.models)
                    }
                }
            }
            .frame(width: wingWidth, alignment: .trailing)
        }
        .frame(height: max(ui.notchSize.height, 24))
        .animation(Motion.content, value: title)
    }

    /// The left wing when the title has its own line: what `HeaderInfo` puts there.
    @ViewBuilder private var leftInfo: some View {
        let open = ui.layoutMode == .expanded
        switch ui.headerInfo {
        case .a: EmptyView()
        case .b: if open { counts }
        case .c: if open, let thread = store.targetThread { HeaderFacts(store: store, thread: thread, models: ui.composer.vocabulary.models) }
        case .d:
            HStack(spacing: 10) {
                let h = headerTitle
                if !h.project.isEmpty {
                    HeaderProject(project: h.newChat ?? store.project(for: store.targetThread), title: h.project)
                        .layoutPriority(-1)
                }
                if open { counts }
            }
        }
    }

    /// The other chats by state; a click opens the list of chats.
    private var counts: some View {
        HeaderCounts(store: store, onTap: { ui.onTitleTap?() }, onHover: { ui.overHeaderButton = $0 })
    }

    /// A peek's right wing: what the chat waits for, how long it has worked, and its agent.
    private func wingState(_ thread: JSON) -> some View {
        let row = ThreadRow(thread: thread, project: store.project(for: thread), now: Date())
        return HStack(spacing: 7) {
            if !thread["pendingRuntimeRequest"]["id"].isNull, let (label, color) = row.status {
                Text(label).font(.system(size: 12, weight: .medium)).foregroundStyle(color).lineLimit(1)
            } else if let since = store.nowLine?.since {
                RunClock(since: since).font(.system(size: 12)).foregroundStyle(.secondary)
            } else if let (label, color) = row.status {
                Text(label).font(.system(size: 12, weight: .medium)).foregroundStyle(color).lineLimit(1)
            } else if store.indicator == .done {
                Text("Done").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
            }
            row.providerGlyph
        }
    }

    /// Another chat waits for you: first under the title, so the cause of the dot's "!" is the
    /// first thing in the island, also when the focused chat is calm. Inside the body, so the
    /// open island keeps its size.
    @ViewBuilder private var elsewhere: some View {
        if onChat, ui.onboarding == nil, let other = store.elsewhereCause() {
            elsewhereRow(other).transition(.blurReplace)
        }
    }

    /// Other chats that wait for you, in the dot's words: "Approve: <chat>", or how many. A click
    /// opens the one chat, or the list of chats for more.
    private func elsewhereRow(_ cause: Store.DotCause) -> some View {
        let many = store.waitingElsewhere.count >= 2
        let kind: Store.Indicator = !many && cause.key.map(store.asks) == "Question" ? .awaitingInput : .needsYou
        let colon = cause.words.range(of: ": ")
        let lead = colon.map { String(cause.words[..<$0.upperBound]) } ?? ""
        let rest = colon.map { String(cause.words[$0.upperBound...]) } ?? cause.words
        return Button {
            if many { ui.onTitleTap?() } else if let key = cause.key { store.focusForAttention(key) }
        } label: {
            HStack(spacing: 7) {
                StatusDotGlyph(indicator: kind)
                (Text(lead).foregroundColor(StatusDotGlyph.color(kind)) + Text(rest).foregroundColor(.primary))
                    .font(.callout.weight(.medium)).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 8)
                Text(many ? "Show" : "Open").font(.caption).foregroundStyle(.secondary)
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // A click here is the row's: it must not also count as a click on the peek.
        .onHover { ui.overHeaderButton = $0 }
        .help(many ? "Show the chats" : "Open this chat")
        .accessibilityLabel(cause.words)
    }

    /// The small peek's one line: the step while the agent works, else how its reply starts.
    private var compactLine: some View {
        let reply = store.latestReply.flatMap { r in
            r.thinking ? nil : r.text.split(separator: "\n").first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        }.map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: "#>-* ")) }
        let text = store.nowLine?.text ?? reply
        return Text(text.map { ReplyContent.markdown($0) } ?? AttributedString("No reply yet"))
            .font(.callout).foregroundStyle(.secondary).lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentTransition(.opacity)
    }

    /// One line for what the agent does now, with the run's clock at the right edge.
    private func nowRow(_ now: Store.NowLine) -> some View {
        HStack(spacing: 8) {
            StatusDotGlyph(indicator: .running)
            Text(now.text).lineLimit(1).truncationMode(.middle).contentTransition(.opacity)
            Spacer(minLength: 8)
            if let since = now.since { RunClock(since: since) }
        }
        .font(.callout).foregroundStyle(.secondary)
        .animation(Motion.content, value: now.text)
    }

    @ViewBuilder private var reply: some View {
        if let r = store.latestReply {
            // A run that has said nothing yet: the open island shows the whole chat, with your
            // message last, and no old reply under it.
            let stale = ui.layoutMode == .expanded && store.replyIsStale
            ScrollView {
              VStack(alignment: .leading, spacing: 0) {
                // Your messages and the older replies, above this one: scroll up for them.
                HistoryList(store: store, ui: ui, liveID: stale ? "" : r.id,
                            baseDir: store.targetThread?["worktreePath"].string
                                ?? store.project(for: store.targetThread)?["workspaceRoot"].string)
                // One view per message: a new message slides the old one up and out while
                // the new one rises in, both crossfading through a blur.
                ZStack(alignment: .topLeading) {
                    Group { if stale { Color.clear.frame(height: 0) } else { replyText(r) } }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentTransition(.identity) // streamed text grows; it should not crossfade
                        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { h in
                            // Only the current message sizes the reply, not one animating out.
                            if r.id == store.latestReply?.id { ui.replyTextHeight = h }
                        }
                        .id(stale ? "stale" : r.id)
                        .transition(MessageChange())
                }
                .animation(Motion.message, value: r.id)
              }
            }
            .scrollIndicators(.never)
            // Open, the chat rests at its end and grows upward, as in T3.
            .defaultScrollAnchor(ui.layoutMode == .expanded ? .bottom : .top)
            .onScrollPhaseChange { _, phase in
                ui.replyUserScroll = phase == .tracking || phase == .interacting || phase == .decelerating
            }
            .modifier(ReplyScroller(ui: ui))
            .onScrollGeometryChange(for: [CGFloat].self, of: { g in
                [g.contentOffset.y, max(0, g.contentSize.height - g.containerSize.height)]
            }) { _, v in
                if ui.replyOffset != v[0] { ui.replyOffset = v[0] }
                if ui.replyMaxOffset != v[1] { ui.replyMaxOffset = v[1] }
                ui.replyGeometryChanged()
            }
            // Exactly the text's height, capped; a ScrollView's own ideal height can go stale.
            // What you reveal of the history is added to it.
            .modifier(ReplyHeight(ui: ui))
            // More chat above or below fades out at that edge.
            .modifier(EdgeFade())
            .onChange(of: ui.mode, initial: true) { _, mode in ui.historyFollows(mode) }
            .onChange(of: r.text) {
                // Follow the stream only while you are at its end: reading further up stays put.
                if r.streaming, ui.replyOffset >= ui.replyMaxOffset - 24 {
                    ui.scrollReply(to: .bottom, animation: Motion.content)
                }
            }
            if !r.images.isEmpty {
                ReplyImages(store: store, images: r.images)
                    .transition(.blurReplace)
            }
        } else if ui.layoutMode == .expanded {
            Text("No reply yet").font(.callout).foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    @ViewBuilder private func requestCard(_ req: Store.PendingRequest) -> some View {
        // A question in T3's indigo, an approval in amber, with T3's sidebar labels.
        let isQuestion = req.kind == "user_input"
        let stateColor = isQuestion ? ThreadRow.indigo : ThreadRow.amber
        let questions = isQuestion ? (req.item?["questions"].array ?? []).map(UserInputQuestion.init) : []
        let step = questions.isEmpty ? 0 : min(max(ui.questionStep[req.id] ?? 0, 0), questions.count - 1)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(isQuestion ? "Awaiting Input" : "Pending Approval")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(stateColor)
                Spacer(minLength: 8)
                if questions.count > 1 {
                    // Back to the question before; its place stays on the first one, so nothing moves.
                    Button { ui.onPreviousQuestion?() } label: {
                        Image(systemName: "chevron.left").font(.system(size: 10, weight: .semibold))
                            .frame(width: 18, height: 18).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .opacity(step > 0 ? 1 : 0)
                    .disabled(step == 0)
                    Text("\(step + 1)/\(questions.count)")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .contentTransition(.numericText(value: Double(step)))
                }
            }
            if isQuestion {
                if !questions.isEmpty {
                    questionStep(questions, step: step, request: req.id)
                }
            } else {
                Text(approvalTitle(req)).font(.callout.weight(.semibold))
                if let detail = approvalDetail(req) {
                    Text(detail).font(.system(size: 12, design: .monospaced)).lineLimit(8)
                        .textSelection(.enabled)
                        .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 10).fill(.black.opacity(0.35)))
                        .transition(.blurReplace)
                }
                // ⏎ accepts, ⌘⏎ accepts for the session, ⌘⌫ declines (see `handleKey`).
                HStack(spacing: 8) {
                    Button("Decline") { Task { await store.respond(decision: "decline", request: req.id) } }
                        .buttonStyle(.glass)
                    Spacer()
                    Button("For session") { Task { await store.respond(decision: "acceptForSession", request: req.id) } }
                        .buttonStyle(.glass)
                    Button("Accept") { Task { await store.respond(decision: "accept", request: req.id) } }
                        .buttonStyle(.glassProminent)
                        .tint(.orange)
                }
                .controlSize(.small)
            }
        }
        .padding(12)
        .glassEffect(.regular.tint(stateColor.opacity(0.22)), in: .rect(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(stateColor.opacity(0.35), lineWidth: 1))
        .glassEffectID("request", in: glass)
    }

    /// The question the card shows, and the button that goes on: Next, or Send on the last.
    @ViewBuilder private func questionStep(_ questions: [UserInputQuestion], step: Int, request: String) -> some View {
        let q = questions[step]
        let last = step == questions.count - 1
        // As in T3: Next needs this question answered, Send needs every one.
        let ready = last ? UserInputQuestion.answers(questions) { draft(request, $0) } != nil
                         : q.isAnswered(draft(request, q.id))
        let scrollTarget: String? = switch ui.cardFocus {
        case .option(let i): "option-\(i)"
        case .field: "field"
        case .none: nil
        }
        CardScroll(reset: request, cap: questionCap, target: scrollTarget) {
            question(q, request: request)
                .id("step-\(step)")
                // The new question blurs in; the old one is gone at once, so only one answer field
                // is there to take the keys.
                .transition(AnyTransition.asymmetric(insertion: AnyTransition(.blurReplace), removal: .identity))
        }
        HStack {
            if ui.answersFailed {
                Label("Not sent", systemImage: "exclamationmark.circle.fill")
                    .font(.caption).foregroundStyle(.red).transition(.blurReplace)
            }
            Spacer()
            Button(!last ? "Next" : ui.answersFailed ? "Send again" : questions.count == 1 ? "Send answer" : "Send answers") {
                ui.onAdvanceQuestion?() // ⏎ too, and ⌘⏎ sends; see `handleKey`
            }
            .disabled(!ready || ui.answersSending)
            .buttonStyle(.glassProminent)
        }
    }

    /// The most a question takes in the card before it scrolls, so the reply and the message
    /// field keep their room in the island's fixed height.
    private var questionCap: CGFloat { ui.layoutMode == .expanded ? max(120, bodyHeight - 250) : 200 }

    @ViewBuilder private func question(_ q: UserInputQuestion, request: String) -> some View {
        let d = draft(request, q.id)
        let key = Self.draftKey(request, q.id)
        let cursor: Int? = if case .option(let i) = ui.cardFocus { i } else { nil }
        VStack(alignment: .leading, spacing: 6) {
            Text(q.title).font(.callout.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
            if !q.options.isEmpty {
                OptionList(options: q.options.map { (q.value(of: $0), $0.label) }, multi: q.multiSelect,
                           selected: q.options.map(q.value(of:)).filter { q.isPicked($0, in: d) },
                           cursor: cursor) { ui.onPickOption?($0) }
            }
            if q.allowCustomAnswer {
                TextField(q.options.isEmpty ? "Your answer" : "Or type your own answer",
                          text: Binding(get: { q.customText(draft(request, q.id)) },
                                        set: { ui.answerDrafts[key] = q.settingCustom($0, on: draft(request, q.id)) }),
                          axis: .vertical)
                    .lineLimit(1...4)
                    .textFieldStyle(.plain)
                    .padding(8)
                    .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 10))
                    // A click in the field takes the keys from the options.
                    .simultaneousGesture(TapGesture().onEnded { ui.cardFocus = .field })
                    .id("field")
            }
        }
        .padding(.bottom, 1)
    }

    private static func draftKey(_ request: String, _ question: String) -> String { request + "\u{1F}" + question }

    private func draft(_ request: String, _ question: String) -> AnswerDraft {
        ui.answerDrafts[Self.draftKey(request, question)] ?? AnswerDraft()
    }

    /// The input shows whenever the island is open on a chat, so you see where you type. It
    /// is out of sight only without a chat, and while the agent asks for an answer and you
    /// have typed nothing: then it is mounted (so it holds keyboard focus) but collapsed.
    private var input: some View {
        let typing = !ui.draft.isEmpty || !ui.clips.isEmpty || ui.landing
            || (store.pendingRequest == nil && store.destination != nil)
        // Selections sit in the text as chips, where the caret was (see `DraftField`).
        return VStack(alignment: .leading, spacing: 8) {
            // The pictures of the message, as T3's field shows them: above the text.
            if !ui.clips.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(ui.clips) { clip in
                            ClipThumb(clip: clip, open: ui.editingClip == clip.id, pointed: ui.hoveredClip == clip.id,
                                      onOpen: {
                                          guard clip.t3 == nil else { return } // T3's own: no comment
                                          withAnimation(Motion.content) { ui.editingClip = ui.editingClip == clip.id ? nil : clip.id }
                                      },
                                      onRemove: {
                                          withAnimation(Motion.snappy) { ui.clips.removeAll { $0.id == clip.id } }
                                          ui.onRequestFocus?()
                                      })
                                .transition(.blurReplace.combined(with: .scale(0.6)))
                        }
                    }
                }
                .scrollIndicators(.never)
                .transition(.blurReplace)
            }
            DraftField(ui: ui, draft: ui.draft, clips: ui.clips,
                          labels: ui.clips.map { $0.comment.isEmpty ? $0.label : $0.comment },
                          editing: ui.editingClip, landing: ui.landing, vocabulary: ui.composer.vocabulary,
                          onSubmit: { ui.onSend?() })
            .overlay(alignment: .topLeading) {
                if ui.draft.isEmpty && ui.clips.isEmpty {
                    Text("Message").font(.system(size: 14)).foregroundStyle(.tertiary).allowsHitTesting(false)
                }
            }
        }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .glassEffect(typing ? .regular.interactive() : .identity, in: .rect(cornerRadius: 16))
            .glassEffectID("field", in: glass) // morphs into the ⌘K search field
            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { frames.field = $0 }
            .frame(height: typing ? nil : 0, alignment: .top)
            .clipped()
            .opacity(typing ? 1 : 0)
            .blur(radius: typing ? 0 : 6)
            .scaleEffect(typing ? 1 : 0.96, anchor: .top)
            // Collapsing can drop keyboard focus; take it back so the next key types.
            .onChange(of: typing, initial: true) { _, now in
                ui.inputShows = now
                if !now { ui.onRequestFocus?() }
                ui.onTypingChange?(now)
            }
            .animation(Motion.open, value: typing)
    }

    /// What a `/` command did, for a moment, over the reply's top corner. Fixed colours, so
    /// it reads the same on any background.
    @ViewBuilder private var composerNotice: some View {
        if ui.layoutMode == .expanded, let text = store.notice {
            Text(text).font(.caption.weight(.medium)).foregroundStyle(Color.white).lineLimit(1)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Capsule().fill(Color(white: 0.17)))
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5))
                .padding(6)
                .allowsHitTesting(false)
                .transition(.opacity)
        }
    }

    private var picker: some View {
        ChatPicker(store: store, ui: ui.picker, glass: glass, onPick: pick(index:),
                   onMove: ui.draft.isEmpty && ui.clips.isEmpty ? nil : ui.onMoveDraft)
    }

    private func protocolBanner(_ b: Store.ProtocolBreak) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("T3 protocol changed").font(.callout.weight(.semibold)).foregroundStyle(.orange)
            Text(b.reason).font(.caption).foregroundStyle(.secondary).lineLimit(3)
            HStack {
                Button("Dismiss") { withAnimation(Motion.content) { store.dismissProtocolBreak() } }
                    .buttonStyle(.glass)
                Spacer()
                Button("Open fix draft in T3") { store.openFixDraft() }
                    .buttonStyle(.glassProminent).tint(.orange)
            }.controlSize(.small)
        }
        .padding(12)
        .glassEffect(.regular.tint(.orange.opacity(0.18)), in: .rect(cornerRadius: 18))
        .glassEffectID("banner", in: glass)
    }

    // MARK: Helpers

    private func pick(index: Int) {
        let list = store.pickerRows(ui.picker)
        guard list.indices.contains(index) else { return }
        withAnimation(Motion.content) {
            store.focusedThreadId = list[index]["key"].string
            ui.pickerOpen = false
            ui.picker.query = ""
            ui.picker.index = 0
        }
        ui.onRequestFocus?()
    }

    private func approvalTitle(_ req: Store.PendingRequest) -> String {
        switch req.item?["requestKind"].string ?? req.kind {
        case "command": return "Run this command?"
        case "file-change": return "Allow this file change?"
        case "file-read": return "Allow reading this file?"
        case "mcp-elicitation": return "\(req.item?["appName"].string ?? "A tool") is asking"
        default: return "Approval needed"
        }
    }

    private func approvalDetail(_ req: Store.PendingRequest) -> String? {
        let item = req.item
        let parts = [item?["prompt"].string, item?["reason"].string, item?["title"].string, item?["input"].string]
            .compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    /// One button per missing permission; each opens System Settings on that list.
    private var permissionRow: some View {
        HStack(spacing: 8) {
            ForEach(ui.missingPermissions) { permission in
                Button { ui.onOpenPermission?(permission) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "lock.fill").font(.system(size: 10, weight: .semibold))
                        Text(permission.title).font(.callout)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .glassEffect(.regular.tint(.orange.opacity(0.25)).interactive(), in: .capsule)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .transition(.blurReplace.combined(with: .scale(0.9)))
            }
        }
        .animation(Motion.content, value: ui.missingPermissions)
    }

    /// The picture of the selection you clicked, in the text or in the tray, with its comment. ⏎ and Esc go back to the message.
    private var clipRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let clip = ui.clips.first(where: { $0.id == ui.editingClip }) {
                Image(nsImage: clip.thumbnail)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: 240, alignment: .leading)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .id(clip.id)
                    .transition(.blurReplace)
            }
            if let i = ui.clips.firstIndex(where: { $0.id == ui.editingClip }) {
                TextField("Comment on this selection", text: Binding(
                    get: { ui.clips.indices.contains(i) ? ui.clips[i].comment : "" },
                    set: { if ui.clips.indices.contains(i) { ui.clips[i].comment = $0 } }), axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .lineLimit(1...4)
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .background(.white.opacity(0.08), in: .rect(cornerRadius: 10))
                    .onSubmit {
                        withAnimation(Motion.content) { ui.editingClip = nil }
                        ui.onRequestFocus?()
                    }
                    .id(ui.editingClip)
                    .transition(.blurReplace)
            }
        }
        .animation(Motion.content, value: ui.editingClip)
        .animation(Motion.snappy, value: ui.hoveredClip)
    }

    /// A reply in full text; the agent's thinking or current step dimmed; and before its
    /// first step, a softly pulsing "Thinking".
    @ViewBuilder private func replyText(_ r: Store.Reply) -> some View {
        // Trimmed: replies often end in blank lines, which would show as empty space.
        let text = r.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if r.thinking && text.isEmpty {
            ThinkingLabel()
        } else if r.thinking {
            Text(markdown(text))
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        } else {
            ReplyContent(text: text, baseDir: store.targetThread?["worktreePath"].string
                         ?? store.project(for: store.targetThread)?["workspaceRoot"].string)
        }
    }

    /// A solid green circle, so it stands out from the grey controls: a newer release is out.
    /// One click installs it and relaunches; a spinner shows while it installs.
    private func updateButton(_ updater: Updater) -> some View {
        let installing: Bool = { if case .installing = updater.state { return true }; return false }()
        return Button { updater.install() } label: {
            ZStack {
                Circle().fill(Color(red: 0.16, green: 0.78, blue: 0.38))
                if installing {
                    ProgressView().controlSize(.mini).tint(.white)
                } else {
                    Image(systemName: "arrow.down").font(.system(size: 11, weight: .heavy)).foregroundStyle(.white)
                }
            }
            .frame(width: 22, height: 22)
            .shadow(color: Color(red: 0.16, green: 0.78, blue: 0.38).opacity(0.6), radius: 6)
            .padding(6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(installing)
    }

    /// A bare icon inside a 34pt hit area; it brightens under the pointer.
    private func headerButton(_ symbol: String, action: @escaping () -> Void) -> some View {
        HeaderIcon(symbol: symbol, action: action) { ui.overHeaderButton = $0 }
    }

    private func markdown(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(s)
    }
}

/// Options for a question, with a radio symbol that morphs on selection. The option the
/// keys are on has the chat list's quiet highlight, which slides between rows.
private struct OptionList: View {
    let options: [(value: String, label: String)]
    /// Checkboxes in place of radio buttons.
    let multi: Bool
    let selected: [String]
    /// The option the keys are on, if they are on one.
    let cursor: Int?
    let onPick: (Int) -> Void
    @Namespace private var highlight

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(options.enumerated()), id: \.element.value) { i, option in
                let on = selected.contains(option.value)
                Button { onPick(i) } label: {
                    HStack(alignment: .firstTextBaseline) {
                        Image(systemName: multi ? (on ? "checkmark.square.fill" : "square")
                                                : (on ? "largecircle.fill.circle" : "circle"))
                            .contentTransition(.symbolEffect(.replace))
                        Text(option.label).multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background {
                        if cursor == i {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(.white.opacity(0.12))
                                .matchedGeometryEffect(id: "cursor", in: highlight)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .font(.callout)
                .id("option-\(i)")
            }
        }
        // The text lines up with the question; the highlight reaches past it.
        .padding(.horizontal, -8)
        .animation(Motion.select, value: cursor)
    }
}

/// The shown question, scrolled inside the card when it is taller than `cap`. Its height only
/// grows while one request shows, so stepping back to a shorter question moves nothing.
private struct CardScroll<Content: View>: View {
    /// The request; a new one measures again.
    let reset: String
    let cap: CGFloat
    /// The row the keys are on, kept in view.
    let target: String?
    @ViewBuilder let content: Content
    @State private var tallest: CGFloat = 0

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                content
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { h in
                        if h > tallest { tallest = h }
                    }
            }
            .scrollIndicators(.automatic)
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(max(tallest, 1), cap))
            .modifier(EdgeFade(length: 18))
            .onChange(of: target) { _, id in
                guard let id else { return }
                withAnimation(Motion.snappy) { proxy.scrollTo(id) }
            }
            .onChange(of: reset) { tallest = 0 }
        }
    }
}

/// A message replacing another: the old one leaves upward, the new one arrives from
/// below, both fading through a blur.
struct MessageChange: Transition {
    var distance: CGFloat = 18

    func body(content: Content, phase: TransitionPhase) -> some View {
        content
            .offset(y: phase == .willAppear ? distance : phase == .didDisappear ? -distance : 0)
            .opacity(phase.isIdentity ? 1 : 0)
            .blur(radius: phase.isIdentity ? 0 : 8)
    }
}

/// "Thinking", gently pulsing, while a run has started but has no step or reply yet.
/// "Thinking", pulsing softly. The pulse is read off the clock, not a repeating animation:
/// one started on appear also took the label's position change with it while the open island
/// laid out, so the label slid and faded in a loop, once a pulse.
private struct ThinkingLabel: View {
    var body: some View {
        TimelineView(.animation) { context in
            // 0…1 and back, 2.2 s a cycle, eased as the old pulse was.
            let t = context.date.timeIntervalSinceReferenceDate
            let phase = (1 - cos(t * .pi / 1.1)) / 2
            Text("Thinking")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .opacity(0.9 - 0.45 * phase)
        }
    }
}

/// Images of the shown exchange as thumbnails; hovering one shows it larger underneath.
private struct ReplyImages: View {
    let store: Store
    let images: [JSON]
    @State private var hovered: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ForEach(images.compactMap { $0["id"].string }, id: \.self) { id in
                    thumbnail(id)
                        .task(id: id) { await store.loadImage(id) }
                        .onHover { inside in
                            withAnimation(Motion.snappy) {
                                if inside { hovered = id } else if hovered == id { hovered = nil }
                            }
                        }
                }
            }
            if let id = hovered, let image = store.attachmentImages[id] {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: 240, alignment: .leading)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .id(id)
                    .transition(.blurReplace)
            }
        }
        .animation(Motion.content, value: hovered)
    }

    @ViewBuilder private func thumbnail(_ id: String) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        ZStack {
            if let image = store.attachmentImages[id] {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                    .transition(.opacity)
            } else {
                shape.fill(.white.opacity(0.08))
            }
        }
        .frame(width: 64, height: 44)
        .clipShape(shape)
        .overlay(shape.strokeBorder(.white.opacity(0.15)))
        .animation(Motion.content, value: store.attachmentImages[id] != nil)
    }
}

/// A header icon with no background: grey, white under the pointer.
private struct HeaderIcon: View {
    let symbol: String
    let action: () -> Void
    var onHover: (Bool) -> Void = { _ in }
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 12, weight: .semibold))
                .contentTransition(.symbolEffect(.replace))
                .foregroundStyle(hovering ? .primary : .secondary)
                .frame(width: 22, height: 22)
                .padding(6)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0; onHover($0) }
        .onDisappear { onHover(false) }
        .animation(Motion.snappy, value: hovering)
    }
}

/// One picture in the tray above the message. A click opens it with its comment; the cross,
/// which shows under the pointer, takes it out of the message.
private struct ClipThumb: View {
    let clip: Clip
    let open: Bool
    /// The pointer is on this selection's chip in the text.
    let pointed: Bool
    let onOpen: () -> Void
    let onRemove: () -> Void
    @State private var hovering = false

    var body: some View {
        Image(nsImage: clip.thumbnail)
            .resizable()
            .aspectRatio(contentMode: .fill)
            .frame(width: 48, height: 48)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(open ? Color.accentColor : .white.opacity(pointed || hovering ? 0.45 : 0.14),
                                  lineWidth: open ? 1.5 : 1)
            }
            .overlay(alignment: .topTrailing) {
                Button(action: onRemove) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .frame(width: 16, height: 16)
                        .background(.black.opacity(0.7), in: .rect(cornerRadius: 5))
                }
                .buttonStyle(.plain)
                .padding(3)
                .opacity(hovering ? 1 : 0)
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: onOpen)
            .onHover { hovering = $0 }
            .animation(Motion.snappy, value: hovering)
            .animation(Motion.snappy, value: open)
            .accessibilityLabel(clip.comment.isEmpty ? clip.label : clip.comment)
    }
}

/// Where a selection that was sent at once went.
struct SentNotice: Equatable {
    let id = UUID()
    var thumbnail: NSImage
    var title: String
    /// Routing chose the chat, not the user: the name is in the accent colour.
    var routed: Bool
    /// It went to a new chat: the project's name, with a plus in place of the arrow.
    var newChat = false
    /// Routing chose the chat: a quiet "Wrong?" control (`WrongRouteControl`), with the
    /// wrong-route shortcut's keys when one is set.
    var wrongRoute = false
    var wrongKeys: String?
    /// The pointer is on the "Wrong?" control.
    var hover = false

    static func == (a: SentNotice, b: SentNotice) -> Bool { a.id == b.id && a.hover == b.hover }
}

/// The closed notch, widened: the selection's picture left of the notch, the arrow and the
/// chat's name right of it. It says only what happened, so it comes after the send succeeded.
struct SentNoticeView: View {
    let notice: SentNotice
    let notchWidth: CGFloat
    let height: CGFloat

    /// The room added on each side of the notch.
    static let wing: CGFloat = 120
    /// The picture's place in the left wing, from its outer edge.
    static let thumbInset: CGFloat = 12
    static func thumbSize(notchHeight: CGFloat) -> CGSize { CGSize(width: 30, height: max(notchHeight - 12, 12)) }

    var body: some View {
        let thumb = Self.thumbSize(notchHeight: height)
        HStack(spacing: 0) {
            Image(nsImage: notice.thumbnail)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: thumb.width, height: thumb.height)
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(.white.opacity(0.2), lineWidth: 0.5))
                .padding(.leading, Self.thumbInset)
                .frame(width: Self.wing, alignment: .leading)
                .overlay(alignment: .trailing) {
                    // The wrong-route control, in the free part of the wing: in the layout from the
                    // start, so nothing moves. `WrongRouteControl` takes its click.
                    if notice.wrongRoute {
                        Text(notice.wrongKeys.map { "Wrong? \($0)" } ?? "Wrong?").font(.system(size: 9, weight: .medium))
                            .foregroundStyle(.white.opacity(notice.hover ? 0.85 : 0.4)).lineLimit(1).fixedSize()
                            .padding(.trailing, 8)
                            .animation(Motion.snappy, value: notice.hover)
                    }
                }
            Color.clear.frame(width: notchWidth)
            HStack(spacing: 5) {
                Image(systemName: notice.newChat ? "plus" : "arrow.turn.down.right").font(.system(size: 10, weight: .semibold))
                Text(notice.title).font(.system(size: 12, weight: .semibold)).lineLimit(1).truncationMode(.tail)
            }
            .foregroundStyle(notice.routed ? Color.accentColor : Color.white.opacity(0.9))
            .padding(.leading, 8)
            .padding(.trailing, 12)
            .frame(width: Self.wing, alignment: .leading)
        }
        .frame(height: height)
        .environment(\.colorScheme, .dark)
    }
}
