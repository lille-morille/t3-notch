import AppKit
import ScreenCaptureKit
import SwiftUI

// The parts of select mode that stand on their own: the event tap that takes the scroll and
// the click while ⌃⌥ is held, the capture that leaves the overlay out, and the comment field.
// The mode itself is in `ClipController` (ClipMode.swift), which shares its element picking
// with clip mode.

// MARK: - Event tap

/// Sees the session's mouse events before the app under the pointer does, and can keep them
/// from it. A global `NSEvent` monitor only watches, so the app would scroll and take the
/// ⌃-click (a right click) too.
///
/// It runs on the main run loop and only while select mode shows, so nothing sits in the
/// event path otherwise. It needs Accessibility; without it, `init` returns nil.
@MainActor
final class EventTap {
    private var port: CFMachPort?
    private var source: CFRunLoopSource?
    /// Returns true to keep the event from the app.
    fileprivate let handler: (CGEventType, CGEvent) -> Bool
    /// macOS turned the tap off for a moment, so events were missed: a button that went down
    /// may have gone up unseen.
    var onMissedEvents: (() -> Void)?
    /// The taps that run now, by address. The callback holds no reference to its tap, and an
    /// event that was already on its way can arrive after `stop` and after the tap is gone:
    /// the callback asks here before it touches the tap.
    fileprivate static var live = Set<UnsafeMutableRawPointer>()

    init?(_ types: [CGEventType], handler: @escaping (CGEventType, CGEvent) -> Bool) {
        self.handler = handler
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << CGEventMask($1.rawValue)) }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                           eventsOfInterest: mask, callback: eventTapCallback,
                                           userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return nil }
        self.port = port
        Self.live.insert(Unmanaged.passUnretained(self).toOpaque())
        source = CFMachPortCreateRunLoopSource(nil, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
    }

    /// Stops the tap for good. The callback holds no reference, so stop before letting go.
    func stop() {
        guard let port else { return }
        Self.live.remove(Unmanaged.passUnretained(self).toOpaque())
        CGEvent.tapEnable(tap: port, enable: false)
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        CFMachPortInvalidate(port)
        self.port = nil
        source = nil
    }

    /// macOS turns a tap off when its callback is slow; turn it on again.
    fileprivate func enable() {
        if let port { CGEvent.tapEnable(tap: port, enable: true) }
    }

    isolated deinit { stop() }
}

private func eventTapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent,
                              refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    // The tap's source is on the main run loop, so this runs on the main thread.
    nonisolated(unsafe) let event = event
    nonisolated(unsafe) let refcon = refcon
    let keep = MainActor.assumeIsolated {
        // A late event of a tap that stopped: let it through, and do not touch the tap.
        guard let refcon, EventTap.live.contains(refcon) else { return false }
        let tap = Unmanaged<EventTap>.fromOpaque(refcon).takeUnretainedValue()
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            tap.enable()
            tap.onMissedEvents?()
            return false
        }
        return tap.handler(type, event)
    }
    return keep ? nil : Unmanaged.passUnretained(event)
}

// MARK: - Capture

/// Captures the screens without T3 Notch's own windows, so the overlay that shows while you
/// select is not in the picture.
enum ScreenCapture {
    struct Content: @unchecked Sendable {
        let value: SCShareableContent
    }

    /// What is on screen now. Slow enough (tens of milliseconds) to ask for ahead of time.
    static func content() async -> Content? {
        (try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)).map(Content.init)
    }

    /// One frame per screen. `ahead` is content asked for earlier; it must list T3 Notch,
    /// or it is asked for again. An image is nil when its screen could not be captured.
    @MainActor
    static func screens(_ ahead: Content?, island: Bool = false) async -> [ClipState.Frozen] {
        let me = ProcessInfo.processInfo.processIdentifier
        var found = ahead
        if found?.value.applications.contains(where: { $0.processID == me }) != true { found = await content() }
        guard let content = found?.value else { return [] }
        let mine = content.applications.filter { $0.processID == me }
        // The island itself is picked: it is in the picture. The overlays of select mode are not.
        let kept = island ? IslandWindow.current.map { own in content.windows.filter { $0.windowID == own.id } } ?? [] : []
        var out: [ClipState.Frozen] = []
        for screen in NSScreen.screens {
            let rect = ClipController.globalRect(of: screen)
            var image: CGImage?
            if let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
               let display = content.displays.first(where: { $0.displayID == id }) {
                let filter = SCContentFilter(display: display, excludingApplications: mine, exceptingWindows: kept)
                let config = SCStreamConfiguration()
                let scale = CGFloat(filter.pointPixelScale)
                config.width = Int(rect.width * scale)
                config.height = Int(rect.height * scale)
                config.showsCursor = false
                image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            }
            out.append(.init(rect: rect, image: image))
        }
        return out
    }
}

// MARK: - Comment field

/// Routing's answer on the comment card: the last opened chat and the chat the model chose or
/// suggests. The selection goes to one of them; ⇥ (or a click on the chip) swaps.
struct CardRoute: Equatable {
    /// The last opened chat: where the selection goes without routing.
    var stay: Chat
    /// The chat the model chose (routed) or suggests.
    var model: Chat
    /// The selection goes to the model's chat.
    var toModel: Bool
    /// The user swapped: a later answer of the model does not change it.
    var chosen = false

    struct Chat: Equatable {
        var key: String
        var title: String
        /// Quiet, after the title where the selection goes: the model a new chat starts with.
        var detail: String?
    }

    /// Where the selection goes now.
    var destination: Chat { toModel ? model : stay }
    /// The other one, on the chip.
    var other: Chat { toModel ? stay : model }

    /// What an answer says, for these two chats: routed (`toModel`), a suggestion, or nothing.
    static func from(_ answer: RouteAnswer, lastOpened: Chat, title: (String) -> String?, detail: String? = nil) -> CardRoute? {
        if let to = answer.destination(lastOpened: lastOpened.key), let t = title(to) {
            return CardRoute(stay: lastOpened, model: Chat(key: to, title: t, detail: detail), toModel: true)
        }
        if let to = answer.suggestion(lastOpened: lastOpened.key), let t = title(to) {
            return CardRoute(stay: lastOpened, model: Chat(key: to, title: t, detail: detail), toModel: false)
        }
        return nil
    }
}

/// Select mode's comment field: what you write goes with the selection, to the island or
/// straight to the chat. It looks like a piece of the island, and shows the chat it goes to
/// and what ⏎ and ⌘⏎ do. A click on that chat, or the chat list's shortcut, opens the
/// island's chat list beside the card to pick another.
///
/// With routing's answer the chat row has a chip: the left name is where the selection goes,
/// the chip the other candidate, and ⇥ swaps them. Accent means the model chose or suggests
/// that chat. The row keeps its height, so the field never moves when an answer comes.
struct CommentCard: View {
    @Bindable var state: ClipState
    @State private var overChat = false
    @State private var overChip = false

    static let width: CGFloat = 320
    static var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 16, style: .continuous) }
    /// The chat row's height, with or without a chip.
    static let rowHeight: CGFloat = 18
    /// Drawn to a picture by `--render-card`.
    nonisolated(unsafe) static var rendering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if Self.rendering {
                // `--render-card`: an AppKit field does not draw offscreen.
                Text(state.comment.isEmpty ? "Add a comment" : state.comment).font(.system(size: 14))
                    .foregroundStyle(state.comment.isEmpty ? .tertiary : .primary)
            } else {
                TextField("Add a comment", text: $state.comment, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .lineLimit(1...6)
            }
            chatRow
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
        .frame(width: Self.width, alignment: .leading)
        .modifier(CardSurface())
    }

    private var chatRow: some View {
        let route = state.route
        let accent = route?.toModel == true
        let name = route?.destination.title ?? (state.destination.isEmpty ? "No chat" : state.destination)
        // A new chat in a project: a plus in place of the arrow.
        let isNew = route.map { Store.isNewChat($0.destination.key) } ?? state.destinationIsNew
        return HStack(spacing: 8) {
            // The two names share the room the key hint leaves; each keeps its own width when
            // it fits, and a long one ends in an ellipsis.
            HStack(spacing: 6) {
                Button { state.onChats?(!state.chatsOpen) } label: {
                    HStack(spacing: 5) {
                        Image(systemName: isNew ? "plus" : "arrow.turn.down.right")
                            .contentTransition(.symbolEffect(.replace))
                        Text(name).lineLimit(1).truncationMode(.tail)
                            .contentTransition(.opacity)
                            .layoutPriority(1)
                        if let detail = route?.destination.detail {
                            Text(detail).lineLimit(1).foregroundStyle(Color.primary.opacity(0.45))
                        }
                        if route == nil {
                            Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                                .rotationEffect(.degrees(state.chatsOpen ? 180 : 0))
                                .transition(.opacity)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(accent ? AnyShapeStyle(Color.accentColor)
                                 : overChat || state.chatsOpen ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .onHover { overChat = $0 }
                // With a model after the name, the chip gives up room first.
                .layoutPriority(route?.destination.detail == nil ? 0 : 1)
                if let route {
                    chip(route.other, accent: !route.toModel)
                        .transition(.opacity.combined(with: .scale(0.92, anchor: .leading)))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // What the keys do, as set in Settings → Select. Beside a chip only ⏎'s, so the
            // row fits.
            Text(hint(short: route != nil))
                .foregroundStyle(.tertiary).fixedSize()
                .contentTransition(.opacity)
        }
        .font(.system(size: 11))
        .frame(height: Self.rowHeight)
        .animation(Motion.snappy, value: state.destination)
        .animation(Motion.snappy, value: route)
        .animation(Motion.snappy, value: state.chatsOpen)
        .animation(Motion.snappy, value: overChat)
        .animation(Motion.snappy, value: overChip)
    }

    /// The other candidate: quiet for the chat it came from, accent-tinted for a suggestion.
    private func chip(_ chat: CardRoute.Chat, accent: Bool) -> some View {
        Button { state.onSwap?() } label: {
            HStack(spacing: 4) {
                Text("⇥").opacity(0.55)
                if Store.isNewChat(chat.key) { Image(systemName: "plus").font(.system(size: 9, weight: .semibold)) }
                Text(chat.title).lineLimit(1).truncationMode(.tail)
            }
            .padding(.horizontal, 6)
            .frame(height: Self.rowHeight - 2)
            .foregroundStyle(accent ? AnyShapeStyle(Self.lightAccent) : AnyShapeStyle(.secondary))
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(accent ? Color.accentColor.opacity(overChip ? 0.24 : 0.16) : .white.opacity(overChip ? 0.13 : 0.08)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { overChip = $0 }
        .help("⇥ \(chat.title)")
    }

    /// The accent, lighter, for text on an accent tint.
    static var lightAccent: Color { Color.accentColor.mix(with: .white, by: 0.4) }

    private func hint(short: Bool) -> String {
        let add = "⏎ add", send = "⏎ send"
        if short { return state.enterSends ? send : add }
        return state.enterSends ? "⏎ send  ⌘⏎ add" : "⏎ add  ⌘⏎ send"
    }
}

/// The comment card's black piece of island.
struct CardSurface: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(.black, in: CommentCard.shape)
            .overlay(CommentCard.shape.strokeBorder(.white.opacity(0.12), lineWidth: 1))
            .shadow(color: .black.opacity(0.4), radius: 18, y: 8)
            .environment(\.colorScheme, .dark)
    }
}

/// The island's chat list, attached to the comment card: the same search, rows and keys.
/// A pick changes where the selection goes, as ⇥ does.
struct CardChats: View {
    let store: Store
    let state: ClipState
    @Namespace private var glass

    static let maxHeight: CGFloat = 300

    /// As tall as its rows, up to `maxHeight`: the search field, the gap under it, the rows
    /// as laid out, and the padding.
    static func height(_ picker: PickerState) -> CGFloat {
        let rows = picker.rowFrames.filter { $0.key < picker.count }.map(\.value.maxY).max() ?? 0
        return min(maxHeight, 8 + 38 + 10 + rows + 8)
    }

    var body: some View {
        ChatPicker(store: store, ui: state.picker, glass: glass) { state.onChatPicked?($0) }
            .padding(8)
            .frame(width: CommentCard.width, height: Self.height(state.picker), alignment: .top)
            .modifier(CardSurface())
            .animation(Motion.content, value: Self.height(state.picker))
    }
}

/// Where the comment card goes: beside the selection, never on it while there is room.
enum CommentPlacement {
    static let gap: CGFloat = 8
    static let margin: CGFloat = 10
    /// Clear of the menu bar and the notch.
    static let top: CGFloat = 40
    /// Room kept for the card at its tallest (six lines), so typing never makes it change sides.
    static let tallest: CGFloat = 168

    /// The card's top-left corner on the screen. Below the selection first, left edges in
    /// line; then above, to the right and to the left; inside the selection's bottom edge
    /// when it fills the screen. `clearAbove` is the room the selection's label takes.
    ///
    /// Below and beside, the card's top edge stays put and it grows downward as you type.
    /// Above and inside, its bottom edge stays put, so it never grows onto the selection.
    static func origin(card: CGSize, beside s: CGRect, in screen: CGSize, clearAbove: CGFloat) -> CGPoint {
        let tall = max(card.height, tallest)
        let x = min(max(s.minX, margin), screen.width - card.width - margin)
        if s.maxY + gap + tall <= screen.height - margin {
            return CGPoint(x: x, y: s.maxY + gap)
        }
        let bottom = s.minY - clearAbove - gap
        if bottom - tall >= top {
            return CGPoint(x: x, y: bottom - card.height)
        }
        let y = min(max(s.minY, top), screen.height - tall - margin)
        if s.maxX + gap + card.width <= screen.width - margin {
            return CGPoint(x: s.maxX + gap, y: y)
        }
        if s.minX - gap - card.width >= margin {
            return CGPoint(x: s.minX - gap - card.width, y: y)
        }
        return CGPoint(x: min(max(s.midX - card.width / 2, margin), screen.width - card.width - margin),
                       y: min(s.maxY, screen.height) - margin - 2 - card.height)
    }
}

/// Where the open island is on the screen, so select mode can pick the island itself. Set on
/// the main thread, read on the probe's queue.
enum IslandWindow {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var value: (id: CGWindowID, rect: CGRect)?

    /// The island's window and its visible rectangle (top-left origin), or nil while it is closed.
    static var current: (id: CGWindowID, rect: CGRect)? {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }
}
