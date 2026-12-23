import CoreGraphics
import Testing
@testable import T3Notch

/// The one set of rules for what is picked, for the live picker and for each saved pick.
@MainActor @Suite struct PickSelectionTests {
    static let word = CGRect(x: 10, y: 10, width: 40, height: 20)
    static let row = CGRect(x: 0, y: 0, width: 200, height: 40)
    static let window = CGRect(x: 0, y: 0, width: 300, height: 200)
    static let screen = CGRect(x: 0, y: 0, width: 400, height: 300)

    static func chain(_ frames: [CGRect], preferred: Int? = nil) -> ElementChain {
        ElementChain(frames: frames, elements: frames.map { _ in nil }, labels: frames.map { "w\(Int($0.width))" }, preferred: preferred)
    }
    static func selection(_ frames: [CGRect], preferred: Int? = nil) -> PickSelection {
        var s = PickSelection()
        s.take(chain(frames, preferred: preferred), screens: [screen])
        return s
    }

    @Test func aChainHasEachFrameOnceAndTheScreenOnTop() {
        let s = Self.selection([Self.word, Self.row, Self.row, Self.window])
        #expect(s.levels.map(\.frame) == [Self.word, Self.row, Self.window, Self.screen])
        #expect(s.levels.last?.label == "Screen" && s.label == "w40" && s.source(of: Self.word) == .window)
    }

    @Test func aScrollStopsAtBothEnds() {
        var s = Self.selection([Self.word, Self.row], preferred: 1)
        #expect(s.frame == Self.row) // the preferred level comes before any scroll
        #expect(s.step(1) == 2 && s.frame == Self.screen)
        #expect(s.step(1) == nil && s.frame == Self.screen)
        #expect(s.step(-1) == 1 && s.step(-1) == 0 && s.step(-1) == nil && s.frame == Self.word)
        s.resetLevel()
        #expect(s.frame == Self.row)
    }

    @Test func theElementYouScrolledToStaysWhenTheChainChanges() {
        var s = Self.selection([Self.word, Self.row, Self.window])
        #expect(s.step(1) == 1)
        s.take(Self.chain([Self.row, Self.window]), screens: [Self.screen])
        #expect(s.frame == Self.row)
        s.take(Self.chain([Self.word, CGRect(x: 0, y: 0, width: 60, height: 30), Self.row, Self.window]), screens: [Self.screen])
        #expect(s.frame == Self.row)
    }

    @Test func draggedWordsAndBoxesTakeThePlaceOfTheLevels() {
        var s = Self.selection([Self.word, Self.row])
        s.textRun = TextRun(lines: [Self.word.insetBy(dx: 5, dy: 2)], text: "two words", fromPicture: true)
        #expect(s.source(of: s.frame!) == .text && s.label == "Text · “two words”" && s.outlines == nil && s.hasRegion)
        var box = s
        box.choose(region: CGRect(x: 5, y: 5, width: 90, height: 30))
        #expect(box.frame?.width == 90 && box.source(of: box.frame!) == .region && box.label == nil && box.textRun == nil)
        #expect(s.step(-1) == nil && s.textRun != nil) // nothing is smaller than the words
        #expect(s.step(1) == 0 && s.frame == Self.word && s.textRun == nil)
        box.clearRegion()
        #expect(box.frame == Self.word)
    }

    /// A saved pick keeps its level while the pointer goes on, and gives it back.
    @Test func aSavedPickIsItsOwnCopy() throws {
        let picker = ScreenPicker()
        picker.screens = [Self.screen]
        picker.setFrames([Self.word, Self.row, Self.window])
        picker.step(1)
        let saved = try #require(picker.snapshot())
        picker.clearHover()
        #expect(picker.selection == nil && picker.snapshot() == nil && saved.frame == Self.row)
        picker.setFrames([Self.window])
        picker.restore(saved)
        #expect(picker.selection == Self.row && picker.picked == saved.selection)
        picker.step(-1)
        #expect(picker.selection == Self.word && saved.frame == Self.row)
    }
}
