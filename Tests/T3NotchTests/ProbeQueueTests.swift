import CoreGraphics
import Foundation
import Testing
@testable import T3Notch

@MainActor @Suite struct ProbeQueueTests {
    /// Holds the first probe until the test has put the others in the queue.
    final class Gate: ChainSource, @unchecked Sendable {
        let open = DispatchSemaphore(value: 0), entered = DispatchSemaphore(value: 0)
        private var first = true
        func isRunning() -> Bool { entered.wait(timeout: .now() + 5) == .success }
        func refine(_ chain: ElementChain, at p: CGPoint) -> ElementChain {
            if first { first = false; entered.signal(); _ = open.wait(timeout: .now() + 5) }
            return chain
        }
    }

    /// Queues the probes while one runs and returns the answers in order. A negative x is a hover.
    private func answers(to points: [CGFloat], last: CGFloat) async -> [CGFloat] {
        let gate = Gate(), queue = ProbeQueue(sources: [gate])
        var got: [CGFloat] = []
        queue.probe(at: .zero, hover: true) { _ in got.append(0) }
        #expect(gate.isRunning())
        for x in points { queue.probe(at: CGPoint(x: abs(x), y: 0), hover: x < 0) { _ in got.append(x) } }
        gate.open.signal()
        for _ in 0..<1000 where !got.contains(last) { try? await Task.sleep(for: .milliseconds(2)) }
        try? await Task.sleep(for: .milliseconds(30)) // an answer too many would come now
        return got
    }

    @Test func everyExplicitProbeIsAnsweredInOrder() async {
        #expect(await answers(to: [1, 2, -3, 4, -5], last: -5) == [0, 1, 2, 4, -5])
    }

    @Test func aHoverDoesNotReplaceAClick() async {
        #expect(await answers(to: [1, -2, -3], last: -3) == [0, 1, -3])
    }

    @Test func aClickDropsTheHoverBeforeIt() async {
        #expect(await answers(to: [-1, 2], last: 2) == [0, 2])
    }

    @Test func theWaitForContextsGrowsWithThePicksUpToACap() {
        let waits = [1, 2, 3, 8].map { ClipController.contextWait(for: $0) }
        #expect(waits == [.seconds(1), .seconds(2), .seconds(3), .seconds(3)])
    }
}
