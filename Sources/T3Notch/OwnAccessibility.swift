import AppKit
import Synchronization

/// An Accessibility call to T3 Notch's own process does not go to another process: AppKit
/// answers it in this process, on the thread that makes the call. The app's views belong to
/// the main thread, and Swift 6 stops the app (EXC_BREAKPOINT in `_dispatch_assert_queue_fail`)
/// when a main-actor method runs on another thread. Select mode once asked the system-wide
/// element at the pointer from its probe queue; over the ear, AppKit asked `EarHitView` for its
/// role on that queue, and the app stopped.
///
/// So a call from a background queue that can reach the app's own windows goes through `run`.
/// The main thread never waits on the queues that call it (select mode's probe queue, the pick
/// reader, the new-chat ranking), so the hop can not deadlock. `--ax-thread-check` checks it.
enum OwnAccessibility {
    nonisolated static let pid = ProcessInfo.processInfo.processIdentifier

    /// Runs `work` on the main thread when it can reach this app (`own`) and this is not the
    /// main thread; else here.
    nonisolated static func run<T>(_ own: Bool, _ work: () -> T) -> T {
        guard own, !Thread.isMainThread else { return work() }
        return DispatchQueue.main.sync(execute: work)
    }

    /// `run` for a call to the app `pid`.
    nonisolated static func run<T>(pid: pid_t, _ work: () -> T) -> T { run(pid == Self.pid, work) }

    /// Some window of this app holds the point (top-left screen coordinates), so the window
    /// server's hit test there can answer in this process.
    nonisolated static func ownWindow(at p: CGPoint, in list: [[String: Any]]) -> Bool {
        list.contains { w in
            (w[kCGWindowOwnerPID as String] as? pid_t) == pid
                && (w[kCGWindowBounds as String] as? [String: CGFloat])
                    .flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) }?.contains(p) == true
        }
    }
}

/// A value a view keeps for its accessibility overrides, which AppKit may call from any thread:
/// set on the main thread, read from any.
final class AccessibilityValue<T: Sendable>: Sendable {
    private let value: Mutex<T>
    init(_ value: T) { self.value = Mutex(value) }
    var current: T {
        get { value.withLock { $0 } }
        set { value.withLock { $0 = newValue } }
    }
}
